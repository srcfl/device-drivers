-- heishamon: hot water and zone 1 water temperature.
--
-- Usage: lua55 test_heishamon_water_temps.lua

local script_dir = arg[0]:match("(.*/)") or "./"
dofile(script_dir .. "host_mock.lua")

local failed = 0
local function eq(what, got, want)
    if got ~= want then
        failed = failed + 1
        io.stderr:write(string.format("FAIL %s: got %s, want %s\n", what, tostring(got), tostring(want)))
    end
end

local now = 1000
host.reset()
host.millis = function() return now end
dofile(script_dir .. "../../../drivers/lua/heishamon.lua")
driver_init({})

local function poll(topic, payload)
    host._metrics = {}
    host._mqtt_buffer = topic and { { topic = "panasonic_heat_pump/main/" .. topic, payload = payload } } or {}
    driver_poll()
    local function m(name) return host._metrics[name] and host._metrics[name].value end
    return m("hp_hw_top_temp_c"), m("hp_flow_temp_c")
end

local hw, flow = poll("Outside_Temp", "3")
eq("no tank heard", hw, nil)
eq("no zone heard", flow, nil)
hw = poll("DHW_Temp", "48")
eq("hot water", hw, 48)
hw, flow = poll("Z1_Water_Temp", "31")
eq("hot water kept", hw, 48)
eq("zone 1 water", flow, 31)
for _, bad in ipairs({ "-128", "0", "127", "x" }) do
    hw = poll("DHW_Temp", "48")
    eq("before " .. bad, hw, 48)
    hw = poll("DHW_Temp", bad)
    eq("after " .. bad, hw, bad == "x" and 48 or nil)
end
poll("DHW_Temp", "48")
now = now + 61000
hw, flow = poll()
eq("stale hot water", hw, nil)
eq("stale zone 1 water", flow, nil)

if failed > 0 then
    print("FAILED " .. failed)
    os.exit(1)
end
print("PASS")
