-- Ferroamp: the setpoint ceiling the EnergyHub enforces, the scale measured
-- from what the ESOs deliver, and the per-ESO diagnostics.
dofile("drivers/tests/lua_harness/host_mock.lua")

local function check(cond, msg)
    if not cond then error(msg, 2) end
end

-- FTW's host.mqtt_publish returns nothing on success and an error string on
-- failure (go/internal/drivers/lua.go); the mock returns true, which the
-- driver would read as a failed publish.
local function publish_like_ftw(topic, payload)
    table.insert(host._calls, { func = "mqtt_publish", args = { topic, payload } })
    return nil
end

-- The EnergyHub takes one command at a time, so the next one goes out only
-- when it has answered. Here it carries out every command before the next
-- poll, except the ones the test refuses; test_ferroamp_one_command.lua
-- covers the timing.
local answered = {}
local function hub_answers(refused)
    local out = {}
    for _, c in ipairs(host._calls) do
        local tid = c.func == "mqtt_publish"
            and string.match(c.args[2], '"transId":"([^"]+)"')
        if tid and not answered[tid] then
            answered[tid] = true
            if not string.find(refused, tid, 1, true) then
                for _, kind in ipairs({ "response", "result" }) do
                    out[#out + 1] = { topic = "extapi/control/" .. kind,
                        payload = '{"transId":"' .. tid .. '","status":"ack","msg":""}' }
                end
            end
        end
    end
    return out
end

local function fresh_driver(config)
    host.reset()
    answered = {}
    host.mqtt_publish = publish_like_ftw
    host._millis_step = 0
    host._millis_counter = 1000
    DRIVER = nil
    dofile("drivers/lua/ferroamp.lua")
    driver_init(config or {})
end

local function at(ms) host._millis_counter = ms end

-- One ESO payload; w > 0 discharges, w < 0 charges (Ferroamp ubat*ibat sign).
local function eso(id, soc, w, fault)
    return string.format(
        '{"id":{"val":"%s"},"soc":{"val":%d},"ubat":{"val":400},"ibat":{"val":%s},"faultcode":{"val":%d}}',
        id, soc, tostring(w / 400), fault or 0)
end

local function poll(esos, extra)
    local buf = { { topic = "extapi/data/ehub",
                    payload = '{"pext":{"L1":0,"L2":0,"L3":0},"ppv":{"val":0}}' } }
    for _, e in ipairs(esos) do buf[#buf + 1] = { topic = "extapi/data/eso", payload = e } end
    local refused = ""
    for _, m in ipairs(extra or {}) do
        buf[#buf + 1] = m
        refused = refused .. m.payload
    end
    for _, m in ipairs(hub_answers(refused)) do buf[#buf + 1] = m end
    host._mqtt_buffer = buf
    driver_poll()
end

-- The last charge/discharge command on the wire: name, arg, transId.
local function last_cmd()
    for i = #host._calls, 1, -1 do
        local c = host._calls[i]
        if c.func == "mqtt_publish" and c.args[1] == "extapi/control/request" then
            local name = string.match(c.args[2], '"name":"(%a+)"')
            if name == "charge" or name == "discharge" then
                return name, tonumber(string.match(c.args[2], '"arg":(%d+)')),
                       string.match(c.args[2], '"transId":"([^"]+)"')
            end
        end
    end
    error("no battery command published")
end

local function command(t, power_w)
    at(t)
    local before = #host._calls
    check(driver_command("battery", power_w) == nil, "command failed")
    local sent = false
    for i = before + 1, #host._calls do
        sent = sent or host._calls[i].func == "mqtt_publish"
    end
    check(sent, "the command at " .. t .. " ms was not sent")
    return last_cmd()
end

local function nak(tid, msg)
    return { topic = "extapi/control/response",
             payload = string.format('{"transId":"%s","status":"nak","msg":"%s"}', tid, msg) }
end

-- 1. The hub refuses setpoints above its limit and keeps the old one. The
--    driver learns the limit from the refusal and caps there.
fresh_driver()
at(1000); poll({ eso("A", 50, 0), eso("B", 50, 0), eso("C", 50, 0) })
local _, arg, tid = command(1100, 24000)
check(arg == 24000, "first command before any refusal should go out as asked, got " .. arg)
at(1500); poll({ eso("A", 50, 0), eso("B", 50, 0), eso("C", 50, 0) },
               { nak(tid, "Max allowed power level is 18000.0 W.") })
_, arg = command(1600, 24000)
check(arg == 18000, "after the refusal the setpoint should be capped at 18000, got " .. arg)
check(host._metrics.ehub_max_w.value == 18000, "ehub_max_w metric should report 18000")
at(1650); poll({ eso("A", 50, 0), eso("B", 50, 0), eso("C", 50, 0) })
_, arg = command(1700, -24000)
check(arg == 18000, "the cap applies to discharge too, got " .. arg)

-- 1b. A configured ceiling caps from the first command; a lower learned
--     limit still wins.
fresh_driver({ ehub_max_w = 12000 })
at(1000); poll({ eso("A", 50, 0), eso("B", 50, 0) })
_, arg, tid = command(1100, 15000)
check(arg == 12000, "configured ehub_max_w should cap at 12000, got " .. arg)
at(1500); poll({ eso("A", 50, 0), eso("B", 50, 0) },
               { nak(tid, "Max allowed power level is 10000.0 W.") })
_, arg = command(1600, 15000)
check(arg == 10000, "a lower learned limit should win over the config, got " .. arg)

-- 2. One ESO stuck at its limit; the other two deliver a quarter of the
--    on-wire setpoint each (half in total), as on the 3-ESO site in Dec 2026.
--    N/active alone gives 1.5x and 75% of the target; the measured scale
--    climbs towards 2.0x.
fresh_driver()
local function stuck_site(t, on_wire)
    at(t)
    poll({ eso("A", 10, 0, 520), eso("B", 40, on_wire / 4), eso("C", 40, on_wire / 4) })
end
at(0); poll({ eso("A", 12, 1300), eso("B", 40, 1300), eso("C", 40, 1300) })
_, arg = command(100, -4000)
check(arg == 4000, "first discharge should go out unscaled, got " .. arg)
stuck_site(3500, arg)
_, arg = command(3600, -4000)
check(arg == 7000, "first measurement should move 1.5x halfway to 2.0x (7000), got " .. arg)
local t = 3600
for round = 1, 6 do
    stuck_site(t + 3500, arg)
    t = t + 3600
    _, arg = command(t, -4000)
end
check(arg >= 7900 and arg <= 8000,
      "measured scale should settle near 2.0x (8000) and never above, got " .. arg)
check(host._metrics.eso_dispatch_on_wire_w.value == -arg, "on-wire metric should match the command")

-- 3. The stuck unit recovers and all three share the setpoint again. The
--    bound drops to 1.5x at once, and the next settled measurement takes the
--    scale straight back to 1.0x.
local even = arg / 3
at(t + 1000); poll({ eso("A", 15, even), eso("B", 40, even), eso("C", 40, even) })
t = t + 1100
_, arg = command(t, -4000)
check(arg == 6000, "with every unit active the scale may not pass 1.5x, got " .. arg)
even = arg / 3
at(t + 3500); poll({ eso("A", 15, even), eso("B", 40, even), eso("C", 40, even) })
t = t + 3600
_, arg = command(t, -4000)
check(arg == 4000, "over-delivery should take the scale straight back to 1.0x, got " .. arg)

-- 4. A refused command teaches nothing: the hub kept its old setpoint.
fresh_driver()
at(0); poll({ eso("A", 12, 1300), eso("B", 40, 1300), eso("C", 40, 1300) })
_, arg, tid = command(100, -4000)
at(3500)
poll({ eso("A", 10, 0, 520), eso("B", 40, 1000), eso("C", 40, 1000) },
     { nak(tid, "Other transaction in progress"),
       { topic = "extapi/control/result",
         payload = '{"transId":"another client","status":"ack","msg":""}' } })
_, arg = command(3600, -4000)
check(arg == 6000, "after a refusal only the N/active estimate (1.5x) applies, got " .. arg)

-- 5. A command sooner than LEARN_SETTLE_MS after the last one teaches nothing.
fresh_driver()
at(0); poll({ eso("A", 12, 1300), eso("B", 40, 1300), eso("C", 40, 1300) })
command(100, -4000)
stuck_site(1500, 4000)
_, arg = command(1600, -4000)
check(arg == 6000, "an unsettled measurement must not move the scale, got " .. arg)

-- 6. A pack that delivers keeps exactly 1.0x, also when it falls 2% short.
fresh_driver()
at(0); poll({ eso("A", 50, 1000), eso("B", 50, 1000), eso("C", 50, 1000) })
_, arg = command(100, -3000)
t = 100
for round = 1, 4 do
    local each = arg * 0.98 / 3
    at(t + 3500); poll({ eso("A", 50, each), eso("B", 50, each), eso("C", 50, each) })
    t = t + 3600
    _, arg = command(t, -3000)
end
check(arg == 3000, "a pack within the dead band should stay at 1.0x, got " .. arg)
check(host._metrics.eso_dispatch_scale_x1000.value == 1000, "scale metric should read 1000")

-- 7. A direction flip starts over at 1.0x.
fresh_driver()
at(0); poll({ eso("A", 12, 1300), eso("B", 40, 1300), eso("C", 40, 1300) })
_, arg = command(100, -4000)
stuck_site(3500, arg)
_, arg = command(3600, -4000)
check(arg == 7000, "setup: learned scale expected, got " .. arg)
at(7100); poll({ eso("A", 10, 0, 520), eso("B", 40, -1000), eso("C", 40, -1000) })
local name
name, arg = command(7200, 3000)
check(name == "charge" and arg == 3000, "a flip to charge should go out unscaled, got " .. name .. " " .. arg)

-- 8. Idle forgets what was learned.
_, arg = command(7300, 0)
at(10800); poll({ eso("A", 10, 0, 520), eso("B", 40, 1000), eso("C", 40, 1000) })
at(10850); poll({ eso("A", 10, 0, 520), eso("B", 40, 1000), eso("C", 40, 1000) })
_, arg = command(10900, -4000)
check(arg == 4000, "after idle the next discharge starts unscaled, got " .. arg)

-- 9. Per-ESO power, SoC and fault code on a multi-ESO site; none on one ESO.
fresh_driver()
at(0); poll({ eso("21010021", 8, 0, 520), eso("A-1", 40, 2000) })
check(host._metrics.eso_21010021_w.value == 0, "per-ESO power missing")
check(host._metrics.eso_21010021_faultcode.value == 520, "per-ESO fault code missing")
check(math.abs(host._metrics.eso_21010021_soc.value - 0.08) < 1e-9, "per-ESO SoC should be a fraction")
check(host._metrics.eso_a_1_w.value == -2000, "per-ESO power uses site sign (+ = charging)")
fresh_driver()
at(0); poll({ eso("ONLY", 50, 500) })
check(host._metrics.eso_only_w == nil, "a single ESO should not get per-ESO metrics")

print("ferroamp delivery tests passed")
