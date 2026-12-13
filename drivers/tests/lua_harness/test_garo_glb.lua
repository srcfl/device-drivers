-- garo_glb: decode the charger's /servlet/rest/chargebox/status answer.
--
-- The document carries the fields the driver documents. Values are made up
-- for the test, except the GLB+ quirks the driver names: it reports
-- nrOfPhases = 1 while delivering 10.8 kW at 16 A, and keeps its last power
-- and current after the car stops charging.
--
-- Usage: lua55 test_garo_glb.lua

local script_dir = arg[0]:match("(.*/)") or "./"
dofile(script_dir .. "host_mock.lua")

local ROOT = script_dir .. "../../../"
local URL = "http://charger.test:8080/servlet/rest/chargebox/status"
local failed = 0

local function fail(msg)
    failed = failed + 1
    io.stderr:write("FAIL " .. msg .. "\n")
end

local function check(ok, msg) if not ok then fail(msg) end end

local function status(o)
    o = o or {}
    local doc = {
        connector = o.connector or "CHARGING",
        currentChargingPower = o.power == nil and 10800 or o.power,
        currentChargingCurrent = 16000,
        accSessionEnergy = 4200,
        currentLimit = 16,
        currentTemperature = 31,
        latestReading = 1234567,
        nrOfPhases = 1,
        serialNumber = 12345678,
    }
    if o.power == false then doc.currentChargingPower = nil end
    return host.json_encode(doc)
end

local function run(body, config)
    host.reset()
    if body then host._http_responses[URL] = body end
    dofile(ROOT .. "drivers/lua/garo_glb.lua")
    driver_init(config or { host = "charger.test" })
    local interval = driver_poll()
    local evs = host._emitted.ev
    return interval, evs and evs[#evs] or nil
end

local function writes()
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func ~= "http_get" and c.func:match("^http_") then n = n + 1 end
        if c.func:match("^modbus_write") then n = n + 1 end
    end
    return n
end

-- Charging: power, current and session come from the charger.
local interval, ev = run(status())
check(interval == 5000, "poll interval " .. tostring(interval))
check(host._make == "GARO", "make " .. tostring(host._make))
check(host._sn == "12345678", "serial " .. tostring(host._sn))
check(ev ~= nil, "no ev emitted while charging")
if ev then
    check(ev.w == 10800, "w " .. tostring(ev.w))
    check(ev.charging == true and ev.connected == true, "charging/connected")
    check(ev.session_wh == 4200, "session_wh " .. tostring(ev.session_wh))
    check(ev.max_a == 16, "max_a " .. tostring(ev.max_a))
    check(ev.phases == nil, "nrOfPhases must not be reported")
end
check(host._metrics.ev_current_ma and host._metrics.ev_current_ma.value == 16000, "ev_current_ma")
check(host._metrics.ev_temperature_c and host._metrics.ev_temperature_c.value == 31, "ev_temperature_c")
check(host._metrics.ev_lifetime_wh and host._metrics.ev_lifetime_wh.value == 1234567, "ev_lifetime_wh")
check(writes() == 0, "driver wrote to the charger")

-- Finished: the stale power the GLB keeps is not passed on.
_, ev = run(status({ connector = "CHARGING_FINISHED" }))
check(ev and ev.w == 0 and ev.charging == false and ev.connected == true, "finished")
check(host._metrics.ev_current_ma and host._metrics.ev_current_ma.value == 0, "current while finished")

-- Unplugged (GLB+ reports SEARCH_COMM): no car, no session.
_, ev = run(status({ connector = "SEARCH_COMM" }))
check(ev and ev.connected == false and ev.w == 0 and ev.session_wh == nil, "search_comm")
_, ev = run(status({ connector = "DISCONNECTED" }))
check(ev and ev.connected == false, "disconnected")

-- An unknown state leaves the plug state out rather than guessing.
_, ev = run(status({ connector = "SOMETHING_NEW" }))
check(ev and ev.connected == nil and ev.charging == false, "unknown state")

-- Charging without a power reading: left out, never 0.
_, ev = run(status({ power = false }))
check(ev and ev.w == nil, "missing power must stay nil, got " .. tostring(ev and ev.w))

-- A charger that does not answer: nothing emitted, slower retry.
interval, ev = run(nil)
check(interval == 10000 and ev == nil, "failed read emitted or wrong interval")

-- A port in host wins and a scheme or slash is stripped.
host.reset()
host._http_responses["http://charger.test:8081/servlet/rest/chargebox/status"] = status()
dofile(ROOT .. "drivers/lua/garo_glb.lua")
driver_init({ host = "http://charger.test:8081/", port = 9999 })
check(driver_poll() == 5000, "host with port not used")

-- No host: the driver never polls.
host.reset()
dofile(ROOT .. "drivers/lua/garo_glb.lua")
driver_init({})
check(driver_poll() == 10000, "missing host")
for _, c in ipairs(host._calls) do
    if c.func == "http_get" then fail("polled without a host") end
end

if failed > 0 then
    print("FAILED " .. failed)
    os.exit(1)
end
print("PASS")
