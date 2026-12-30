dofile("drivers/tests/lua_harness/host_mock.lua")

-- The message a site's automation publishes (docs/home-assistant-pv.md).
-- The harness runs 32-bit Lua, where an epoch in seconds is exact only to
-- 128 s, so times step by 128 s.
local READ_AT = 1763805952
local STEP = 128
local TOPIC = "ftw/pv/state"
-- The box's clock, 20 s after the reading.
local box_ms = (READ_AT + 20) * 1000

local function advance(ms)
  host._millis_counter = host._millis_counter + ms
  box_ms = box_ms + ms
end

local function boot(cfg)
  host.reset()
  box_ms = (READ_AT + 20) * 1000
  host.unix_ms = function() return box_ms end
  dofile("drivers/lua/home_assistant_pv.lua")
  driver_init(cfg or {})
end

local function send(payload, topic)
  host._mqtt_buffer = { { topic = topic or TOPIC, payload = payload } }
  driver_poll()
end

local function day(pv, read_at, total)
  return string.format('{"pv_w": %s, "read_at": %s, "total_kwh": %s}',
    pv, read_at, total)
end

local function last()
  local rows = host._emitted.pv
  if not rows or #rows == 0 then return nil end
  return rows[#rows]
end

local function count()
  return host._emitted.pv and #host._emitted.pv or 0
end

local function subscribed()
  for i = 1, #host._calls do
    if host._calls[i].func == "mqtt_subscribe" then return host._calls[i].args[1] end
  end
end

-- Default topic, and an override.
boot()
assert(subscribed() == "ftw/pv/state", "default topic ftw/pv/state")
boot({ topic = "site/sofar", make = "SOFAR", model = "11KTL-X", serial = "SN1" })
assert(subscribed() == "site/sofar", "topic override")
assert(host._make == "SOFAR" and host._model == "11KTL-X" and host._sn == "SN1", "identity from config")

-- Daylight: generation is negative, the lifetime total is in Wh.
boot()
send(day("110.0", READ_AT .. ".0", "64303.0"))
local r = last()
assert(r, "a fresh daylight message emits")
assert(r.w == -110, "110 W goes as -110, got " .. tostring(r.w))
assert(r.lifetime_wh == 64303000, "kWh to Wh, got " .. tostring(r.lifetime_wh))

-- No lifetime total: the field is left out.
boot()
send(day("110.0", READ_AT, "null"))
assert(last().w == -110 and last().lifetime_wh == nil, "null total_kwh: no lifetime_wh")

-- Night: a real zero, positive zero, no lifetime total.
boot()
send('{"pv_w": 0, "read_at": null, "total_kwh": null}')
r = last()
assert(r and r.w == 0 and 1 / r.w > 0, "night 0 W is +0")
assert(r.lifetime_wh == nil, "night: no lifetime_wh")
local n = count()
advance(170000)
driver_poll()
assert(count() == n + 1, "night zero lives 3 minutes")
advance(20000)
driver_poll()
assert(count() == n + 1, "night zero stops 181 s after the last message")
send('{"pv_w": 0, "read_at": null, "total_kwh": null}')
assert(count() == n + 2, "a new night message revives it")

-- No value, not zero.
boot()
send(day("110.0", READ_AT, "1.0"))
n = count()
send(day("null", "null", "null"))
assert(count() == n, "null pv_w emits nothing")
send(day("110.0", READ_AT + STEP, "1.0"))
n = count()
send(day('"unavailable"', READ_AT + 2 * STEP, "1.0"))
assert(count() == n, "string pv_w emits nothing")
send(day("110.0", READ_AT + 3 * STEP, "1.0"))
n = count()
send(day("-5.0", READ_AT + 4 * STEP, "1.0"))
assert(count() == n, "negative pv_w emits nothing")
send('{"read_at": 1}')
assert(count() == n, "missing pv_w emits nothing")
send("not json")
assert(count() == n, "invalid JSON emits nothing")
send(day("110.0", READ_AT + 3 * STEP, "1.0"), "other/topic")
assert(count() == n, "another topic is ignored")

-- Production with no read time has no age.
boot()
send(day("500.0", "null", "1.0"))
assert(count() == 0, "pv_w above 0 with null read_at is not emitted")

-- A reading older than 3 minutes on the box clock is not emitted.
boot()
box_ms = (READ_AT + 256) * 1000
send(day("110.0", READ_AT, "1.0"))
assert(count() == 0, "a 256 s old reading is stale")
boot()
box_ms = (READ_AT + 128) * 1000
send(day("110.0", READ_AT, "1.0"))
assert(count() == 1, "a 128 s old reading is fresh")

-- Expiry without a new message: 52 s left on a 128 s old reading.
boot()
box_ms = (READ_AT + 128) * 1000
send(day("110.0", READ_AT, "1.0"))
n = count()
advance(40000)
driver_poll()
assert(count() == n + 1, "still fresh inside the deadline")
advance(20000)
driver_poll()
assert(count() == n + 1, "expired once the reading passes 3 minutes")

-- A repeat of the same read_at never makes it younger.
boot()
send(day("110.0", READ_AT, "1.0"))
n = count()
advance(100000)
send(day("110.0", READ_AT, "1.0"))
assert(count() == n + 1, "repeat inside the limit still emits")
advance(70000)
send(day("110.0", READ_AT, "1.0"))
assert(count() == n + 1, "repeat past 3 minutes does not revive it")

-- An older read_at than the last one is ignored.
boot()
send(day("1000.0", READ_AT + STEP, "1.0"))
send(day("9000.0", READ_AT, "1.0"))
assert(last().w == -1000, "out-of-order message ignored")

-- A read_at ahead of the box clock counts as just read.
boot()
send(day("300.0", READ_AT + 10 * STEP, "1.0"))
assert(last() and last().w == -300, "future read_at is fresh")

-- Read-only: no publish, no command.
for i = 1, #host._calls do
  assert(host._calls[i].func ~= "mqtt_publish", "the driver never publishes")
end
assert(driver_command() == false and driver_default_mode() == true, "read-only hooks")

print("PASS home_assistant_pv")
