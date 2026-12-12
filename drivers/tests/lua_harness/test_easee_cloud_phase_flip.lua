dofile("drivers/tests/lua_harness/host_mock.lua")
-- A mid-session phase flip only takes effect when the charger restarts the
-- session. resume_charging in the same command as the pause continues that
-- session, so the driver resumes only once a later poll proves the charger
-- stopped after the pause, or the wait runs out (srcfl/device-drivers#159).
local driver = "drivers/lua/easee_cloud.lua"
local RS = "\30"
local SERIAL = "TEST123"

-- Easee's source times: host.millis() 0 is 2026-12-09T10:00:00Z.
local function now() return host._millis_counter end
local function later(ms) host._millis_counter = host._millis_counter + ms end
local function iso(ms)
    local total = 36000000 + ms
    local s = math.floor(total / 1000)
    return string.format("2026-12-09T%02d:%02d:%02d.%03dZ",
        math.floor(s / 3600), math.floor(s / 60) % 60, s % 60, total % 1000)
end

-- POSTs to a URL containing fail_post fail like a 503, after being recorded.
-- GETs of observations fail the same way while fail_get is set.
local fail_post, fail_get
local real_post, real_get = host.http_post, host.http_get
host.http_post = function(url, body, headers)
    local resp = real_post(url, body, headers)
    if fail_post and url:find(fail_post, 1, true) then return nil, "HTTP 503" end
    return resp
end
host.http_get = function(url, headers)
    if fail_get and url:find("/observations", 1, true) then return nil, "HTTP 503" end
    return real_get(url, headers)
end

local function boot(opts)
    opts = opts or {}
    host.reset()
    host._millis_step = 0
    host._ws_granted = opts.ws == true
    fail_post, fail_get = nil, nil
    host._http_responses["/accounts/login"] = '{"accessToken":"test","expiresIn":3600}'
    host._http_responses["/config"] = '{"maxChargerCurrent":16}'
    host._http_responses["/sessions/ongoing"] = '{}'
    host._http_responses["/commands/"] = '{}'
    host._http_responses["/settings"] = '{}'
    dofile(driver)
    driver_init({email="test@example.invalid", password="test", serial=SERIAL})
end

local function posts(path)
    local n = 0
    for _, call in ipairs(host._calls) do
        if call.func == "http_post" and string.find(call.args[1], path, 1, true) then n = n + 1 end
    end
    return n
end
local function pauses() return posts("/commands/pause_charging") end
local function resumes() return posts("/commands/resume_charging") end
local function rest_reads()
    local n = 0
    for _, call in ipairs(host._calls) do
        if call.func == "http_get" and string.find(call.args[1], "/observations?ids=", 1, true) then n = n + 1 end
    end
    return n
end
local function amps_written()
    local last
    for _, call in ipairs(host._calls) do
        if call.func == "http_post" and string.find(call.args[1], "/settings", 1, true) then
            local body = host.json_decode(call.args[2])
            if body.dynamicChargerCurrent ~= nil then last = body.dynamicChargerCurrent end
        end
    end
    return last
end
local function logged(text)
    local n = 0
    for _, line in ipairs(host._logs) do
        if line:find(text, 1, true) then n = n + 1 end
    end
    return n
end
local function sample()
    local rows = host._emitted.ev or {}
    return rows[#rows], #rows
end

-- rest sets the next REST reply: op_mode as Easee recorded it at mode_at,
-- power recorded now, so each read carries a newer power sample.
local function rest(mode, mode_at, kw)
    host._http_responses["/observations?ids="] = host.json_encode({
        {id=109, value=mode, timestamp=iso(mode_at)},
        {id=120, value=kw or 0, timestamp=iso(now())},
        {id=121, value=1.5, timestamp=iso(mode_at)},
    })
end
local function poll(ms) later(ms or 0); return driver_poll() end

local AUTO = {phase_mode="auto", voltage=230, max_amps_per_phase=16}
local ONE = {phase_mode="1p", voltage=230, max_amps_per_phase=16}
local THREE = {phase_mode="3p", voltage=230, max_amps_per_phase=16}
local function offer(w, cmd) return driver_command("ev_set_current", w, cmd or THREE) end

-- charging_on_one_phase: a session charging on 1Φ since t = 0.
local function charging_on_one_phase()
    rest(3, 0, 3.0)
    poll(1000)
    assert(offer(3000, ONE))
    poll(1000)
end
-- flip_to_three: Core's next order needs 3Φ. Returns the time of the pause.
local function flip_to_three()
    local before = pauses()
    assert(offer(9000, THREE), "flip command failed")
    assert(pauses() == before + 1, "mid-session flip did not pause")
    return now()
end

-- 1. The sequence from #159: no resume in the flip's command, nor while a
-- poll shows charging, nor after an offline or failed poll; one resume once
-- a poll shows the charger stopped.
boot()
later(1000)
assert(offer(3000, AUTO))
assert(pauses() == 0, "first command of a session paused the charger")
later(120000) -- past the 90 s phase hold
assert(offer(9000, AUTO))
assert(pauses() == 1, "mid-session flip did not pause")
assert(resumes() == 0, "resumed in the same command as the flip pause")
rest(3, 0, 3.5); poll(1000)
assert(offer(9000, AUTO))
assert(resumes() == 0, "resumed while the poll still showed charging")
rest(2, now(), 0); poll(1000)
rest(0, now(), 0); poll(1000)
assert(offer(9000, AUTO))
assert(resumes() == 0, "offline poll left an old stop observation valid")
rest(2, now(), 0); poll(1000)
host._http_responses["/observations?ids="] = "not JSON"
poll()
assert(offer(9000, AUTO))
assert(resumes() == 0, "failed poll left an old stop observation valid")
rest(2, now(), 0); poll(1000)
assert(offer(9000, AUTO))
assert(resumes() == 1, "did not resume once a poll showed charging had stopped")
later(5000)
assert(offer(9000, AUTO))
assert(resumes() == 1, "resumed again after the flip completed")
-- The phase hold still keeps the charger on 3Φ for 90 s.
assert(offer(3000, AUTO))
assert(pauses() == 1, "flipped back within the phase hold")

-- 2. A charger charging at the pause must be seen stopped by a reading Easee
-- recorded after every op_mode and power reading the driver held then
-- (charging since t = 0, power at t = 10 s). A late stop, a stale reply and
-- a stop at the newest held source time all arrive after the pause, are
-- accepted and reported, and do not count.
boot()
later(10000)
charging_on_one_phase()
local paused_at = flip_to_three()
rest(2, 9000, 0); poll(2000)
assert(sample().op_mode == 2, "the late reading was not accepted")
assert(offer(9000)); assert(resumes() == 0, "a stop older than the newest held reading was taken as proof")
rest(2, -5000, 0); poll(2000)
assert(sample().op_mode == 2, "the stale reading was not accepted")
assert(offer(9000)); assert(resumes() == 0, "a reply older than the held charging state was taken as proof")
rest(2, 10000, 0); poll(2000)
assert(offer(9000)); assert(resumes() == 0, "a stop at the newest held source time was taken as proof")
rest(2, paused_at + 3000, 0); poll(2000)
assert(offer(9000)); assert(resumes() == 1, "a stop recorded after the pause did not resume")
assert(logged("charger stopped after the phase flip") == 1, "the proven resume was not logged")

-- 3. A charger already not charging at the pause has nothing to stop: the
-- first poll after the pause that still shows it stopped is enough. A
-- stale reply older than the state held at the pause is not.
boot()
later(10000)
rest(2, 5000, 0); poll(1000)
assert(offer(3000, ONE)); poll(1000)
paused_at = flip_to_three()
assert(offer(9000)); assert(resumes() == 0, "resumed with no poll after the pause")
rest(2, 1000, 0); poll(2000)
assert(sample().op_mode == 2, "the stale reply was not accepted")
assert(offer(9000)); assert(resumes() == 0, "a stale reply was taken as proof")
rest(2, 5000, 0); poll(2000)
assert(offer(9000)); assert(resumes() == 1, "a stopped charger confirmed after the pause did not resume")

-- 4. op_mode 0, a failed read and a rejected observation prove nothing.
boot()
later(10000)
charging_on_one_phase()
paused_at = flip_to_three()
rest(0, paused_at + 1000, 0); poll(2000)
assert(offer(9000)); assert(resumes() == 0, "op_mode 0 was taken as a stop")
rest(2, paused_at + 3000, 0)
fail_get = true; poll(2000); fail_get = nil
assert(offer(9000)); assert(resumes() == 0, "a failed read was taken as a stop")
-- A stop after the pause, in a reply whose power is older than the last
-- accepted sample: the poll is rejected.
host._http_responses["/observations?ids="] = host.json_encode({
    {id=109, value=2, timestamp=iso(paused_at + 3000)},
    {id=120, value=1.0, timestamp=iso(500)},
    {id=121, value=1.5, timestamp=iso(paused_at + 3000)},
})
local _, rows = sample()
poll(2000)
assert(select(2, sample()) == rows, "the rejected reply was reported")
assert(offer(9000)); assert(resumes() == 0, "a rejected observation was taken as a stop")
rest(2, paused_at + 3000, 0); poll(2000)
assert(offer(9000)); assert(resumes() == 1, "an accepted stop after the pause did not resume")

-- 5. The SignalR stream: a late push of a stop older than the streamed
-- power held at the pause (t = 15 s) does not count; a pushed stop recorded
-- after the pause does. The poll after the flip reads REST at once instead
-- of within the minute.
local function push(...)
    local frame = ""
    for _, m in ipairs({...}) do frame = frame .. host.json_encode(m) .. RS end
    table.insert(host._ws_inbox, frame)
end
local function update(id, value, at)
    return {type=1, target="ProductUpdate",
        arguments={{mid=SERIAL, dataType=3, id=id, timestamp=iso(at), value=tostring(value)}}}
end
local function tick() push({type=6}); return poll(2000) end
local function stream_charging()
    boot({ws=true})
    later(10000)
    rest(3, 0, 3.0)
    poll()                       -- opens the stream; REST reads meanwhile
    push({})
    poll(5000)                   -- handshake answered; subscribes
    push(update(109, 3, 0), update(120, 3.0, now()), {type=3, invocationId="0"})
    assert(poll(5000) == 2000, "the stream did not come up")
    assert(offer(3000, ONE))
    tick()
end

stream_charging()
paused_at = flip_to_three()
local reads = rest_reads()
push(update(109, 2, 14000))
tick()
assert(rest_reads() == reads + 1, "the poll after the flip did not read REST")
assert(sample().op_mode == 2, "the late push was not accepted")
assert(offer(9000)); assert(resumes() == 0, "a late push of an old stop was taken as proof")
push(update(109, 2, paused_at + 3000))
tick()
assert(offer(9000)); assert(resumes() == 1, "a pushed stop after the pause did not resume")

-- A REST read that fails in the same poll leaves no proof; the next poll,
-- with the stream still vouched for, gives it.
stream_charging()
paused_at = flip_to_three()
host._http_responses["/observations?ids="] = "not JSON"
push(update(109, 2, paused_at + 1500))
tick()
assert(sample().op_mode == 2, "the streamed stop was not accepted")
assert(offer(9000)); assert(resumes() == 0, "a poll whose REST read failed was taken as proof")
tick()
assert(offer(9000)); assert(resumes() == 1, "the streamed stop did not resume after the failed read")

-- A pushed op_mode 0 is not a stop.
stream_charging()
paused_at = flip_to_three()
push(update(109, 0, paused_at + 1500))
tick(); tick()
assert(offer(9000)); assert(resumes() == 0, "a pushed op_mode 0 was taken as a stop")

-- A charger not charging at the pause needs a reading after it. A streamed
-- state from before the pause, still vouched for, is not one; the REST read
-- after the failed one is.
stream_charging()
push(update(109, 2, now()), update(120, 0, now()))
tick()
paused_at = flip_to_three()
host._http_responses["/observations?ids="] = "not JSON"
tick()                           -- the REST read after the flip fails
tick()                           -- REST not due; no push
assert(sample().op_mode == 2, "the streamed state was not accepted")
assert(offer(9000)); assert(resumes() == 0, "a streamed state from before the pause was taken as proof")
rest(2, paused_at - 2000, 0)
for _ = 1, 5 do tick() end       -- REST retries 10 s after a failed read
assert(offer(9000)); assert(resumes() == 1, "a REST read after the pause did not resume")

-- 6. Explicit commands end the hold. ev_start and ev_resume go out at once;
-- after ev_pause the next order resumes as after any pause.
boot(); later(10000); charging_on_one_phase(); flip_to_three()
assert(driver_command("ev_resume", 0, {})); assert(resumes() == 1, "ev_resume was held")
assert(offer(9000)); assert(resumes() == 1, "resumed twice")
boot(); later(10000); charging_on_one_phase(); flip_to_three()
assert(driver_command("ev_start", 0, {})); assert(posts("/commands/start_charging") == 1, "ev_start was held")
assert(offer(9000)); assert(resumes() == 0, "resumed after ev_start")
boot(); later(10000); charging_on_one_phase(); flip_to_three()
assert(driver_command("ev_pause", 0, {}))
assert(offer(9000)); assert(resumes() == 1, "ev_pause left the flip hold in place")

-- 7. A second flip while the first waits restarts the wait from its own
-- pause: a stop recorded after the first pause but before the readings
-- held at the second does not count, and the wait runs out 90 s after the
-- second pause, not the first.
boot()
later(10000)
charging_on_one_phase()
local first = flip_to_three()
rest(3, 0, 3.5); poll(2000)
later(56000)
rest(3, 0, 3.6); poll(2000)       -- still charging; power recorded 2 s before the second pause
local second = now()
assert(offer(3000, ONE)); assert(pauses() == 2, "the second flip did not pause")
assert(resumes() == 0, "the second flip resumed")
rest(2, second - 3000, 0); poll(2000)
assert(offer(3000, ONE)); assert(resumes() == 0, "a stop from before the second pause was taken as proof")
later(first + 90000 - now())
poll()
assert(offer(3000, ONE)); assert(resumes() == 0, "the first pause's timeout resumed the second flip")
rest(2, now() - 1000, 0); poll(2000)
assert(offer(3000, ONE)); assert(resumes() == 1, "a stop after the second pause did not resume")

-- 8. The hold is bounded. A charger that still reports charging 90 s after
-- the pause gets the resume with a warning, once. The phaseMode re-assert
-- still goes out during the hold.
boot()
later(10000)
charging_on_one_phase()
paused_at = flip_to_three()
rest(3, 0, 9.0)
while now() + 5000 < paused_at + 90000 do
    poll(5000)
    assert(offer(9000)); assert(resumes() == 0, "resumed before the wait ran out")
end
assert(posts("/commands/set_dynamic_charger_current") >= 1, "no phaseMode re-assert during the hold")
later(paused_at + 90000 - now())
poll()
assert(offer(9000)); assert(resumes() == 1, "the wait did not run out at 90 s")
assert(logged("within 90 s of the phase flip pause (latest: charging)") == 1, "the timeout was not logged")
-- A charger the driver cannot read is resumed too once the wait runs out.
boot()
later(10000)
charging_on_one_phase()
fail_post = "/commands/resume_charging"
paused_at = flip_to_three()
fail_get = true
later(89000); poll()
assert(offer(9000)); assert(resumes() == 0, "resumed an unreadable charger before the wait ran out")
later(1000); poll()
assert(offer(9000)); assert(resumes() == 1, "an unreadable charger stayed held past the wait")
assert(offer(9000)); assert(resumes() == 2, "a failed resume was not retried")
assert(logged("(latest: no readable state)") == 1, "the timeout warning repeated or lacked the state")
fail_post = nil

-- 9. A 0 A order during the hold resumes nothing and keeps the hold.
boot()
later(10000)
charging_on_one_phase()
paused_at = flip_to_three()
assert(offer(0)); assert(offer(9000)); assert(resumes() == 0, "a 0 A order ended the hold")
rest(2, paused_at + 2000, 0); poll(3000)
assert(offer(0)); assert(resumes() == 0, "resumed on a 0 A order")
poll(2000)
assert(offer(9000)); assert(resumes() == 1, "did not resume after the 0 A order")

-- 10. A failed flip pause holds nothing back: the charger was not paused.
-- While an earlier flip waits, a failed pause still restarts the wait.
boot()
later(10000)
charging_on_one_phase()
fail_post = "/commands/pause_charging"
assert(offer(9000, THREE)); fail_post = nil
assert(resumes() == 0, "resumed a charger that was never paused")
assert(logged("the new phase count may not take effect until the charger stops") == 1, "failed pause not logged")
assert(logged("resume waits") == 0, "a failed pause started a hold")
rest(2, now(), 0); poll(2000)
assert(offer(9000)); assert(resumes() == 0, "resumed a charger the driver never paused")
boot()
later(10000)
charging_on_one_phase()
paused_at = flip_to_three()
rest(2, paused_at + 2000, 0); poll(3000)
fail_post = "/commands/pause_charging"
assert(offer(3000, ONE)); fail_post = nil
assert(resumes() == 0, "resumed on a stop from before a later phaseMode write")
poll(2000)
assert(offer(3000, ONE)); assert(resumes() == 1, "the restarted wait did not resume")

-- 11. A failed phaseMode write fails the order; the retry pauses again and
-- the wait runs from that pause.
boot()
later(10000)
charging_on_one_phase()
fail_post = "/settings"
assert(not offer(9000, THREE), "a failed phaseMode write did not fail the order")
fail_post = nil
assert(pauses() == 1 and resumes() == 0)
later(2000)
paused_at = flip_to_three()
assert(resumes() == 0, "the retried flip resumed")
rest(2, paused_at + 2000, 0); poll(3000)
assert(offer(9000)); assert(resumes() == 1, "the retried flip did not resume")

-- 12. driver_default_mode pauses too and ends the hold; Core's next order
-- resumes as after any pause. A stand-down whose pause failed keeps it.
boot(); later(10000); charging_on_one_phase(); flip_to_three()
driver_default_mode()
assert(offer(9000)); assert(resumes() == 1, "the stand-down left the flip hold in place")
boot(); later(10000); charging_on_one_phase(); flip_to_three()
fail_post = "/commands/pause_charging"; driver_default_mode(); fail_post = nil
assert(offer(9000)); assert(resumes() == 0, "a stand-down whose pause failed ended the hold")

-- 13. A reloaded driver holds nothing: its first order writes phaseMode
-- without a pause or a resume, and a later flip holds again.
boot(); later(10000); charging_on_one_phase(); flip_to_three()
dofile(driver)
driver_init({email="test@example.invalid", password="test", serial=SERIAL})
rest(3, 0, 3.0); poll(2000)
assert(offer(9000)); assert(pauses() == 1 and resumes() == 0, "the reloaded driver paused or resumed")
assert(offer(3000, ONE)); assert(pauses() == 2 and resumes() == 0, "a flip after the reload did not hold")

-- 14. Without a flip, the auto-resume is unchanged: it goes out with the
-- order, and the order follows as a command 3 s later.
boot()
later(10000)
rest(2, 0, 0); poll(1000)
assert(offer(9000)); poll(6000)
assert(driver_command("ev_pause", 0, {}))
local commands = posts("/commands/set_dynamic_charger_current")
assert(offer(9000)); assert(resumes() == 1, "a plain pause was not auto-resumed")
poll(3000)
assert(posts("/commands/set_dynamic_charger_current") == commands + 1, "no order re-sent after the resume")
-- The first order after a pause writes phaseMode with no flip pause and
-- resumes at once.
boot()
assert(driver_command("ev_pause", 0, {}))
assert(offer(9000)); assert(pauses() == 1 and resumes() == 1, "the first order after a pause was held")

-- 15. A 6 A start boost waits for the order that resumes, so its window is
-- not spent while the charger is held paused.
local ONE_CAP = {phase_mode="1p", voltage=230, max_amps_per_phase=16, cap_amps_per_phase=7.5}
local THREE_CAP = {phase_mode="3p", voltage=230, max_amps_per_phase=16, cap_amps_per_phase=10}
boot()
later(10000)
rest(2, 0, 0); poll(1000)
assert(offer(6900, THREE_CAP)); assert(amps_written() == 10)
poll(1000)
assert(offer(1380, ONE_CAP)); assert(pauses() == 1, "the 6 A flip did not pause")
assert(amps_written() == 6 and resumes() == 0, "boosted while the resume was held")
poll(2000)
assert(offer(1380, ONE_CAP)); assert(resumes() == 1, "the 6 A order did not resume")
assert(amps_written() == 7, "no start boost with the resume")

print("Easee phase flip: passed")
