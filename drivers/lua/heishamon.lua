-- heishamon.lua
-- Panasonic Aquarea heat pump driver via Heishamon (MQTT).
-- Emits: heat pump telemetry via metrics. Read-only.
--
-- Heishamon communicates over MQTT using topic prefix panasonic_heat_pump/
-- Read topics:  panasonic_heat_pump/main/TOP<n>
--
-- FTW controls energy, not comfort, so this driver never writes to the pump.
-- Earlier versions could set the Zone 1 heat curve offset
-- (Z1_Heat_Request_Temp); from 0.9.0 nothing is published under set/, and
-- the offset belongs to Home Assistant or the pump's own controller.
--
-- Config example (config.yaml):
--   drivers:
--     - name: heishamon
--       lua: /data/heishamon.lua
--       capabilities:
--         mqtt:
--           host: core-mosquitto
--           port: 1883
--           username: mqtt-user
--           password: <your mqtt password>
--       config:
--         base_topic: panasonic_heat_pump
--         power_topic: Heat_Power_Consumption
--
-- Older configs may still carry control, min_offset, max_offset or
-- safe_offset. They are accepted and ignored.
--
-- power_topic names a main/ topic carrying electrical power in W.
-- The default is Heat_Power_Consumption (TOP16), the heat-mode input.
-- It is not total input in cooling or DHW mode. Pumps with an extra data
-- block can send invalid negative values on this legacy topic; omit them.
-- This new reading has not been checked on hardware.
-- Source: https://github.com/heishamon/HeishaMon/blob/main/MQTT-Topics.md

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "heishamon",
  name         = "Panasonic Aquarea (Heishamon)",
  manufacturer = "Panasonic",
  version      = "0.9.0",
  protocols    = { "mqtt" },
  capabilities = { "heatpump" },
  read_only    = true,
  description  = "Panasonic Aquarea H/J/K/L/M-series heat pump via Heishamon MQTT bridge. Read-only: outdoor, inlet, outlet and target temperatures, the Zone 1 heat curve offset and heat-mode power. It is read-only because FTW controls energy, not comfort, and the heat curve is comfort.",
  homepage     = "https://github.com/Egyjs/HeishaMon",
  authors      = { "Rolf (Runneval)", "Claude (Anthropic)", "FTW contributors" },
  tested_models = { "WH-SXC09H3E8" },
  verification_status = "experimental",
  verified_by = { "Rolf (Runneval)" },
  verified_at = "2026-06-21",
  verification_notes = "Existing metrics tested on WH-SXC09H3E8 (H-series) with Heishamon Large v4.1.6 on ESP32 on 2026-06-21. The hp_power_w reading is not hardware-verified; its default topic reports heat-mode input, not total input in cooling or DHW mode. 0.9.0 removes the heat curve offset control and every write to the pump; that change is covered by harness tests only and not checked on hardware.",
  -- No controls: FTW does not steer comfort.
  controls = {},
}

PROTOCOL = "mqtt"

-- State
local outside_temp   = nil
local outlet_temp    = nil
local inlet_temp     = nil
local target_temp    = nil
local z1_offset      = nil
local power_w        = nil
local last_msg_ts    = 0
local last_power_ts  = 0
local STALE_AFTER_MS = 60000

-- Config (overridable via config.yaml)
local base_topic   = "panasonic_heat_pump"
local power_topic  = "Heat_Power_Consumption"

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Panasonic")

    if config then
        if config.base_topic  then base_topic  = config.base_topic                    end
        if config.power_topic then power_topic = config.power_topic                   end
    end

    -- Subscribe broadly to all Heishamon topics
    local err = host.mqtt_subscribe(base_topic .. "/#")
    if err then
        host.log("error", "Heishamon: subscribe failed: " .. tostring(err))
    else
        host.log("info", "Heishamon: subscribed to " .. base_topic .. "/#")
    end

    host.log("info", "Heishamon: initialized read-only, base_topic=" .. base_topic
        .. " power_topic=" .. power_topic)
end

function driver_poll()
    local now = host.millis()
    local messages = host.mqtt_messages()
    if not messages then messages = {} end

    for _, msg in ipairs(messages) do
        local val = tonumber(msg.payload)
        if msg.topic == base_topic .. "/main/" .. power_topic then
            -- Heat consumption cannot be negative. Some newer pumps use
            -- -200 as an invalid value on the legacy power topic.
            if val ~= nil and val == val and val >= 0 and val < math.huge then
                power_w       = val
                last_power_ts = now
                last_msg_ts   = now
            else
                power_w       = nil
                last_power_ts = 0
            end
        elseif val ~= nil then
            if msg.topic == base_topic .. "/main/Outside_Temp" then
                outside_temp = val
                last_msg_ts  = now
            elseif msg.topic == base_topic .. "/main/Main_Inlet_Temp" then
                inlet_temp  = val
                last_msg_ts = now
            elseif msg.topic == base_topic .. "/main/Main_Outlet_Temp" then
                outlet_temp = val
                last_msg_ts = now
            elseif msg.topic == base_topic .. "/main/Main_Target_Temp" then
                target_temp = val
                last_msg_ts = now
            elseif msg.topic == base_topic .. "/main/Z1_Heat_Request_Temp" then
                z1_offset   = val
                last_msg_ts = now
            end
        end
    end

    -- Drop stale data
    if last_msg_ts > 0 and (now - last_msg_ts) > STALE_AFTER_MS then
        host.log("warn", "Heishamon: no MQTT messages for "
            .. tostring(STALE_AFTER_MS) .. " ms — data stale")
        outside_temp = nil
        outlet_temp  = nil
        inlet_temp   = nil
        target_temp  = nil
        z1_offset    = nil
        power_w      = nil
        last_power_ts = 0
    elseif last_power_ts > 0 and (now - last_power_ts) > STALE_AFTER_MS then
        host.log("warn", "Heishamon: no power reading for "
            .. tostring(STALE_AFTER_MS) .. " ms — power stale")
        power_w       = nil
        last_power_ts = 0
    end

    -- Emit metrics. Names are the ones FTW's heating view reads: it finds a
    -- heat pump by hp_power_w and charts the outdoor temperature under
    -- hp_outdoor_temp_c, the same names nibe_local and myuplink report.
    if outside_temp ~= nil then host.emit_metric("hp_outdoor_temp_c", outside_temp, "°C") end
    if outlet_temp  ~= nil then host.emit_metric("hp_outlet_temp_c",  outlet_temp,  "°C") end
    if inlet_temp   ~= nil then host.emit_metric("hp_inlet_temp_c",   inlet_temp,   "°C") end
    if target_temp  ~= nil then host.emit_metric("hp_target_temp_c",  target_temp,  "°C") end
    if z1_offset    ~= nil then host.emit_metric("hp_z1_heat_offset", z1_offset,    "°C") end
    if power_w      ~= nil then host.emit_metric("hp_power_w",        power_w,      "W")  end

    return 5000
end

----------------------------------------------------------------------------
-- Control
----------------------------------------------------------------------------

-- Read-only: every command is refused and nothing is published.
function driver_command(action, _power_w, _cmd)
    host.log("debug", "Heishamon: read-only, ignoring action=" .. tostring(action))
    return false
end

-- Nothing to release: this driver never writes to the pump.
function driver_default_mode()
end

function driver_cleanup()
    outside_temp = nil
    outlet_temp  = nil
    inlet_temp   = nil
    target_temp  = nil
    z1_offset    = nil
    power_w      = nil
    last_power_ts = 0
end
