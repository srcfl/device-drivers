-- Tesla vehicle telemetry through TeslaBleHttpProxy on the local LAN.
-- Config: ip (proxy address, optionally host:port), vin (paired vehicle).
-- Source timestamp: the proxy converts the BMS timestamp to Unix seconds.
-- Recovery needs Core's unix_ms and reserve_vehicle_wake host functions.
-- Older hosts keep reading but cannot automatically wake or trust source age.
-- https://github.com/wimaha/TeslaBleHttpProxy
--
-- Which car is plugged in (FTW docs/cars.md, rule 2): as tesla_cloud, the
-- charge_state read says whether a cable is in (conn_charge_cable, else
-- charging_state). No plugged_since_ms: reads a minute or more apart cannot
-- date a plug-in. at_site rides on every reading: the proxy reads the car
-- over Bluetooth, so the car was within radio range of the proxy at the
-- reading's own time. It is never false: asleep and away fail alike. The
-- proxy must be at the site.
-- At a plug-in Core cannot name it sends plug_in. The driver then reads at
-- once, and again every 10 s, at most four times, until a reading is newer
-- than the command: the proxy serves a cached read for 30 s. No wake: a car
-- a cable just went into is awake, and a busy answer ends the reads.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "tesla_vehicle",
  name         = "Tesla Vehicle (BLE Proxy)",
  manufacturer = "Tesla",
  version      = "0.4.2",
  protocols    = { "http" },
  capabilities = { "vehicle" },
  description  = "Vehicle SoC and charge limit via a local Tesla BLE proxy, with bounded telemetry wake and charge-start support.",
  telemetry_wake = true,
  homepage     = "https://github.com/wimaha/TeslaBleHttpProxy",
  authors      = { "FTW contributors" },
  tested_models = { "Model Y", "Model 3" },
  verification_status = "beta",
}

PROTOCOL = "http"

local PROXY_PORT = 8080
local POLL_INTERVAL_MS = 60000
local POLL_INTERVAL_CHARGING_MS = 30000
local SOURCE_MAX_AGE_MS = 300000
local BUSY_BACKOFF_MS = 180000
local READ_AFTER_WAKE_MS = 5000
local PLUG_IN_FIRST_READ_MS = 1000
local PLUG_IN_READ_MS = 10000
local PLUG_IN_READS = 4
local plug_in_ms, plug_in_reads = 0, 0
local base_url, vin
local wake_read_pending = false
local recovery_not_before_ms = 0
local last = { ts_ms = 0 }

local function log(level, message)
  message = tostring(message)
  if type(vin) == "string" and #vin > 4 then
    message = message:gsub(vin:gsub("%p", "%%%0"), "****" .. vin:sub(-4))
  end
  host.log(level, message)
end

local function headers() return { Accept = "application/json" } end
local function get(url)
  local ok, body, err = pcall(host.http_get, url, headers())
  if not ok then return nil, "request failed" end
  return body, err
end
local function post(url)
  local ok, body, err = pcall(host.http_post, url, "{}", headers())
  if not ok then return nil, "request failed" end
  return body, err
end
local function decode(body)
  if type(body) ~= "string" or body == "" then return nil end
  local ok, data = pcall(host.json_decode, body)
  if ok and type(data) == "table" then return data end
end
-- The proxy nests Tesla's answer in response objects. A false at any level
-- is a refusal, with its reason; true counts only when no level says false.
local function command_result(body)
  local level, result = decode(body), nil
  for _ = 1, 3 do
    if type(level) ~= "table" then break end
    if level.result == false then return false, tostring(level.reason or "") end
    if level.result == true then result = true end
    level = level.response
  end
  return result, ""
end
local function finite(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end
local function wall_ms()
  if not host.unix_ms then return nil end
  return host.unix_ms()
end
local function source_ms(value)
  value = tonumber(value)
  if not finite(value) or value <= 0 then return nil end
  -- Current BLE proxy uses seconds; Tesla Owner API variants use milliseconds.
  if value < 100000000000 then value = value * 1000.0 end
  return math.floor(value)
end
local function set_interval(ms)
  host.set_poll_interval(ms)
  return ms
end
local function busy(err)
  local es = tostring(err)
  return es:match("HTTP 408") or es:match("HTTP 503") or es:match("Command Disallowed")
end
-- FTW reads a vehicle soc of 1 or less as a fraction, and more as a
-- percent; FTW before 0.131 reads every value as a percent. A percent above
-- 1 means the same to both, so only 1 % or less goes as a fraction: 0.01 is
-- 1 % to a new FTW and 0.01 % to an old one, where a plain 1 would be 100 %.
local function soc_value(pct)
  if pct <= 1 then return pct / 100 end
  return pct
end

-- The car's word on its cable: conn_charge_cable names the cable in the
-- port ("<invalid>" when there is none), else the charging state says it.
-- "<nil>" is how the proxy prints a field the car did not send.
local function plugged_from(cs)
  local cable = cs.conn_charge_cable
  if type(cable) == "string" and cable ~= "" and cable ~= "<nil>" then
    return cable ~= "<invalid>"
  end
  if type(cs.charging_state) == "string" and cs.charging_state ~= "" then
    return cs.charging_state ~= "Disconnected"
  end
  return nil
end

local function emit_last(fresh)
  if last.soc == nil then return end
  local now = wall_ms()
  local age = now and last.ts_ms > 0 and math.max(0, now - last.ts_ms) or nil
  if age and host.emit_metric then host.emit_metric("vehicle_soc_age_s", age / 1000, "s") end
  host.emit("vehicle", {
    soc = soc_value(last.soc),
    plugged = last.plugged,
    at_site = true,
    charge_limit_pct = last.limit,
    charging_state = last.state,
    time_to_full_min = last.ttf,
    charge_amps = last.amps,
    charger_actual_current = last.actual,
    soc_observed_at_ms = last.ts_ms > 0 and last.ts_ms or nil,
    soc_fresh = fresh == true,
    stale = not age or age > SOURCE_MAX_AGE_MS,
  })
end

local function wake_vehicle()
  local now = host.millis()
  if now < recovery_not_before_ms then return false end
  if not host.reserve_vehicle_wake then
    log("warn", "tesla: telemetry wake needs a host with a durable wake budget")
    recovery_not_before_ms = now + 1800000
    return false
  end
  local allowed, retry_ms, err = host.reserve_vehicle_wake()
  if not allowed then
    recovery_not_before_ms = now + math.max(1000, tonumber(retry_ms) or 1800000)
    if err then log("warn", "tesla: telemetry wake budget unavailable") end
    return false
  end
  -- Save-before-send happens in the host. Even a failed request consumes budget.
  recovery_not_before_ms = now + math.max(1000, tonumber(retry_ms) or 90000)
  -- Dedicated POST cannot be bypassed by vehicle_data's cache-hit path.
  local body, request_err = post(base_url .. "/api/1/vehicles/" .. vin .. "/command/wake_up")
  if request_err then
    if busy(request_err) then recovery_not_before_ms = now + BUSY_BACKOFF_MS end
    log("warn", "tesla: telemetry wake request failed")
    return false
  end
  if command_result(body) ~= true then
    log("warn", "tesla: telemetry wake was not accepted")
    return false
  end
  wake_read_pending = true
  set_interval(READ_AFTER_WAKE_MS)
  log("info", "tesla: telemetry wake accepted; waiting for a new BMS observation")
  return true
end

function driver_init(config)
  config = config or {}
  vin = type(config.vin) == "string" and config.vin:match("^%s*(.-)%s*$"):upper() or nil
  local ip = config.ip
  if type(vin) ~= "string" or vin == "" or type(ip) ~= "string" or ip == "" then
    log("error", "tesla: ip and vin required")
    return
  end
  local address, port = ip:match("^(.*):(%d+)$")
  base_url = "http://" .. (address or ip) .. ":" .. (port or tostring(PROXY_PORT))
  host.set_make("Tesla")
  host.set_sn(vin)
  if host.set_watchdog_timeout_s then host.set_watchdog_timeout_s(300) end
  set_interval(500)
end

function driver_poll()
  if not base_url then return set_interval(10000) end
  local steady = last.state == "Charging" and POLL_INTERVAL_CHARGING_MS or POLL_INTERVAL_MS
  wake_read_pending = false
  local body, err = get(base_url .. "/api/1/vehicles/" .. vin .. "/vehicle_data?endpoints=charge_state")
  if err and busy(err) then
    plug_in_reads = 0
    emit_last(false)
    recovery_not_before_ms = math.max(recovery_not_before_ms, host.millis() + BUSY_BACKOFF_MS)
    return set_interval(BUSY_BACKOFF_MS)
  end
  local data = decode(body)
  local cs = data and (data.charge_state or
    (type(data.response) == "table" and (data.response.charge_state or
      (type(data.response.response) == "table" and data.response.response.charge_state))))
  local soc = type(cs) == "table" and tonumber(cs.battery_level) or nil
  local observed = type(cs) == "table" and source_ms(cs.timestamp) or nil
  local now = wall_ms()
  local usable = not err and finite(soc) and soc >= 0 and soc <= 100 and
    observed and now and observed <= now
  if usable then
    local fresh = observed > last.ts_ms
    if fresh then
      local ttf = tonumber(cs.minutes_to_full_charge)
      if not ttf and tonumber(cs.time_to_full_charge) then ttf = tonumber(cs.time_to_full_charge) * 60 end
      last = { ts_ms = observed, soc = soc, limit = tonumber(cs.charge_limit_soc),
        state = type(cs.charging_state) == "string" and cs.charging_state or nil,
        ttf = ttf, amps = tonumber(cs.charge_amps), actual = tonumber(cs.charger_actual_current),
        plugged = plugged_from(cs) }
    end
    emit_last(fresh)
    if now - observed <= SOURCE_MAX_AGE_MS and observed >= last.ts_ms then
      plug_in_reads = observed < plug_in_ms and plug_in_reads - 1 or 0
      if plug_in_reads > 0 then return set_interval(PLUG_IN_READ_MS) end
      return set_interval(last.state == "Charging" and POLL_INTERVAL_CHARGING_MS or POLL_INTERVAL_MS)
    end
  else
    emit_last(false)
  end
  -- Includes HTTP 200 with empty, partial, invalid or stale data.
  if wake_vehicle() then return set_interval(READ_AFTER_WAKE_MS) end
  return set_interval(steady)
end

function driver_command(action, _, _)
  if action == "wake_up" or action == "ev_wake" then
    if not base_url then return false end
    -- A refresh always requests a read, even when another caller reserved wake.
    local accepted = wake_vehicle()
    set_interval(READ_AFTER_WAKE_MS)
    return accepted or wake_read_pending
  end
  if action == "plug_in" then
    plug_in_ms = base_url and wall_ms() or nil
    if not plug_in_ms then plug_in_ms = 0; return false end
    plug_in_reads = PLUG_IN_READS
    set_interval(PLUG_IN_FIRST_READ_MS)
    return true
  end
  if action == "charge_start" or action == "ev_start" then
    if not base_url or not vin then
      log("warn", "tesla: charge_start before init")
      return false
    end
    local url = base_url .. "/api/1/vehicles/" .. vin .. "/command/charge_start"
    -- Empty JSON object body — TeslaBLEProxy's command endpoints
    -- accept GET-ish POSTs; some Tesla SDKs send `{}` for parity
    -- with the cloud API. Either form works on the proxy.
    local body, err = post(url)
    if err then
      local es = tostring(err)
      -- 503 / "Command Disallowed" means the proxy's BLE radio is
      -- busy or rate-limited. Not an error from our perspective —
      -- the controller's cooldown will retry on the next window.
      if es:match("HTTP 503") or es:match("HTTP 408") then
        log("debug", "tesla: charge_start busy/asleep, will retry: " .. es)
        return false
      end
      log("warn", "tesla: charge_start failed: " .. es)
      return false
    end
    local snippet = (body and #body > 0) and body:sub(1, 200) or "(empty body)"
    log("info", "tesla: charge_start response: " .. snippet)
    -- An HTTP 200 can still carry the car's refusal. is_charging means the
    -- car already is where the command would put it.
    local result, reason = command_result(body)
    if result == false and reason ~= "is_charging" then
      log("warn", "tesla: charge_start refused by the car: " .. reason)
      return false
    end
    return true
  end
  log("debug", "tesla: command ignored: " .. tostring(action))
  return false
end

function driver_default_mode() end
function driver_cleanup()
  base_url, vin = nil, nil
  last = { ts_ms = 0 }
  wake_read_pending = false
  recovery_not_before_ms = 0
  plug_in_ms, plug_in_reads = 0, 0
end
