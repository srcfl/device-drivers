-- Generic MQTT room sensor: JSON and plain payloads, stale drop, bounds, read-only.
dofile("drivers/tests/lua_harness/host_mock.lua")

local now_ms = 10000
host.millis = function() return now_ms end

local function last_metrics()
    local m = {}
    for _, c in ipairs(host._calls) do
        if c.func == "emit_metric" then
            m[c.args[1]] = c.args[2]
        end
    end
    return m
end

-- 1. JSON payload (Zigbee2MQTT style)
host.reset()
dofile("drivers/lua/mqtt_room_sensor.lua")
driver_init({ topic = "zigbee2mqtt/living", stale_after_s = 60 })
host.mqtt_messages = function()
    return { { topic = "zigbee2mqtt/living", payload = "{\"temperature\": 21.4, \"humidity\": 46.5}" } }
end
driver_poll()
local m = last_metrics()
assert(m.room_temp_c == 21.4, "expected 21.4, got " .. tostring(m.room_temp_c))
assert(m.humidity_pct == 46.5, "expected 46.5, got " .. tostring(m.humidity_pct))

-- 2. Stale reading must be dropped, not re-emitted
host._calls = {}
host.mqtt_messages = function() return {} end
now_ms = now_ms + 61000
driver_poll()
m = last_metrics()
assert(m.room_temp_c == nil, "stale room_temp_c must be dropped")
assert(m.humidity_pct == nil, "stale humidity_pct must be dropped")

-- 3. Plain numeric payload + separate humidity topic (ESPHome / HA style)
host.reset()
dofile("drivers/lua/mqtt_room_sensor.lua")
driver_init({ topic = "home/tv_room/temp", humidity_topic = "home/tv_room/hum" })
host.mqtt_messages = function()
    return {
        { topic = "home/tv_room/temp", payload = "20.8" },
        { topic = "home/tv_room/hum",  payload = "51" },
        { topic = "other/topic",       payload = "99.9" },
    }
end
driver_poll()
m = last_metrics()
assert(m.room_temp_c == 20.8, "expected 20.8")
assert(m.humidity_pct == 51, "expected 51")

-- 4. Out-of-range temperature ignored; read-only refuses commands
host._calls = {}
host.mqtt_messages = function()
    return { { topic = "home/tv_room/temp", payload = "999" } }
end
driver_poll()
m = last_metrics()
assert(m.room_temp_c == 20.8, "out-of-range temp should not overwrite valid reading")
assert(driver_command("set_setpoint", 0, { value = 22 }) == false, "driver must be read-only")

print("mqtt_room_sensor ok")
