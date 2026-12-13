-- GARO GLB / GLB+ EV charger, read-only telemetry over the local REST API.
--
-- Config (FTW driver entry):
--   - name: garo
--     lua: drivers/garo_glb.lua
--     capabilities:
--       http:
--         allowed_hosts: ["192.168.1.50"]   # the charger
--     config:
--       host: "192.168.1.50"
--       port: 8080                           # optional, default 8080
--
-- The charger answers GET /servlet/rest/chargebox/status with one JSON
-- document and needs no credentials. This driver reads it and never writes:
-- FTW cannot change the charge current, so the owner keeps control of the
-- charger. The charger's power still counts in the site's load.
--
-- Charge-current control is deliberately not implemented. POST
-- /servlet/rest/chargebox/currentlimit with {"maxChargeCurrent":N} was never
-- confirmed to change the current on a real unit, so it is not used.
--
-- Device quirk: the GLB keeps its last power and current values in the status
-- document after the car is unplugged. Power and current are therefore read
-- only while the connector state is CHARGING; otherwise power is reported as
-- 0 W, which is a true reading for a charger that is not delivering.
--
-- Connector states seen: CONNECTED, CHARGING, CHARGING_FINISHED,
-- CHARGING_PAUSED (a car is plugged in; PAUSED is taken to mean a paused
-- charge, from its name) and DISCONNECTED, SEARCH_COMM (no car; a GLB+
-- reports SEARCH_COMM with the car unplugged and session energy back at 0).
-- Any other value is logged once, and the plug state is left out rather than
-- guessed.
--
-- nrOfPhases is not used: on a GLB+ it reads 1 even while the charger
-- delivers 10.8 kW at 16 A (three-phase), so it is not a reliable phase count.
--
-- Fields used from the status document:
--   connector              state string (see above)
--   currentChargingPower   W, only meaningful while CHARGING
--   currentChargingCurrent mA, only meaningful while CHARGING
--   accSessionEnergy       Wh delivered in the present session
--   currentLimit           A, the charger's configured current limit
--   currentTemperature     deg C, charger temperature
--   latestReading          Wh, lifetime energy counter
--   serialNumber           identity
--
-- Sign convention: ev.w is positive while charging the car.

PROTOCOL = "http"

DRIVER = {
  id = "garo_glb",
  name = "GARO GLB",
  manufacturer = "GARO",
  version = "0.1.0",
  host_api_min = 1,
  host_api_max = 1,
  protocols = { "http" },
  capabilities = { "ev" },
  description = "GARO GLB/GLB+ wallbox telemetry via the local REST API. Read-only.",
  homepage = "https://www.garo.se",
  authors = { "frekes" },
  tested_models = { "GLB+" },
  verification_status = "experimental",
  read_only = true,
  connection_defaults = { port = 8080 },
}

local STATUS_PATH = "/servlet/rest/chargebox/status"

-- Connector states that mean a car is plugged in, and the one that means none.
local PLUGGED = {
  CONNECTED = true, CHARGING = true, CHARGING_FINISHED = true, CHARGING_PAUSED = true,
}
local UNPLUGGED = { DISCONNECTED = true, SEARCH_COMM = true }

local base_url = nil
local identified = false
local warned_states = {}

-- A status field as a finite number, or nil. Never a default.
local function num(v)
  v = tonumber(v)
  if v == nil or v ~= v or v == math.huge or v == -math.huge then return nil end
  return v
end

-- Fetch and decode the status document. Returns the table, or nil and why.
local function fetch_status()
  local ok, resp = pcall(host.http_get, base_url .. STATUS_PATH)
  if not ok or not resp then return nil, "request failed" end
  local dok, data = pcall(host.json_decode, resp)
  if not dok or type(data) ~= "table" then return nil, "invalid JSON" end
  return data
end

-- Report the serial once it is known. Retried on each poll until it is.
local function identify(data)
  if identified or not data or data.serialNumber == nil then return end
  host.set_sn(tostring(data.serialNumber))
  identified = true
end

function driver_init(config)
  local h = config and config.host
  if type(h) ~= "string" or h == "" then
    host.log("error", "GARO: config.host is required")
    return
  end
  -- Accept "192.168.1.50", "192.168.1.50:8080" or "http://192.168.1.50:8080/".
  -- A port in host wins over config.port, so it is never added twice.
  h = h:gsub("^%s+", ""):gsub("%s+$", "")
  h = h:gsub("^[Hh][Tt][Tt][Pp][Ss]?://", ""):gsub("/+$", "")
  local host_part, host_port = h:match("^([^:/]+):(%d+)$")
  local p
  if host_part then
    h, p = host_part, tonumber(host_port)
  else
    p = (config and tonumber(config.port)) or 8080
  end
  if h == "" or h:find("[/:%s]") then
    host.log("error", "GARO: config.host is not a valid host name or IP: " .. tostring(config.host))
    return
  end
  base_url = "http://" .. h .. ":" .. tostring(p)

  host.set_make("GARO")
  identify(fetch_status())
  host.log("info", "GARO: read-only driver ready (" .. base_url .. ")")
end

function driver_poll()
  if not base_url then return 10000 end

  -- Nothing is emitted on a failed read, so FTW's watchdog sees the charger
  -- as stale and no old value is passed off as fresh.
  local data, why = fetch_status()
  if not data then
    host.log("warn", "GARO: status read failed (" .. tostring(why) .. ")")
    return 10000
  end
  identify(data)

  local connector = data.connector
  if type(connector) ~= "string" then
    host.log("warn", "GARO: status has no connector state; nothing emitted")
    return 10000
  end

  local charging = (connector == "CHARGING")
  local ev = { charging = charging }

  if PLUGGED[connector] then
    ev.connected = true
  elseif UNPLUGGED[connector] then
    ev.connected = false
  elseif not warned_states[connector] then
    warned_states[connector] = true
    host.log("warn", "GARO: unrecognised connector state '" .. connector ..
                     "'; plug state left out")
  end

  -- While charging, power comes from the charger; a missing reading is left
  -- out, never replaced by 0. When not charging the charger delivers nothing,
  -- which is a real 0 W.
  if charging then
    ev.w = num(data.currentChargingPower)
  else
    ev.w = 0
  end

  if ev.connected then ev.session_wh = num(data.accSessionEnergy) end
  -- nrOfPhases is deliberately not reported: it reads 1 while the charger
  -- delivers 10.8 kW at 16 A, which can only be three-phase.
  ev.max_a = num(data.currentLimit)

  host.emit("ev", ev)

  -- Diagnostics: only values the charger actually reported this poll.
  local current_ma
  if charging then current_ma = num(data.currentChargingCurrent) else current_ma = 0 end
  if current_ma ~= nil then host.emit_metric("ev_current_ma", current_ma) end
  local temp_c = num(data.currentTemperature)
  if temp_c ~= nil then host.emit_metric("ev_temperature_c", temp_c) end
  local lifetime_wh = num(data.latestReading)
  if lifetime_wh ~= nil then host.emit_metric("ev_lifetime_wh", lifetime_wh) end

  return 5000
end

function driver_cleanup()
  -- Nothing to revert: this driver never writes to the charger.
end
