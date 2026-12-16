-- HeishaMon writes to commands/SetZ1HeatRequestTemperature, skips no-op
-- writes (to reduce EEPROM wear), and rate-limits rapid changes while still
-- allowing default_mode / cleanup to reset immediately.
dofile("drivers/tests/lua_harness/host_mock.lua")

local now_ms = 100000
host.millis = function() return now_ms end
host.mqtt_publish = function(topic, payload)
    table.insert(host._calls, { func = "mqtt_publish", args = { topic, payload } })
    return nil
end

local CMD = "panasonic_heat_pump/commands/SetZ1HeatRequestTemperature"

local function publishes()
    local out = {}
    for _, c in ipairs(host._calls) do
        if c.func == "mqtt_publish" then
            assert(c.args[1] == CMD, "unexpected write topic: " .. tostring(c.args[1]))
            table.insert(out, c.args[2])
        end
    end
    return out
end

host.reset()
dofile("drivers/lua/heishamon.lua")
driver_init({ min_write_interval_s = 600 })

-- Pump reports offset -3; asking for -3 must not publish or arm reset.
host.mqtt_messages = function()
    return { { topic = "panasonic_heat_pump/main/Z1_Heat_Request_Temp", payload = "-3" } }
end
driver_poll()
assert(driver_command("set_heat_curve_offset", 0, { value = -3 }) == true)
assert(#publishes() == 0, "no-op write should have been skipped")
driver_default_mode()
assert(#publishes() == 0, "no-op write must not arm default_mode reset")

-- Changing to -2 publishes once.
assert(driver_command("set_heat_curve_offset", 0, { value = -2 }) == true)
assert(#publishes() == 1 and publishes()[1] == "-2")

-- Changing again within min_write_interval_s is refused.
now_ms = now_ms + 60000
assert(driver_command("set_heat_curve_offset", 0, { value = -1 }) == false)
assert(#publishes() == 1, "rate-limited write should not have published")

-- After min_write_interval_s elapses, change succeeds.
now_ms = now_ms + 600000
assert(driver_command("set_heat_curve_offset", 0, { value = -1 }) == true)
assert(#publishes() == 2 and publishes()[2] == "-1")

-- Default mode resets immediately even within min_write_interval_s.
now_ms = now_ms + 5000
driver_default_mode()
assert(#publishes() == 3 and publishes()[3] == "0", "default_mode must bypass rate limit")

print("heishamon write protection ok")
