-- Ferroamp: one command at a time, against a model of the EnergyHub.
--
-- The model follows the External API specification, revision E, chapter 5: a
-- request gets an ack or nak on control/response, an accepted one a result on
-- control/result, and until that result every other request is refused. The
-- specification gives no times; the model answers after 0.5 s and reports the
-- result 10 s after the ack. Core commands every 2 s and polls every second.
dofile("drivers/tests/lua_harness/host_mock.lua")

local function check(cond, msg)
    if not cond then error(msg, 2) end
end

local ANSWER_MS, WORK_MS = 500, 10000
local clock, hub, logs

-- FTW's host.mqtt_publish returns nothing on success.
local function publish(topic, payload)
    check(topic == "extapi/control/request", "unexpected topic " .. topic)
    local req = {
        at   = clock,
        tid  = string.match(payload, '"transId":"([^"]+)"'),
        name = string.match(payload, '"name":"(%a+)"'),
        arg  = tonumber(string.match(payload, '"arg":(%d+)') or ""),
    }
    check(not hub.seen[req.tid], "transId used twice: " .. req.tid)
    hub.seen[req.tid] = true
    hub.requests[#hub.requests + 1] = req
    if hub.deaf then return nil end
    local function reply(kind, at, status, msg)
        hub.outbox[#hub.outbox + 1] = { at = at, topic = "extapi/control/" .. kind,
            payload = string.format('{"transId":"%s","status":"%s","msg":"%s"}',
                                    req.tid, status, msg) }
    end
    if clock < hub.busy_until then
        req.refused = true
        reply("response", clock + ANSWER_MS, "nak", "Other transaction in progress")
    elseif req.name == "extapiversion" then
        reply("response", clock + ANSWER_MS, "ack", "version: 1.2.1")
    elseif hub.refuse then
        req.refused = true
        reply("response", clock + ANSWER_MS, "nak", hub.refuse)
    else
        req.accepted = true
        hub.mode, hub.arg = req.name, req.arg
        hub.busy_until = clock + ANSWER_MS + WORK_MS
        reply("response", clock + ANSWER_MS, "ack", "sending cmd to ESOs")
        if not hub.no_results then
            reply("result", hub.busy_until, "ack", "all ESOs have changed setting")
        end
    end
    return nil
end

local soc = 50
local function poll()
    local buf, later = {}, {}
    for _, m in ipairs(hub.outbox) do
        if m.at <= clock then buf[#buf + 1] = m else later[#later + 1] = m end
    end
    hub.outbox = later
    buf[#buf + 1] = { topic = "extapi/data/ehub",
        payload = '{"pext":{"L1":0,"L2":0,"L3":0},"ppv":{"val":0}}' }
    -- Two ESOs that share the setpoint and deliver all of it, or hub.deliver.
    local w = 0
    if hub.mode == "discharge" then w = hub.arg elseif hub.mode == "charge" then w = -hub.arg end
    w = w * (hub.deliver or 1)
    for _, id in ipairs({ "A", "B" }) do
        buf[#buf + 1] = { topic = "extapi/data/eso", payload = string.format(
            '{"id":{"val":"%s"},"soc":{"val":%d},"ubat":{"val":400},"ibat":{"val":%s}}',
            id, soc, tostring(w / 2 / 400)) }
    end
    host._mqtt_buffer = buf
    driver_poll()
end

-- Run until `until_ms`, polling every second. tick(t) is Core's control tick.
local function run(until_ms, tick)
    while clock < until_ms do
        clock = clock + 100
        host._millis_counter = clock
        if tick and clock % 2000 == 0 then tick(clock) end
        if clock % 1000 == 700 then poll() end
    end
end

local function battery(w)
    check(driver_command("battery", w) == nil, "an order must not be reported as failed")
end

local function count(pred, from)
    local n = 0
    for i = from or 1, #hub.requests do
        if pred(hub.requests[i]) then n = n + 1 end
    end
    return n
end
local function refused(r) return r.refused end
local function last() return hub.requests[#hub.requests] end

-- A driver that has started and whose first `auto` has been carried out.
local function start(config)
    host.reset()
    host._millis_step = 0
    clock, soc, logs = 0, 50, {}
    hub = { seen = {}, requests = {}, outbox = {}, busy_until = 0 }
    host.mqtt_publish = publish
    host.log = function(level, msg) logs[#logs + 1] = level .. ": " .. msg end
    DRIVER = nil
    dofile("drivers/lua/ferroamp.lua")
    driver_init(config or {})
    run(12000)
    check(hub.mode == "auto" and clock >= hub.busy_until, "setup: auto should be done")
    hub.requests, logs = {}, {}
end

-- 1. An hour of changing setpoints: every request is accepted, one per
--    transaction. Version 2.2.1 got five of six refused here.
start()
run(clock + 3600000, function(t) battery(-1000 - (t / 1000) % 700) end)
check(count(refused) == 0, count(refused) .. " requests were refused in an hour")
check(#hub.requests >= 295 and #hub.requests <= 330,
      "expected a command about every 11-12 s, got " .. #hub.requests .. " in an hour")
check(host._metrics.extapi_nak_count.value == 0, "nothing to count")
check(host._metrics.extapi_timeout_count.value == 0, "every command was answered")
check(#logs == 0, "a normal hour should log nothing, got " .. tostring(logs[1]))

-- 2. The ack is only a receipt: nothing goes out before the result, and then
--    the latest order does, with everything in between dropped.
start()
battery(-1000)
local sent_at = clock
check(#hub.requests == 1 and last().arg == 1000, "a free hub gets the order at once")
run(sent_at + 10000, function(t) battery(-1000 - t / 100) end)
check(count(function(r) return r.accepted end) == 1, "setup: the first order is still running")
check(#hub.requests == 1, "an order went out before the result: " .. #hub.requests)
run(sent_at + 10400); battery(-4321)
run(sent_at + 11900)
check(#hub.requests == 2, "the waiting order should follow the result")
check(last().arg == 4321 and last().accepted, "the latest order should win, got " .. last().arg)
run(clock + 30000)
check(#hub.requests == 2, "an order is sent once; only Core repeats it")

-- 3. No answer at all: the order is given up after 3 s.
start()
hub.deaf = true
battery(-1000)
run(clock + 2900, function() battery(-2000) end)
check(#hub.requests == 1, "wait for the answer first")
run(clock + 1000)
check(#hub.requests == 2 and last().arg == 2000, "the time limit should let the next order out")
check(host._metrics.extapi_timeout_count.value == 1, "the lost request should be counted")

-- 4. An ack but never a result: the next order goes out 12 s after the request.
start()
hub.no_results = true
battery(-1000)
sent_at = clock
run(sent_at + 11900, function() battery(-2000) end)
check(#hub.requests == 1, "wait for the result until the time limit")
run(sent_at + 13000, function() battery(-2000) end)
check(#hub.requests == 2 and last().accepted, "the time limit should let the next order out")

-- 5. A stop goes out at once and on every tick until the hub accepts it, so it
--    lands no later than when the driver published on every tick.
for offset = 0, 11 do
    start()
    run(clock + 2000, function() battery(-5000) end)
    local from = #hub.requests + 1
    run(clock + 2000 * (offset % 6) + 100 * offset, function() battery(-5000) end)
    local stop_at, free = clock, hub.busy_until
    battery(0)
    check(last().at == stop_at and last().arg == 0, "a stop must not wait in the driver")
    -- The tick that would have got through: the first one with the hub free.
    local tick = stop_at
    while tick < free do tick = tick + 2000 - tick % 2000 end
    run(stop_at + 14000, function() battery(0) end)
    local first
    for i = from, #hub.requests do
        local r = hub.requests[i]
        if not first and r.arg == 0 and r.accepted then first = r.at end
    end
    check(first, "the stop never reached the hub")
    check(first <= tick,
          string.format("stop accepted at %d ms, a try on every tick gives %d", first, tick))
end

-- 5b. Held at 0 W the stop is refreshed, one request at a time.
local before = #hub.requests
run(clock + 600000, function() battery(0) end)
check(count(refused, before + 1) == 0, "a held stop should not be refused")
check(#hub.requests - before >= 49, "the hub's forced mode expires without a refresh")

-- 5c. A pack at its SoC limit is a stop too.
start()
run(clock + 4000, function() battery(-5000) end)
soc = 10
run(clock + 1000)
battery(-5000)
check(last().at == clock and last().name == "discharge" and last().arg == 0,
      "a pack at its floor must be idled at once")

-- 6. Default mode: `auto` goes out at once and, when refused, again as soon as
--    the hub is free. Nobody calls the driver again after that.
start()
run(clock + 4000, function() battery(-5000) end)
local free_at = hub.busy_until
driver_default_mode()
check(last().name == "auto" and last().at == clock and last().refused, "setup: auto is refused")
run(free_at + 1000)
check(last().name == "auto" and last().accepted, "auto should follow when the hub is free")
check(hub.mode == "auto", "the hub should be back in auto")
before = #hub.requests
run(clock + 60000)
check(#hub.requests == before, "an accepted auto is not repeated")

-- 6b. A newer order replaces a waiting `auto`.
start()
run(clock + 4000, function() battery(-5000) end)
driver_default_mode()
battery(3000)
run(hub.busy_until + 1000)
check(last().name == "charge" and last().arg == 3000, "the newer order should win over auto")
check(hub.mode == "charge", "auto must not follow the newer order")

-- 6c. `auto` also drops an order that waits.
start()
run(clock + 4000, function() battery(-5000) end)
driver_command("deinit", 0)
run(clock + 40000)
check(hub.mode == "auto", "a waiting setpoint must not follow auto")

-- 6d. Also when the first try is lost on the way.
start()
run(clock + 4000, function() battery(-5000) end)
hub.deaf = true; driver_default_mode(); hub.deaf = false
run(hub.busy_until + 1000)
check(hub.mode == "auto", "a lost auto should be sent again when the hub is free")

-- 7. Another client holds the hub. The refused order is not repeated blindly;
--    any result, also one that is not ours, lets the next order out.
start()
hub.busy_until = clock + 2300
hub.outbox = { { at = hub.busy_until, topic = "extapi/control/result",
    payload = '{"transId":"other","status":"ack","msg":"all ESOs have changed setting"}' } }
battery(-1000)
check(last().refused, "setup: the hub works for another client")
run(clock + 3000, function() battery(-2000) end)
check(#hub.requests == 2 and last().accepted and last().arg == 2000,
      "the order should go out on the other client's result")

-- 8. PV limits take turns with the battery. An accepted limit is repeated once
--    a minute, so the battery keeps its pace.
local function is_pv(r) return r.name == "pplim" end
start({ pplim_release_w = 15000 })
run(clock + 120000, function()
    battery(-1000)
    check(driver_command("curtail", 4000) == nil, "curtail failed")
end)
check(count(refused) == 0, "PV limits should not collide with battery orders")
check(count(is_pv) >= 2 and count(is_pv) <= 3,
      "an unchanged PV limit should go out about once a minute, got " .. count(is_pv))
check(#hub.requests - count(is_pv) >= 7, "the battery should keep most turns")

-- 8b. Core releases the limit once. It must arrive although the hub is busy.
run(clock + 2000, function() battery(-1000) end)
check(clock < hub.busy_until, "setup: the hub should be busy")
check(driver_command("curtail_disable", 0) == nil, "release failed")
before = #hub.requests
run(clock + 25000, function() battery(-1000) end)
check(count(function(r) return is_pv(r) and r.arg == 15000 and r.accepted end, before + 1) == 1,
      "the release should reach the hub, once")

-- 8c. A limit that still waits when Core lets go must not go out afterwards.
start()
battery(-1000)
driver_command("curtail", 4000)
driver_command("curtail_disable", 0)
run(clock + 30000)
check(count(is_pv) == 0, "a withdrawn PV limit was sent")

-- 8d. A stop goes before a PV limit that waits.
start()
battery(-5000)
driver_command("curtail", 4000)
free_at = hub.busy_until
hub.deaf = true; battery(0); hub.deaf = false   -- the first try gets lost
run(free_at + 1000)
check(hub.requests[3] and hub.requests[3].name == "discharge" and hub.requests[3].arg == 0,
      "the stop should go before the PV limit")

-- 9. The measured ESO scale moves once per command the hub carried out, not
--    once per tick that waits: halfway from 1.0x to 1.25x, then halfway again.
start()
hub.deliver = 0.8
run(clock + 36000, function() battery(-2000) end)
check(hub.requests[1].arg == 2000 and hub.requests[2].arg == 2250
      and hub.requests[3].arg == 2375,
      string.format("expected 2000, 2250, 2375 W on the wire, got %d, %d, %d",
          hub.requests[1].arg, hub.requests[2].arg, hub.requests[3].arg))

-- 10. Refusals are counted one by one but logged once per reason and hour.
start()
hub.refuse = "no available ESOs detected in system"
run(clock + 2 * 3600000, function() battery(-1000) end)
local naks = count(refused)
check(naks > 1000, "setup: expected many refusals, got " .. naks)
run(clock + 1000)
check(host._metrics.extapi_nak_count.value == naks, "every refusal should be counted")
check(#logs >= 2 and #logs <= 3, "expected two or three lines in two hours, got " .. #logs)
check(string.find(logs[1], "refused 1 command(s), latest: no available ESOs", 1, true),
      "the first refusal should be logged at once, got " .. logs[1])
check(string.find(logs[2], "since the last report", 1, true), "got " .. logs[2])
hub.refuse = "something new"
run(clock + 3000, function() battery(-1000) end)
check(string.find(table.concat(logs, "\n"), "refused 1 command(s), latest: something new", 1, true),
      "a new reason should be logged at once")

print("ferroamp one-command tests passed")
