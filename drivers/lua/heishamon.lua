-- heishamon.lua
-- Panasonic Aquarea heat pump driver via Heishamon (MQTT).
-- Emits: heat pump telemetry via metrics. Supports heat curve offset control.
--
-- Heishamon communicates over MQTT using topic prefix panasonic_heat_pump/
-- Read topics:  panasonic_heat_pump/main/TOP<n>
-- Write topics: panasonic_heat_pump/set/<name>
--
-- This driver controls Zone 1 heat curve offset (Z1_Heat_Request_Temp)
-- in the range -3..+3 °C relative to the configured heat curve.
-- Default mode and cleanup reset the offset to safe_offset only after FTW
-- wrote one; an offset set elsewhere (Home Assistant, the pump) is left alone.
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
--         min_offset: -3
--         max_offset: 3
--         safe_offset: 0
--         power_topic: Heat_Power_Consumption
--         control: true
--
-- control: false keeps the driver read-only. The metrics come in and driver_command never
-- writes Z1_Heat_Request_Temp, so Home Assistant or the pump's own controller keeps the
-- offset. DRIVER still lists the offset control: FTW reads that table from the file, and it
-- refuses an assistant's draft that changes it at run time.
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
  description  = "Panasonic Aquarea H/J/K/L/M-series heat pump via Heishamon MQTT bridge. Controls Zone 1 heat curve offset (Z1_Heat_Request_Temp) in range -3..+3 °C.",
  homepage     = "https://github.com/Egyjs/HeishaMon",
  authors      = { "Rolf (Runneval)", "Claude (Anthropic)", "FTW contributors" },
  tested_models = { "WH-SXC09H3E8" },
  verification_status = "experimental",
  verified_by = { "Rolf (Runneval)" },
  verified_at = "2026-06-21",
  verification_notes = "Existing metrics and offset control tested on WH-SXC09H3E8 (H-series) with Heishamon Large v4.1.6 on ESP32 on 2026-06-21. The new hp_power_w reading is not hardware-verified; its default topic reports heat-mode input, not total input in cooling or DHW mode. 0.8.1 resets the offset only after FTW wrote one; that change is not yet checked on hardware. 0.8.2 adds the optional control: false read-only mode; it is covered by a harness test only and not yet checked on hardware. 0.9.0 adds hp_hw_top_temp_c and hp_flow_temp_c; not yet checked on hardware.",
  -- What an operator may command, in terms a host UI can render without
  -- knowing this driver. The bounds are the defaults below; min_offset and
  -- max_offset can narrow them in config, and driver_command clamps to
  -- whichever is tighter, so a narrowed site is safe — its UI just offers a
  -- couple of steps that land on the configured limit.
  --
  -- evidence is write_ack, not readback: apply_offset returns as soon as the
  -- publish succeeds. The pump does echo the value back on
  -- main/Z1_Heat_Request_Temp, but that arrives on a later poll and nothing
  -- here waits for it or compares it. Claiming readback would tell a host
  -- the setting was confirmed when all we know is that a message left.
  controls = {
    {
      id       = "set_heat_curve_offset",
      label    = "Heat curve offset",
      evidence = "write_ack",
      input    = { type = "number", min = -3, max = 3, step = 1, unit = "°C" },
    },
  },
}

PROTOCOL = "mqtt"

-- State
local outside_temp   = nil
local outlet_temp    = nil
local inlet_temp     = nil
local target_temp    = nil
local z1_offset      = nil
local dhw_temp       = nil
local z1_water_temp  = nil
local power_w        = nil
local last_msg_ts    = 0
local last_power_ts  = 0
local STALE_AFTER_MS = 60000
-- True once FTW has sent an offset since this driver started. Default mode
-- and cleanup reset only what FTW wrote, so an offset the owner sets from
-- Home Assistant or the pump survives restarts and watchdog trips.
local ftw_wrote_offset = false

-- Config (overridable via config.yaml)
local base_topic   = "panasonic_heat_pump"
local min_offset   = -3
local max_offset   = 3
local safe_offset  = 0
local power_topic  = "Heat_Power_Consumption"
local control      = true

local function control_enabled(v)
    if v == nil then return true end
    if v == false or v == 0 then return false end
    if type(v) == "string" then
        local x = string.lower(v)
        if x == "false" or x == "no" or x == "off" or x == "0" then return false end
    end
    return true
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

-- A pump without the tank or the sensor may send a value no water has.
local function water_temp(v)
    if v > 0 and v < 100 then return v end
    return nil
end

function driver_init(config)
    host.set_make("Panasonic")

    if config then
        if config.base_topic  then base_topic  = config.base_topic                    end
        if config.min_offset  then min_offset  = tonumber(config.min_offset)  or -3   end
        if config.max_offset  then max_offset  = tonumber(config.max_offset)  or  3   end
        if config.safe_offset then safe_offset = tonumber(config.safe_offset) or  0   end
        if config.power_topic then power_topic = config.power_topic                   end
        if config.control ~= nil then control = control_enabled(config.control)       end
    end

    -- Subscribe broadly to all Heishamon topics
    local err = host.mqtt_subscribe(base_topic .. "/#")
    if err then
        host.log("error", "Heishamon: subscribe failed: " .. tostring(err))
    else
        host.log("info", "Heishamon: subscribed to " .. base_topic .. "/#")
    end

    host.log("info", "Heishamon: initialized, base_topic=" .. base_topic
        .. " offset_range=[" .. min_offset .. ".." .. max_offset .. "]"
        .. " safe_offset=" .. safe_offset
        .. " power_topic=" .. power_topic
        .. " control=" .. tostring(control))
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
            elseif msg.topic == base_topic .. "/main/DHW_Temp" then
                dhw_temp    = water_temp(val)
                last_msg_ts = now
            elseif msg.topic == base_topic .. "/main/Z1_Water_Temp" then
                z1_water_temp = water_temp(val)
                last_msg_ts   = now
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
        dhw_temp     = nil
        z1_water_temp = nil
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
    -- TOP10 is the hot water tank. TOP36 is the water to zone 1, which is not
    -- the pump's outlet while it heats the tank.
    if dhw_temp     ~= nil then host.emit_metric("hp_hw_top_temp_c",  dhw_temp,     "°C") end
    if z1_water_temp ~= nil then host.emit_metric("hp_flow_temp_c",   z1_water_temp, "°C") end
    if z1_offset    ~= nil then host.emit_metric("hp_z1_heat_offset", z1_offset,    "°C") end
    if power_w      ~= nil then host.emit_metric("hp_power_w",        power_w,      "W")  end

    return 5000
end

----------------------------------------------------------------------------
-- Control
----------------------------------------------------------------------------

local function apply_offset(offset)
    -- Clamp to valid range
    if offset < min_offset then offset = min_offset end
    if offset > max_offset then offset = max_offset end
    offset = math.floor(offset + 0.5)  -- round to nearest integer

    local topic   = base_topic .. "/set/Z1_Heat_Request_Temp"
    local payload = tostring(offset)
    local err = host.mqtt_publish(topic, payload)
    if err then
        host.log("warn", "Heishamon: publish to " .. topic .. " failed: " .. tostring(err))
        return false
    end
    host.log("info", "Heishamon: Z1_Heat_Request_Temp → " .. payload)
    return true
end

function driver_command(action, _power_w, cmd)
    if not control then
        host.log("debug", "Heishamon: control is off, not writing the offset")
        return false
    end
    if action == "set_heat_curve_offset" then
        local offset = tonumber(cmd and (cmd.offset or cmd.value))
        if offset == nil then
            host.log("warn", "Heishamon: set_heat_curve_offset missing value in cmd")
            return false
        end
        -- Mark before publishing: a failed publish may still have reached
        -- the broker, and a needless reset is the old, safe behaviour.
        ftw_wrote_offset = true
        return apply_offset(offset)
    end

    host.log("debug", "Heishamon: ignoring unsupported action=" .. tostring(action))
    return false
end

-- Return the offset FTW wrote to safe_offset, so the pump runs on its own
-- heat curve. If FTW wrote nothing since start, leave the pump alone: the
-- offset belongs to whoever set it. A failed reset keeps the mark so the
-- next default mode tries again.
local function release_offset(reason)
    if not ftw_wrote_offset then
        host.log("info", "Heishamon: " .. reason .. " — FTW wrote no offset, leaving it as is")
        return
    end
    host.log("info", "Heishamon: " .. reason .. " — resetting offset to " .. tostring(safe_offset))
    if apply_offset(safe_offset) then
        ftw_wrote_offset = false
    end
end

-- Called by Core at startup, on watchdog trips and when control is released.
function driver_default_mode()
    release_offset("default_mode")
end

function driver_cleanup()
    release_offset("cleanup")
    outside_temp = nil
    outlet_temp  = nil
    inlet_temp   = nil
    target_temp  = nil
    z1_offset    = nil
    power_w      = nil
    last_power_ts = 0
end
