-- heishamon is read-only. It declares no controls, refuses every command and never publishes,
-- whatever an older config says about control or the offset limits. The metrics still arrive.
dofile("drivers/tests/lua_harness/host_mock.lua")

-- FTW's host.mqtt_publish returns nothing on success; record every publish.
host.mqtt_publish = function(topic, payload)
    table.insert(host._calls, { func = "mqtt_publish", args = { topic, payload } })
    return nil
end

local function publish_count()
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func == "mqtt_publish" then n = n + 1 end
    end
    return n
end

local function fresh_driver(config)
    host.reset()
    dofile("drivers/lua/heishamon.lua")
    driver_init(config)
end

local configs = {
    {},
    { control = true },
    { control = "yes" },
    { control = false },
    { control = "off" },
    { control = true, min_offset = -3, max_offset = 3, safe_offset = 1 },
}

for i, config in ipairs(configs) do
    fresh_driver(config)
    assert(DRIVER.read_only == true, "config " .. i .. ": DRIVER must be read_only")
    assert(DRIVER.controls == nil or #DRIVER.controls == 0, "config " .. i .. ": controls must be empty")
    for _, action in ipairs({ "set_heat_curve_offset", "battery", "curtail" }) do
        assert(driver_command(action, 0, { value = 2, offset = 2 }) == false,
            "config " .. i .. ": " .. action .. " must be refused")
    end
    driver_default_mode()
    driver_poll()
    driver_cleanup()
    assert(publish_count() == 0, "config " .. i .. ": the driver published")
end

-- Metrics still arrive, the Zone 1 offset among them.
fresh_driver({ control = true })
host.mqtt_messages = function()
    return {
        { topic = "panasonic_heat_pump/main/Outside_Temp", payload = "4" },
        { topic = "panasonic_heat_pump/main/Z1_Heat_Request_Temp", payload = "-2" },
        { topic = "panasonic_heat_pump/main/Heat_Power_Consumption", payload = "900" },
    }
end
driver_poll()
local seen = {}
for _, c in ipairs(host._calls) do
    if c.func == "emit_metric" then seen[c.args[1]] = c.args[2] end
end
assert(seen.hp_outdoor_temp_c == 4, "outdoor temperature missing")
assert(seen.hp_z1_heat_offset == -2, "zone 1 offset reading missing")
assert(seen.hp_power_w == 900, "power missing")
assert(publish_count() == 0, "polling published")

print("heishamon read-only ok")
