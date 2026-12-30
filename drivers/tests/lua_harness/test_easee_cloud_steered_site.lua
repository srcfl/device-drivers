-- Core sets config._loadpoint when a loadpoint uses the driver. That charger is
-- FTW's: the stand-down at driver start pauses it and holds 0 A, before any
-- order, and the first order starts the car again. Without the key the site may
-- only read the charger, which test_easee_cloud_read_only_site covers.
dofile("drivers/tests/lua_harness/host_mock.lua")
local driver = "drivers/lua/easee_cloud.lua"

local fail_reads = false
local real_get = host.http_get
host.http_get = function(url, headers)
    if fail_reads and url:find("/observations?ids=", 1, true) then return nil, "HTTP 503" end
    return real_get(url, headers)
end

local function boot(loadpoint)
    host.reset()
    fail_reads = false
    host._http_responses["/accounts/login"] = '{"accessToken":"test","expiresIn":3600}'
    host._http_responses["/config"] = '{"maxChargerCurrent":16}'
    host._http_responses["/settings"] = '{}'
    host._http_responses["/commands/"] = '{}'
    host._http_responses["/sessions/ongoing"] = '{}'
    dofile(driver)
    driver_init({email="test@example.invalid", password="test", serial="TEST123", _loadpoint=loadpoint})
end

-- Every POST that could change what the charger does, as "path body".
local function writes()
    local out = {}
    for _, call in ipairs(host._calls) do
        if call.func == "http_post" and (call.args[1]:find("/settings", 1, true) or
            call.args[1]:find("/commands/", 1, true)) then
            table.insert(out, call.args[1]:match("TEST123(.*)$") .. " " .. tostring(call.args[2]))
        end
    end
    return out
end

local observation_sequence = 0
local function poll(mode, dyn, cur)
    observation_sequence = observation_sequence + 1
    local stamp = string.format("2026-01-01T08:00:00.%06dZ", observation_sequence)
    host._http_responses["/observations?ids="] = host.json_encode({
        {id=109,value=mode}, {id=120,value=(cur or 0)*0.69,timestamp=stamp}, {id=121,value=1},
        {id=124,value=100}, {id=48,value=dyn}, {id=183,value=cur or 0},
    })
    driver_poll()
end
local function later(ms) host._millis_counter = host._millis_counter + ms end
local TEN = {phase_mode="3p", voltage=230, max_amps_per_phase=16, cap_amps_per_phase=10}

local function assert_stood_down(w, from, why)
    assert(#w == from + 2 and w[from + 1]:find("pause_charging", 1, true) and
        w[from + 2]:find('"dynamicChargerCurrent"%s*:%s*0%D'),
        why .. ": " .. table.concat(w, ", "))
end

-- 1. FTW starts after a crash while the car charges at 16 A. Core runs the
-- stand-down before the first poll and before any order: pause and 0 A.
boot(true)
driver_default_mode()
assert_stood_down(writes(), 0, "no stand-down at start on a charger FTW steers")
-- It holds: a limit that rises again gets 0 A as a command.
later(11000); poll(2, 16)
local w = writes()
assert(#w == 3 and w[3]:find("set_dynamic_charger_current", 1, true) and w[3]:find('"amps"%s*:%s*0%D'),
    "0 A not held after the stand-down at start: " .. table.concat(w, ", "))

-- 2. Easee's reads fail, so Core gets no telemetry and sends no order. The
-- stand-down does not need a read.
boot(true)
fail_reads = true
driver_default_mode()
assert_stood_down(writes(), 0, "no stand-down while Easee's reads fail")
driver_poll()
assert(#writes() == 2, "a failed read undid the stand-down")

-- 3. A clean stop left the charger paused at 0 A. The new run's stand-down
-- knows the pause, so Core's first order offers current and resumes.
boot(true)
driver_default_mode()
later(6000); poll(2, 0)
local before = #writes()
assert(driver_command("ev_set_current", 6900, TEN))
w = writes()
local offered, resumed
for i = before + 1, #w do
    if w[i]:find('"dynamicChargerCurrent"%s*:%s*10%D') then offered = i end
    if w[i]:find("resume_charging", 1, true) then resumed = i end
end
assert(offered and resumed and offered < resumed,
    "the first order after a restart did not resume the charger: " .. table.concat(w, ", "))

-- 4. Only true counts. An older Core sends no key, and then the driver waits
-- for an order, as before.
for _, value in ipairs({"none", false, "true", 1}) do
    if value == "none" then boot(nil) else boot(value) end
    driver_default_mode()
    later(11000); poll(3, 16, 16)
    assert(#writes() == 0, "stood down without _loadpoint = true: " .. tostring(value))
end

-- 5. A start without the key after one with it: the old answer is gone.
boot(true)
boot(nil)
driver_default_mode()
assert(#writes() == 0, "_loadpoint carried over a driver restart")

-- 6. Core believes the return value. A stand-down that did not reach the
-- charger is false, and the cloud is asked again only after a minute.
local real_post = host.http_post
local down = {}
host.http_post = function(url, body, headers)
    for _, part in ipairs(down) do
        if url:find(part, 1, true) then
            table.insert(host._calls, {func="refused_post", args={url}})
            return nil, "HTTP 503"
        end
    end
    return real_post(url, body, headers)
end
local function refused()
    local n = 0
    for _, call in ipairs(host._calls) do if call.func == "refused_post" then n = n + 1 end end
    return n
end

for _, case in ipairs({
    {name="login down", down={"/accounts/login"}, held=false},
    {name="pause and limit refused", down={"/commands/pause_charging", "/settings"}, held=false},
    {name="only the limit refused", down={"/settings"}, held=true},
    {name="only the pause refused", down={"/commands/pause_charging"}, held=true},
}) do
    down = {}
    boot(true)
    host._millis_counter = host._millis_counter + 7200000    -- the login is old
    down = case.down
    assert(driver_default_mode() == case.held, case.name .. ": wrong answer to Core")
    if not case.held then
        local tries = refused()
        later(30000)
        assert(driver_default_mode() == false, case.name .. ": a wait read as stood down")
        assert(refused() == tries, case.name .. ": asked again within a minute")
        down = {}
        later(31000)
        assert(driver_default_mode() == true, case.name .. ": not stood down once the cloud answered")
        local sent = table.concat(writes(), ", ")
        assert(sent:find("pause_charging", 1, true) and sent:find('"dynamicChargerCurrent"%s*:%s*0%D'),
            case.name .. ": " .. sent)
    end
end

-- 7. An order after a failed stand-down: the next stand-down is due at once.
down = {}
boot(true)
down = {"/commands/pause_charging", "/settings"}
assert(driver_default_mode() == false)
later(6000)
down = {}
driver_command("ev_set_current", 6900, TEN)
assert(driver_default_mode() == true, "the stand-down after an order waited")

print("Easee steered site: passed")
