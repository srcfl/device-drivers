-- A charger Core has not ordered in this run may belong to someone else: the
-- stand-down at driver start leaves it alone. Once Core has sent an order, the
-- stand-down pauses the charger and holds 0 A.
dofile("drivers/tests/lua_harness/host_mock.lua")
local driver = "drivers/lua/easee_cloud.lua"

local fail_posts = false
local real_post = host.http_post
host.http_post = function(url, body, headers)
    local resp = real_post(url, body, headers)
    if fail_posts and not url:find("/accounts/", 1, true) then return nil, "HTTP 503" end
    return resp
end

local function boot()
    host.reset()
    fail_posts = false
    host._http_responses["/accounts/login"] = '{"accessToken":"test","expiresIn":3600}'
    host._http_responses["/config"] = '{"maxChargerCurrent":16}'
    host._http_responses["/settings"] = '{}'
    host._http_responses["/commands/"] = '{}'
    host._http_responses["/sessions/ongoing"] = '{}'
    dofile(driver)
    driver_init({email="test@example.invalid", password="test", serial="TEST123"})
end

-- Every POST that could change what the charger does.
local function writes()
    local out = {}
    for _, call in ipairs(host._calls) do
        if call.func == "http_post" and (call.args[1]:find("/settings", 1, true) or
            call.args[1]:find("/commands/", 1, true)) then
            table.insert(out, call.args[1] .. " " .. tostring(call.args[2]))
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

-- 1. Driver start on a site that only reads: no write, also while another
-- controller raises the limit and the car charges.
boot()
driver_default_mode()
poll(2, 0); later(11000)
poll(2, 16); later(11000)
poll(3, 16, 16); later(11000)
poll(3, 32, 16)
local w = writes()
assert(#w == 0, "wrote to a charger Core does not steer: " .. table.concat(w, ", "))
assert(#(host._emitted.ev or {}) == 4, "the charger must still be read")

-- 2. The same for the watchdog later in the run.
driver_default_mode()
later(11000); poll(3, 16, 16)
assert(#writes() == 0, "the watchdog stopped a charger Core does not steer")

-- 3. An action the driver does not know is not steering.
assert(driver_command("battery", 1000, {}) == false)
driver_default_mode()
assert(#writes() == 0, "an unknown action counted as steering")

-- 4. After any order, the stand-down pauses, sets 0 A and holds it.
for _, action in ipairs({"ev_set_current", "ev_start", "ev_pause", "ev_resume"}) do
    boot()
    poll(2, 10)
    assert(driver_command(action, 6900, TEN))
    later(6000); poll(2, 10)
    local before = #writes()
    driver_default_mode()
    w = writes()
    assert(#w == before + 2 and w[before + 1]:find("pause_charging", 1, true) and
        w[before + 2]:find("dynamicChargerCurrent", 1, true), action .. ": no stand-down")
    later(11000); poll(2, 16)
    assert(#writes() == before + 3, action .. ": 0 A not held after the stand-down")
end

-- 5. An order whose write failed may have landed, so it counts.
boot()
poll(2, 10)
fail_posts = true
assert(not driver_command("ev_set_current", 6900, TEN))
fail_posts = false
local before = #writes()
driver_default_mode()
assert(#writes() == before + 2, "no stand-down after an order that failed")

-- 6. A new driver instance starts over.
boot()
driver_default_mode()
poll(2, 16)
assert(#writes() == 0, "steering carried over a driver restart")
print("Easee read-only site: passed")
