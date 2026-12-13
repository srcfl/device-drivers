dofile("drivers/tests/lua_harness/host_mock.lua")

local STATE = "ftw/charger/zappi/state"
local COMMAND = "ftw/charger/zappi/command"

-- JSON as Home Assistant's to_json writes it, keys sorted.
local function json(m)
  local keys = {}
  for k in pairs(m) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    local v, out = m[k], nil
    if type(v) == "number" then out = string.format("%.6f", v)
    elseif type(v) == "boolean" then out = tostring(v)
    else out = string.format("%q", tostring(v)) end
    parts[#parts + 1] = string.format("%q", k) .. ":" .. out
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function message(over)
  local m = {
    available = true, power_w = 0.0, connected = true, charging = false,
    offered_a = 0.0, session_wh = 1200.0,
  }
  for k, v in pairs(over or {}) do
    if v == "nil" then m[k] = nil else m[k] = v end
  end
  return json(m)
end

local function boot(cfg)
  host.reset()
  dofile("drivers/lua/home_assistant_charger.lua")
  driver_init(cfg or {
    state_topic = STATE, command_topic = COMMAND, max_a = 16,
    make = "myenergi", model = "zappi", serial = "12345678",
  })
end

local function at(ms) host._millis_counter = ms end

local function send(payload, topic)
  host._mqtt_buffer = { { topic = topic or STATE, payload = payload } }
  driver_poll()
end

local function emits()
  return host._emitted.ev and #host._emitted.ev or 0
end

local function last()
  local rows = host._emitted.ev
  if not rows or #rows == 0 then return nil end
  return rows[#rows]
end

local function published()
  local out = {}
  for i = 1, #host._calls do
    local c = host._calls[i]
    if c.func == "mqtt_publish" then
      out[#out + 1] = { topic = c.args[1], payload = c.args[2] }
    end
  end
  return out
end

local function last_order()
  local p = published()
  if #p == 0 then return nil end
  local d = host.json_decode(p[#p].payload)
  return d, p[#p].topic
end

local function amps_sent()
  local d = last_order()
  return d and d.amps
end

local function logged(text)
  for _, l in ipairs(host._logs) do
    if l:find(text, 1, true) then return true end
  end
  return false
end

local function subscribed()
  for i = 1, #host._calls do
    if host._calls[i].func == "mqtt_subscribe" then return host._calls[i].args[1] end
  end
end

-- Identity and subscription.
boot()
assert(host._make == "myenergi" and host._model == "zappi" and host._sn == "12345678", "identity from config")
assert(subscribed() == STATE, "subscribes to the state topic")

-- A reading emits what Home Assistant said and nothing it did not.
at(1000)
send(message({ power_w = 7200.0, charging = true, offered_a = 16.0, voltage = 236.0,
  l1_a = 15.6, l2_a = 15.4, l3_a = 15.5, lifetime_wh = 2500000.0 }))
local r = last()
assert(r, "a usable message emits")
assert(r.w == 7200 and r.connected == true and r.charging == true, "power, cable, charging")
assert(r.session_wh == 1200 and r.lifetime_wh == 2500000, "energy")
assert(r.max_a == 16 and r.dynamic_limit_a == 16, "read-back current")
assert(r.phases == 3 and r.l1_v == 236, "phases from currents, voltage")
assert(r.command_stalled == false, "nothing ordered, nothing stalled")
assert(r.power_observed_at == nil, "no source time, none invented")

-- Missing fields stay out.
boot()
at(1000)
send(message({ offered_a = "nil", session_wh = "nil", charging = "nil" }))
r = last()
assert(r.max_a == nil and r.session_wh == nil and r.charging == nil, "unknown stays nil")

-- Unavailable, without power or cable, or garbage: nothing emitted, and the
-- old reading does not stay live.
boot()
at(1000)
send(message())
local n = emits()
send(message({ available = false }))
assert(emits() == n, "unavailable does not emit")
send(message())
n = emits()
send(message({ power_w = "nil" }))
assert(emits() == n, "no power, no emit")
send(message({ connected = "nil" }))
assert(emits() == n, "no cable state, no emit")
send("not json")
assert(emits() == n, "garbage does not emit")
driver_poll()
assert(emits() == n, "an unusable message cleared the reading")

-- Another topic is ignored.
boot()
at(1000)
send(message(), "ftw/charger/other/state")
assert(emits() == 0, "other topic ignored")

-- Without a state topic the driver subscribes to nothing and reads nothing.
boot({ command_topic = COMMAND, max_a = 16 })
assert(subscribed() == nil, "no state topic: no subscription")
at(1000)
send(message(), "ftw/charger/state")
assert(emits() == 0, "the default topic is not read")

-- Silence: after 90 s without a message the driver stops emitting.
boot()
at(1000)
send(message())
at(60000)
driver_poll()
n = emits()
assert(n == 2, "still emits within 90 s")
at(92000)
driver_poll()
assert(emits() == n, "silent for over 90 s: no emit")

-- observed_at becomes power_observed_at, never in the future; a reading
-- older than 180 s is dropped.
local OBSERVED = 1792082304.0
boot()
host.unix_ms = function() return (OBSERVED + 60) * 1000 end
at(1000)
send(message({ observed_at = OBSERVED }))
r = last()
assert(r.power_observed_at == "2026-10-15T16:38:24Z", "RFC 3339 from observed_at, got " .. tostring(r.power_observed_at))
assert(r.power_max_age_s == 180, "Core's widest power window")
send(message({ observed_at = OBSERVED * 1000 }))
assert(last().power_observed_at == "2026-10-15T16:38:24Z", "milliseconds are taken as such")
host.unix_ms = function() return OBSERVED * 1000 end
send(message({ observed_at = OBSERVED + 1280 }))
r = last()
assert(r.power_observed_at ~= "2026-10-15T16:59:44Z", "a Home Assistant clock ahead is held to the box's")
host.unix_ms = function() return (OBSERVED + 1280) * 1000 end
n = emits()
send(message({ observed_at = OBSERVED }))
assert(emits() == n, "a reading 1280 s old is not live")
driver_poll()
assert(emits() == n, "and it cleared the last one")
host.unix_ms = nil

-- An order becomes whole amps per phase, rounded down, published once.
boot()
at(1000)
send(message())
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == true, "order accepted")
local d, topic = last_order()
assert(topic == COMMAND, "published to the command topic")
assert(d.command == "set" and d.amps == 15 and d.phases == 3 and d.seq == 1, "11 kW on three phases is 15 A")
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == true, "same order")
assert(#published() == 1, "the same order is not published again")

-- Never above config.max_a or Core's caps; below min_a it stops.
assert(driver_command("ev_set_current", 22000, { voltage = 230 }) and amps_sent() == 16, "config.max_a caps")
assert(driver_command("ev_set_current", 22000, { voltage = 230, max_amps_per_phase = 10 }) and amps_sent() == 10, "max_amps_per_phase caps")
assert(driver_command("ev_set_current", 22000, { voltage = 230, cap_amps_per_phase = 8.7 }) and amps_sent() == 8, "cap rounds down")
assert(driver_command("ev_set_current", 3000, { voltage = 230 }) and amps_sent() == 0, "4 A is below 6 A: stop")
assert(driver_command("ev_set_current", 0, {}) and amps_sent() == 0, "0 W stops")
assert(driver_command("ev_pause", 0, {}) and amps_sent() == 0, "pause stops")

-- One phase only when the installation is one-phase and at most one phase
-- carries current.
boot({ state_topic = STATE, command_topic = COMMAND, max_a = 32, phases = 1 })
at(1000)
send(message())
driver_command("ev_set_current", 7360, { voltage = 230 })
assert(amps_sent() == 32, "7.36 kW on one phase is 32 A")
send(message({ l1_a = 10.0, l2_a = 10.0, l3_a = 10.0 }))
driver_command("ev_set_current", 6900, { voltage = 230 })
assert(amps_sent() == 10, "three loaded phases count as three, got " .. tostring(amps_sent()))
boot({ state_topic = STATE, command_topic = COMMAND, max_a = 32 })
at(1000)
send(message({ l1_a = 10.0, l2_a = 0.0, l3_a = 0.0 }))
driver_command("ev_set_current", 2300, { voltage = 230, phase_mode = "1p" })
assert(amps_sent() == 10, "a 1p order with one loaded phase divides by one")
send(message())
driver_command("ev_set_current", 2300, { voltage = 230, phase_mode = "1p" })
assert(amps_sent() == 0, "at rest a 1p order still counts three phases")

-- On/off: max_a only when the order and Core's caps allow all of it.
boot({ state_topic = STATE, command_topic = COMMAND, max_a = 32, phases = 1, on_off = true })
at(1000)
send(message())
driver_command("ev_set_current", 7680, { voltage = 230 })
assert(amps_sent() == 32, "the full step starts the charger at max_a")
driver_command("ev_set_current", 7680, { voltage = 240 })
assert(amps_sent() == 32, "and still at 240 V")
driver_command("ev_set_current", 7680, { voltage = 250 })
assert(amps_sent() == 32, "and at 250 V: the step is compared at 230 V")
driver_command("ev_set_current", 7000, { voltage = 230 })
assert(amps_sent() == 0, "less than max_a at 230 V stops it")
driver_command("ev_set_current", 7680, { voltage = 230, max_amps_per_phase = 25 })
assert(amps_sent() == 0, "a cap below max_a stops it")
assert(driver_command("ev_resume", 0, {}) == true and amps_sent() == 0, "a resume repeats a fresh stop")
at(40000)
assert(driver_command("ev_resume", 0, {}) == false and amps_sent() == 0, "no fresh order: no start under a 25 A cap")
driver_command("ev_set_current", 7680, { voltage = 230, max_amps_per_phase = 32 })
assert(amps_sent() == 32, "the cap lifted")
driver_command("ev_pause", 0, {})
assert(driver_command("ev_resume", 0, {}) == true and amps_sent() == 32, "a resume starts at max_a")

-- On/off with its own load balancing: starts from 6 A per phase, and the
-- charger sets its current. The message is still max_a or 0.
local OWN = { state_topic = STATE, command_topic = COMMAND, max_a = 16, on_off = true, own_load_balancing = true }
boot(OWN)
at(1000)
send(message())
driver_command("ev_set_current", 11040, { voltage = 230, max_amps_per_phase = 20, cap_amps_per_phase = 6 })
assert(amps_sent() == 16, "room for 6 A per phase starts it")
driver_command("ev_set_current", 11040, { voltage = 230, max_amps_per_phase = 20, cap_amps_per_phase = 5.99 })
assert(amps_sent() == 0, "less than 6 A per phase stops it")
driver_command("ev_set_current", 4140, { voltage = 250 })
assert(amps_sent() == 16, "4140 W is 6 A on three phases, compared at 230 V")
driver_command("ev_set_current", 4000, { voltage = 230 })
assert(amps_sent() == 0, "a lower order stops it")
driver_command("ev_set_current", 11040, { voltage = 230, cap_amps_per_phase = 7 })
assert(amps_sent() == 16, "a 7 A cap starts it")
at(40000)
assert(driver_command("ev_start", 0, {}) == true and amps_sent() == 16, "no fresh order: the last 7 A cap allows a start")
assert(driver_command("ev_start", 0, { cap_amps_per_phase = 5 }) == false and amps_sent() == 0, "a 5 A cap stops it")
-- The charger draws what its own limit leaves: the order holds.
driver_command("ev_set_current", 11040, { voltage = 230, cap_amps_per_phase = 6 })
local own_count = #published()
for t = 45000, 200000, 5000 do
  at(t)
  driver_command("ev_set_current", 11040, { voltage = 230, cap_amps_per_phase = 6 })
  send(message({ offered_a = 16.0, charging = true, power_w = 5500.0 }))
end
assert(#published() == own_count and last().command_stalled == false, "a lower draw is not an order not taken")
-- It starts only where min_a fits, and says nothing for a charger that
-- takes a current.
OWN.min_a = 8
boot(OWN)
at(1000)
send(message())
driver_command("ev_set_current", 11040, { voltage = 230, cap_amps_per_phase = 7 })
assert(amps_sent() == 0, "min_a 8: 7 A does not start it")
boot({ state_topic = STATE, command_topic = COMMAND, max_a = 16, own_load_balancing = true })
at(1000)
send(message())
driver_command("ev_set_current", 11040, { voltage = 230, cap_amps_per_phase = 7 })
assert(amps_sent() == 7, "without on_off the current is the cap")

local count

-- Resend: the charger does not take the order. Again after 30 s, three
-- times at most, then stalled.
boot()
at(1000)
send(message())
driver_command("ev_set_current", 11000, { voltage = 230 })
assert(#published() == 1, "first publish")
at(20000) send(message())
assert(#published() == 1, "not again within 30 s")
at(32000) send(message())
assert(#published() == 2, "again after 30 s")
at(63000) send(message())
at(94000) send(message())
assert(#published() == 4, "three resends")
assert(last().command_stalled == true, "an order not taken for 90 s is stalled")
at(125000) send(message())
at(160000) send(message())
assert(#published() == 4, "no more after three resends")
assert(last().command_stalled == false, "Core no longer orders: nothing to call stalled")
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == false, "the same order: the charger does not take it")
assert(#published() == 4, "the same order does not restart them")
driver_command("ev_set_current", 9000, { voltage = 230 })
assert(#published() == 5 and amps_sent() == 13, "a different order is published")

-- The charger takes the order: no resend, not stalled.
boot()
at(1000)
send(message())
driver_command("ev_set_current", 11000, { voltage = 230 })
at(5000) send(message({ offered_a = 15.0, charging = true, power_w = 10300.0 }))
at(40000) send(message({ offered_a = 15.0, charging = true, power_w = 10300.0 }))
at(100000) send(message({ offered_a = 15.0, charging = true, power_w = 10300.0 }))
assert(#published() == 1, "taken: no resend")
assert(last().command_stalled == false, "taken: not stalled")

-- An order the charger held for long, then it changes: no stall at once,
-- and FTW's order again after 30 s while Core keeps ordering.
boot()
at(1000)
send(message())
driver_command("ev_set_current", 11000, { voltage = 230 })
for t = 5000, 600000, 5000 do
  at(t)
  driver_command("ev_set_current", 11000, { voltage = 230 })
  send(message({ offered_a = 15.0 }))
end
assert(#published() == 1 and last().command_stalled == false, "held")
at(605000)
driver_command("ev_set_current", 11000, { voltage = 230 })
send(message({ offered_a = 10.0 }))
assert(#published() == 1 and last().command_stalled == false, "changed: no stall, no publish at once")
at(631000)
driver_command("ev_set_current", 11000, { voltage = 230 })
send(message({ offered_a = 10.0 }))
assert(#published() == 2 and amps_sent() == 15, "the order again after 30 s")

-- After a stand-down the owner may change the charger: nothing is resent.
boot()
at(1000)
send(message({ offered_a = 15.0 }))
driver_command("ev_set_current", 11000, { voltage = 230 })
send(message({ offered_a = 15.0 }))
driver_default_mode()
send(message({ offered_a = 0.0 }))
assert(driver_default_mode() == true, "stood down")
count = #published()
for t = 5000, 300000, 5000 do
  at(t)
  send(message({ offered_a = 16.0 }))
end
assert(#published() == count and last().command_stalled == false, "the owner's setting stays")

-- The command message carries the phases of Core's order, resends too.
boot({ state_topic = STATE, command_topic = COMMAND, max_a = 32 })
at(1000)
send(message({ l1_a = 10.0, l2_a = 0.0, l3_a = 0.0 }))
driver_command("ev_set_current", 2300, { voltage = 230, phase_mode = "1p" })
d = last_order()
assert(d.amps == 10 and d.phases == 1, "1p order on one loaded phase")
at(32000)
driver_command("ev_set_current", 2300, { voltage = 230, phase_mode = "1p" })
send(message({ l1_a = 0.0, l2_a = 0.0, l3_a = 0.0 }))
d = last_order()
assert(#published() == 2 and d.phases == 1, "the resend keeps the order's phases")

-- Without a resend, no stall before the window, nor when the reading is gone.
boot()
at(1000)
send(message())
driver_command("ev_set_current", 11000, { voltage = 230 })
at(60000) send(message())
assert(last().command_stalled == false, "60 s is inside the window")

-- A car leaves while FTW's order has the charger on: stop it.
boot()
at(1000)
send(message({ offered_a = 15.0 }))
driver_command("ev_set_current", 11000, { voltage = 230 })
at(5000) send(message({ offered_a = 15.0, connected = false }))
assert(amps_sent() == 0, "unplugged: stopped")
count = #published()
at(10000) send(message({ offered_a = 0.0, connected = false }))
assert(#published() == count, "stopped once")

-- A charger FTW never ordered is left alone at stand-down.
boot()
at(1000)
send(message({ offered_a = 16.0 }))
assert(driver_default_mode() == true and #published() == 0, "never ordered: nothing published")

-- Stand-down after an order: stop, false until the charger reads back 0 A,
-- published again at most once a minute.
boot()
at(1000)
send(message({ offered_a = 15.0 }))
driver_command("ev_set_current", 11000, { voltage = 230 })
at(5000)
assert(driver_default_mode() == false, "the stop is not taken yet")
assert(amps_sent() == 0, "stand-down publishes a stop")
count = #published()
at(30000)
assert(driver_default_mode() == false and #published() == count, "not again within a minute")
at(66000)
assert(driver_default_mode() == false and #published() == count + 1, "again after a minute")
at(70000) send(message({ offered_a = 0.0 }))
assert(driver_default_mode() == true, "true once the charger reads back 0 A")
assert(driver_default_mode() == true and #published() == count + 1, "stood down: quiet")
driver_command("ev_set_current", 11000, { voltage = 230 })
assert(amps_sent() == 15, "a new order lifts the stand-down")

-- Stand-down with Home Assistant gone: never true, bounded.
boot()
at(1000)
send(message({ offered_a = 15.0 }))
driver_command("ev_set_current", 11000, { voltage = 230 })
at(200000)
driver_poll()
local tries = 0
for t = 200000, 800000, 5000 do
  at(t)
  assert(driver_default_mode() == false, "no reading: not stood down")
end
for _, p in ipairs(published()) do
  if host.json_decode(p.payload).amps == 0 then tries = tries + 1 end
end
assert(tries <= 11, "at most one stop a minute, got " .. tries)

-- A state message without offered_a: FTW cannot confirm, so a published
-- stop counts, and nothing is resent or stalled.
boot()
at(1000)
send(message({ offered_a = "nil" }))
driver_command("ev_set_current", 11000, { voltage = 230 })
at(40000) send(message({ offered_a = "nil" }))
at(100000) send(message({ offered_a = "nil" }))
assert(#published() == 1 and last().command_stalled == false, "no read-back: no resend, no stall")
assert(driver_default_mode() == true and amps_sent() == 0, "stop published, stood down")

-- Resume: the last order while fresh, else min_a, never over the last cap.
boot()
at(1000)
send(message())
assert(driver_command("ev_resume", 0, {}) == true and #published() == 0, "no order, no cap: nothing published")
assert(logged("waits for Core's next order"), "says so")
driver_command("ev_set_current", 11000, { voltage = 230, max_amps_per_phase = 16 })
driver_command("ev_pause", 0, {})
at(20000)
assert(driver_command("ev_resume", 0, {}) and amps_sent() == 15, "a fresh order resumes")
driver_command("ev_pause", 0, {})
at(60000)
assert(driver_command("ev_start", 0, {}) and amps_sent() == 6, "an old order resumes at min_a")
driver_command("ev_set_current", 0, { max_amps_per_phase = 5 })
at(100000)
assert(driver_command("ev_resume", 0, {}) == false, "a 5 A cap leaves no room to start")
boot()
at(1000)
send(message())
driver_command("ev_set_current", 11000, { voltage = 230, max_amps_per_phase = 16 })
at(10000)
assert(driver_command("ev_resume", 0, { max_amps_per_phase = 10 }) and amps_sent() == 10, "a cap in the command counts")
at(20000)
assert(driver_command("ev_resume", 0, { max_amps_per_phase = 4 }) == false and amps_sent() == 0,
  "no room under a 4 A cap: false, and the charger FTW left on stops")

-- Release hands the charger back, but only one FTW ordered in this run.
boot()
at(1000)
assert(driver_release() == true and #published() == 0, "never ordered: left alone")
driver_command("ev_set_current", 11000, { voltage = 230 })
assert(driver_release() == true, "release published")
d = last_order()
assert(d.command == "release", "release command")

-- Without a command topic nothing is published.
boot({ state_topic = STATE, max_a = 16 })
at(1000)
send(message())
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == false, "no command topic: refused")
assert(#published() == 0, "nothing published")

-- Without max_a FTW never starts the charger.
boot({ state_topic = STATE, command_topic = COMMAND })
at(1000)
send(message())
driver_command("ev_set_current", 11000, { voltage = 230 })
assert(amps_sent() == 0, "no max_a: stop")
assert(driver_command("ev_resume", 0, {}) == false, "no max_a: no resume")

-- A publish the host refuses is reported.
boot()
at(1000)
send(message())
local attempts = 0
host.mqtt_publish = function() attempts = attempts + 1; return "mqtt.publish: permission not granted" end
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == false, "refused publish is false")
at(6000)
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == false and attempts == 1, "not again within a minute")
at(62000)
assert(driver_command("ev_set_current", 11000, { voltage = 230 }) == false and attempts == 2, "again after a minute")
assert(driver_command("ev_pause", 0, {}) == false and attempts == 3, "another order is not held back")

print("home_assistant_charger: ok")
