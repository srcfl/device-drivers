-- Schneider Electric / Drayton Wiser heating hub, one room per driver
-- instance — local HTTPS API, for FTW's thermal twin and heat control.
--
-- Why one room per instance: the thermal twin reads one heat input
-- (`hp_power_w`) per driver. Three rooms in one driver would all be given
-- the same power, so each room is its own instance and reports its own.
--
-- Emits: metrics only, via host.emit_metric.
--   room_temp_c      air temperature the thermostat reports (CalculatedTemperature)
--   floor_temp_c     the floor sensor, when one is attached and reads sensibly
--   setpoint_c       the setpoint now in force
--   demand_pct       the hub's heat demand for the room, 0-100
--   relay_on         1 when the thermostat's output is on
--   regulates_floor  1 when the thermostat regulates on the floor sensor
--                    (hub setting: Room.InputTemperatureType = Floor, or the
--                    actuator's LocalTemperatureSourceSelect = External),
--                    0 when it regulates on air
--   hp_power_w       ESTIMATED heat input: demand_pct/100 * power_w. The hub
--                    measures no watts; power_w is the owner's figure for the
--                    floor (area times about 100 W/m2 until the rating is
--                    known). Only emitted when power_w is configured.
--
-- The two temperatures are declared as space-heat sensors, so the twin learns
-- the air and the floor of the room as two separate twins. Which of them
-- judges a control is the owner's choice and is made later, not here.
--
-- Control: set_setpoint puts a Manual override on the room, which the hub
-- drops by itself after OVERRIDE_MIN minutes, so a lost link ends in the
-- room's own setpoint or schedule. A release drops it at once, and only when
-- this driver put it there: an override from the app or a boost is left
-- alone. One that was there when FTW wrote is replaced and does not come back.
-- The room's own setpoint and schedule are never written. Without
-- allow_write the host refuses the write and the driver only reads.
--
-- Config (config.yaml):
--   drivers:
--     - name: wiser_7
--       lua: drivers/wiser_room.lua
--       config:
--         host: "<hub-ip>"
--         secret: "<hub secret>"          # masked via config_secrets
--         room: 7                         # the hub's own room id
--         power_w: 600                    # optional, see hp_power_w
--       capabilities:
--         http:
--           allowed_hosts: ["<hub-ip>"]
--           tls_pin_sha256: "<64-hex-char certificate fingerprint>"
--           allow_write: true             # only for set_setpoint
--
-- SOURCE
--   Schneider publishes no document for the hub's local API. The fields
--   were read from the test hub's own /data/domain/ answer, as for
--   wiser_heat.lua.
--
-- The reading rules follow wiser_heat.lua: -32768 is "nothing measured",
-- 2000 (200.0 C) a sensor error, -200 a room switched off, and a device the
-- hub lists as Offline or NoSignal is left out because the hub would keep
-- serving its last value.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "wiser_room",
  name         = "Wiser heating hub, one room",
  manufacturer = "Schneider Electric",
  version      = "0.2.0",
  protocols    = { "http" },
  capabilities = { "apicreds" },
  description  = "One room of a Schneider Electric / Drayton Wiser heating hub via its local HTTPS API. Air and floor temperature, setpoint, heat demand and an estimated heat input, for the thermal twin, and a timed setpoint override.",
  homepage     = "https://www.se.com/ww/en/product-range/65635-wiser-heating/",
  authors      = { "hannesb90", "Claude (Anthropic)" },
  tested_models = { "Wiser Hub R gen 2 (WT704R1B30S4)" },
  verification_status = "experimental",
  verification_notes  = "Checked against one Wiser Hub R gen 2 (WT704R1B30S4, firmware 4.50.4) with three Renova CFMT floor thermostats on 2026-11-16, then run as three FTW driver instances, one per room, since 2026-11-16. The override was tried on that hub: it ends on a quarter hour and the room returns to its own setpoint. On 2026-12-16 this file set and released overrides there, run outside FTW: the room went back to its own setpoint, and an override it had not written was left alone. Heat input is estimated from the hub's demand, not measured.",
  config_secrets = { "secret" },
  controls = {
    {
      id       = "set_setpoint",
      label    = "Room setpoint (30 minute override)",
      evidence = "write_ack",
      release_alone = true,
      asset = "space_heat", strategy = "setpoint", zone = "air",
      min_interval_s = 300, device_hold_max_s = 1800,
      input    = { type = "number", min = 5, max = 30, step = 0.5, unit = "°C" },
    },
  },
  sensors = {
    { metric = "room_temp_c",  asset = "space_heat" },
    { metric = "floor_temp_c", asset = "space_heat" },
  },
}

PROTOCOL = "http"

local NO_TEMP      = -32768 -- nothing measured
local TEMP_ERROR   = 2000   -- 200.0 C, a sensor error
local SETPOINT_OFF = -200   -- -20.0 C, off or no control

-- Applied with host.set_poll_interval; an interval returned from driver_poll
-- is capped at 30 s by the host, so it is returned too and the two agree.
local POLL_MS  = 60000
local RETRY_MS = 30000

local function next_poll(ms)
    host.set_poll_interval(ms)
    return ms
end

-- How long the hub keeps an override. device_hold_max_s above is the same.
local OVERRIDE_MIN = 30

local url      = nil
local room_url = nil
local ours     = false -- the override in force is this driver's
local headers  = nil
local room_id  = nil
local power_w  = nil
local identity = false

-- A temperature in 0.1 C, or nil.
local function temp(v)
    v = tonumber(v)
    if v == nil or v == NO_TEMP or v >= TEMP_ERROR then return nil end
    return v / 10
end

local function emit(name, value, unit)
    if value ~= nil then host.emit_metric(name, value, unit) end
end

local OFFLINE = { Offline = true, NoSignal = true }

-- A floor sensor's own status. Output_Thermal_Limit means the thermostat is
-- limiting its output; the reading is still the floor.
local FLOOR_OK = { Normal_Operation = true, Output_Thermal_Limit = true }

function driver_init(config)
    host.set_make("Wiser")
    config = config or {}
    local function s(v) return (v ~= nil and v ~= "") and tostring(v) or nil end
    local base = s(config.base_url)
    if not base and s(config.host) then
        local port = s(config.port)
        base = "https://" .. s(config.host)
        if port and port ~= "443" then base = base .. ":" .. port end
    end
    if base then url = base .. "/data/domain/" end
    local secret = s(config.secret)
    if secret then headers = { SECRET = secret, Accept = "application/json" } end
    room_id = tonumber(config.room)
    power_w = tonumber(config.power_w)
    if power_w ~= nil and power_w <= 0 then power_w = nil end
    if url and room_id then room_url = string.format("%sRoom/%d", url, room_id) end
    if not url then host.log("warn", "Wiser room: no host configured") end
    if not headers then host.log("warn", "Wiser room: no secret configured") end
    if not room_id then host.log("warn", "Wiser room: no room id configured") end
end

function driver_poll()
    if not url or not headers or not room_id then return next_poll(RETRY_MS) end

    local ok, body, err = pcall(host.http_get, url, headers)
    if not ok then err = tostring(body); body = nil end
    if body == nil then
        host.log("warn", "Wiser room " .. room_id .. ": hub did not answer: " .. tostring(err))
        host.emit_metric("wiser_poll_ok", 0, "")
        return next_poll(RETRY_MS)
    end
    local dok, data = pcall(host.json_decode, body)
    if not dok or type(data) ~= "table" then
        host.log("warn", "Wiser room " .. room_id .. ": hub answer was not JSON")
        host.emit_metric("wiser_poll_ok", 0, "")
        return next_poll(RETRY_MS)
    end

    local devices = {}
    for _, d in ipairs(data.Device or {}) do
        if d.id ~= nil then devices[d.id] = d end
        if not identity and d.ProductType == "Controller" and d.UUID ~= nil and d.UUID ~= "" then
            host.set_sn(tostring(d.UUID) .. "-room" .. room_id)
            if d.ModelIdentifier ~= nil and d.ModelIdentifier ~= "" then
                host.set_model(tostring(d.ModelIdentifier))
            end
            identity = true
        end
    end

    local room
    for _, r in ipairs(data.Room or {}) do
        if tonumber(r.id) == room_id then room = r break end
    end
    if not room then
        host.log("warn", "Wiser room " .. room_id .. ": the hub has no such room")
        host.emit_metric("wiser_poll_ok", 0, "")
        return next_poll(RETRY_MS)
    end

    -- The room's thermostat: the actuator whose device sits in this room.
    local act, dev
    for _, a in ipairs(data.HeatingActuator or {}) do
        local d = devices[a.DeviceId]
        if d and tonumber(d.RoomId) == room_id then act, dev = a, d break end
    end
    local online = dev ~= nil and not OFFLINE[tostring(dev.DisplayedSignalStrength)]

    if online then
        emit("room_temp_c", temp(room.CalculatedTemperature), "°C")
        local fts = act and act.FloorTemperatureSensor
        if type(fts) == "table" and FLOOR_OK[tostring(fts.Status or "Normal_Operation")] then
            emit("floor_temp_c", temp(fts.MeasuredTemperature), "°C")
        end

        local sp = tonumber(room.CurrentSetPoint)
        if sp ~= nil and sp > SETPOINT_OFF then emit("setpoint_c", sp / 10, "°C") end

        local demand = tonumber(room.PercentageDemand)
        if demand ~= nil then
            emit("demand_pct", demand, "%")
            if power_w then
                -- While the thermostat limits its output the floor gets no
                -- power, whatever the hub's demand and relay state say
                -- (seen 2026-11-23: demand 100, relay "On", meter still).
                local limited = type(fts) == "table"
                    and fts.Status == "Output_Thermal_Limit"
                emit("output_limited", limited and 1 or 0, "")
                emit("hp_power_w", limited and 0
                    or math.max(0, math.min(100, demand)) / 100 * power_w, "W")
            end
        end
        if room.ControlOutputState == "On" then
            emit("relay_on", 1, "")
        elseif room.ControlOutputState == "Off" then
            emit("relay_on", 0, "")
        end

        local floor_reg = room.InputTemperatureType == "Floor"
            or (act ~= nil and act.LocalTemperatureSourceSelect == "External")
        emit("regulates_floor", floor_reg and 1 or 0, "")
    end

    host.emit_metric("wiser_poll_ok", 1, "")
    return next_poll(POLL_MS)
end

local function override(o)
    if not room_url or not headers then return false end
    local h = { SECRET = headers.SECRET, Accept = "application/json", ["Content-Type"] = "application/json" }
    local ok, body, err = pcall(host.http_patch, room_url, host.json_encode({ RequestOverride = o }), h)
    if ok and body ~= nil then return true end
    host.log("warn", "Wiser room " .. room_id .. ": override not written: " .. tostring(ok and err or body))
    return false
end

local function release()
    if not ours then return true end
    if not override({ Type = "None" }) then return false end
    ours = false
    return true
end

-- cmd.value is the wanted temperature in °C, rounded to the hub's half degree.
function driver_command(action, _power_w, cmd)
    if action ~= "set_setpoint" or not cmd then return false end
    if cmd.release == true then return release() end
    local v = tonumber(cmd.value)
    if v == nil or v ~= v or v < 5 or v > 30 then return false end
    -- The hub may have taken it although no answer came, so it is this
    -- driver's to drop either way.
    ours = true
    return override({ Type = "Manual", SetPoint = math.floor(v * 2 + 0.5) * 5, DurationMinutes = OVERRIDE_MIN })
end

function driver_default_mode()
    return release()
end

function driver_cleanup()
    release()
end
