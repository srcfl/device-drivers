dofile("drivers/tests/lua_harness/host_mock.lua")
local VIN = "5YJ3E1EA1KF000000"
local now, epoch = 1000, 1760000000000
local body, request_err, wake_err
local gets, posts, saved = {}, {}, {}
local mock_log = host.log
function host.log(level, message)
  assert(not tostring(message):find(VIN, 1, true), "full VIN in log")
  return mock_log(level, message)
end
function host.set_poll_interval(ms) host._poll_interval_ms = ms end
function host.millis() return now end
function host.unix_ms() return epoch + now end
function host.http_get(url)
  assert(not url:find("wakeup=true", 1, true), "wake must bypass the data cache")
  gets[#gets+1] = url
  return body, request_err
end
function host.http_post(url)
  posts[#posts+1] = url
  assert(not url:find("charge_start", 1, true), "telemetry recovery started charging")
  return host.json_encode({response = {result = true}}), wake_err
end
function host.reserve_vehicle_wake()
  local key = host._sn
  local c = saved[key]
  if not c or now - c.start >= 1800000 then c = { start = now, last = 0, count = 0 }; saved[key] = c end
  if c.count >= 3 then return false, 1800000 - (now - c.start) end
  if c.count > 0 and now - c.last < 90000 then return false, 90000 - (now - c.last) end
  c.count, c.last = c.count + 1, now
  return true, 90000
end
local function load(reset_budget)
  if reset_budget then saved = {}; now = 1000 end
  dofile("drivers/lua/tesla_vehicle.lua")
  driver_init({ip="192.0.2.1", vin=VIN})
  gets, posts = {}, {}
  body, request_err, wake_err = nil, nil, nil
  host._emitted = {}
end
local function data(soc, timestamp)
  return host.json_encode({response={charge_state={battery_level=soc, timestamp=timestamp,
    charge_limit_soc=80, charging_state="Complete"}}})
end
local function latest()
  local readings = host._emitted.vehicle
  return readings and readings[#readings]
end

-- Cold boot, HTTP 200 without battery_level: immediate bounded wake, then read.
load(true)
body = data(nil, math.floor(host.unix_ms()/1000))
assert(driver_poll() == 5000)
assert(#posts == 1 and posts[1]:find("/command/wake_up", 1, true))
assert(not latest())
now = now + 5000
body = data(100, math.floor(host.unix_ms()/1000))
assert(driver_poll() == 60000)
assert(latest().soc == 100 and latest().soc_fresh == true and latest().stale == false)
assert(#posts == 1, "read-after-wake issued a second wake")

-- A successful repeated cached payload keeps its BMS timestamp and becomes stale.
local observed = latest().soc_observed_at_ms
now = now + 60000
driver_poll()
assert(latest().soc_fresh == false and latest().soc_observed_at_ms == observed)
now = now + 600000
driver_poll()
assert(latest().soc_fresh == false and latest().stale == true)
assert(latest().soc_observed_at_ms == observed)
assert(#posts == 2)

-- Restart and rename cannot replenish the VIN-keyed wake budget.
load(true)
body = ""
driver_poll()
assert(#posts == 1)
now = now + 1000
load(false)
body = ""
driver_poll()
assert(#posts == 0, "restart renewed wake budget")
for i=1,2 do
  now = now + 90000
  driver_poll()
end
assert(#posts == 2)
now = now + 90000
driver_poll()
assert(#posts == 2, "more than three wakes in a 30-minute window")

-- Ordinary errors recover; proxy busy responses retain the three-minute backoff.
load(true)
request_err = "HTTP 500 failure"
driver_poll()
assert(#posts == 1)
for _, err in ipairs({"HTTP 408 unavailable", "HTTP 503 busy"}) do
  load(true)
  request_err = err
  assert(driver_poll() == 180000 and #posts == 0)
  now = now + 180000
  request_err, body = nil, ""
  assert(driver_poll() == 5000 and #posts == 1)
end

-- Invalid timestamps and malformed successful responses never become fresh SoC.
for _, value in ipairs({0, -1, math.floor((epoch+3600000)/1000)}) do
  load(true)
  body = data(80, value)
  driver_poll()
  assert(not latest() and #posts == 1)
end
load(true)
body = "invalid JSON"
driver_poll()
assert(#posts == 1 and not latest())

-- An old first observation is retained with its actual age, not receipt time.
load(true)
local old_seconds = math.floor((host.unix_ms()-600000)/1000)
body = data(90, old_seconds)
driver_poll()
assert(latest().stale == true)
assert(latest().soc_observed_at_ms == old_seconds*1000.0)

-- A goal refresh is wake-only and schedules an early read even during cooldown.
load(true)
assert(driver_command("wake_up") == true)
local count = #posts
driver_command("wake_up")
assert(#posts == count and host._poll_interval_ms == 5000)

-- HTTP 200 and an outer success must not hide an inner rejection.
local good_post = host.http_post
for _, reply in ipairs({{}, {response={result=false}},
  {result=true,response={result=false}}, {result=false,response={result=true}},
  {response={result=true,response={result=false}}}}) do
  load(true)
  function host.http_post(url)
    posts[#posts+1] = url
    return host.json_encode(reply)
  end
  assert(driver_command("wake_up") == false)
end
host.http_post = good_post

-- A host without durable reservations fails closed; reads continue.
load(true)
local reserve = host.reserve_vehicle_wake
host.reserve_vehicle_wake = nil
body = ""
driver_poll()
assert(#posts == 0)
host.reserve_vehicle_wake = reserve
-- A level of 1 % goes as 0.01: FTW reads a plain 1 as 100 %.
load(true)
body = data(1, math.floor(host.unix_ms()/1000))
driver_poll()
assert(latest() and latest().soc == 0.01, "1 % as 0.01, got " .. tostring(latest() and latest().soc))
-- Which car is plugged in: the cable from charge_state, as tesla_cloud reads
-- it. Values as Elly, a Model Y on an IEC cable, reported them through the
-- proxy on 12 December 2026, and Tesla's documented values with no cable.
local function cable(fields)
  -- Minutes apart: the mock's JSON keeps a Unix-seconds timestamp to 128 s.
  now = now + 300000
  local cs = {battery_level=17, charge_limit_soc=50, timestamp=math.floor(host.unix_ms()/1000)}
  for k, v in pairs(fields) do cs[k] = v end
  body = host.json_encode({response={response={charge_state=cs}}})
  driver_poll()
  return latest()
end
load(true)
assert(cable({conn_charge_cable="IEC", charge_port_latch="Engaged", charging_state="Stopped"}).plugged == true)
assert(cable({conn_charge_cable="<invalid>", charge_port_latch="Disengaged", charging_state="Disconnected"}).plugged == false)
-- Without the cable field the charging state says it.
assert(cable({charging_state="Charging"}).plugged == true)
assert(cable({charging_state="Disconnected"}).plugged == false)
-- "<nil>" is the proxy's word for a field the car did not send, not a cable:
-- Nelly, a Model Y with no cable in, 25 December 2026.
assert(cable({conn_charge_cable="<nil>", charge_port_latch="Engaged", charging_state="Disconnected"}).plugged == false,
  "a car with no cable said it was plugged in")
assert(cable({conn_charge_cable="<nil>", charging_state="Stopped"}).plugged == true)
assert(cable({conn_charge_cable="<nil>"}).plugged == nil)
-- Neither: unknown, so Core hears nothing about the cable.
assert(cable({}).plugged == nil)
-- A busy proxy replays the last read's cable with its own old timestamp.
local plugged_at = cable({conn_charge_cable="IEC", charging_state="Stopped"}).soc_observed_at_ms
now = now + 60000
body, request_err = nil, "HTTP 503"
driver_poll()
assert(latest().plugged == true and latest().soc_fresh == false and latest().soc_observed_at_ms == plugged_at)
-- A reading over Bluetooth was made at the site. A replay says so of its own
-- old time, and never says the car is away.
assert(latest().at_site == true)

-- Plug-in read. Core sends plug_in at a plug-in it cannot name. The proxy
-- still serves the read from before the plug-in: read again every 10 s until
-- one is newer than the command, then go back to the minute. No wake.
-- The harness keeps time to 131.072 s, so the cached read is two such steps
-- old: older than the command, and still within the five minutes.
local function reading()
  body = host.json_encode({response={response={charge_state={battery_level=15, charge_limit_soc=80,
    timestamp=math.floor(host.unix_ms()/1000), conn_charge_cable="IEC", charging_state="Stopped"}}}})
end
load(true)
reading()
assert(driver_poll() == 60000)
now = now + 262144
assert(driver_command("plug_in") == true and host._poll_interval_ms == 1000)
local plug_in_at = host.unix_ms()
assert(driver_poll() == 10000, "a cached read from before the plug-in was taken as the answer")
assert(latest().soc_observed_at_ms < plug_in_at)
reading()
assert(driver_poll() == 60000)
assert(latest().soc_observed_at_ms >= plug_in_at and latest().plugged == true and latest().at_site == true)
assert(#posts == 0, "a plug-in read woke the car")
-- The proxy's cache outlives the reads: four in all, then the minute again.
load(true)
reading()
driver_poll()
now = now + 262144
assert(driver_command("plug_in") == true)
gets = {}
for i = 1, 4 do
  assert(driver_poll() == (i < 4 and 10000 or 60000), "read " .. i)
end
assert(driver_poll() == 60000 and #gets == 5 and #posts == 0)
-- A car asleep or out of reach is not the car a cable went into: one
-- attempt, the usual three-minute backoff, no wake, and no more reads at
-- 10 s when the proxy answers again from its cache.
load(true)
reading()
driver_poll()
now = now + 262144
assert(driver_command("plug_in") == true)
gets, request_err = {}, "HTTP 503 busy"
assert(driver_poll() == 180000 and #gets == 1 and #posts == 0)
request_err = nil
assert(driver_poll() == 60000, "a busy answer did not end the plug-in reads")
-- Before init the command is refused.
driver_cleanup()
assert(driver_command("plug_in") == false)
-- charge_start: an HTTP 200 whose body says the car refused is a refusal.
-- A car that already charges is where the command would put it.
for _, case in ipairs({
  {{response={result=true}}, true},
  {{response={result=false, reason="disconnected"}}, false},
  {{result=true, response={result=false}}, false},
  {{response={result=false, reason="is_charging"}}, true},
}) do
  load(true)
  function host.http_post(url)
    posts[#posts+1] = url
    return host.json_encode(case[1])
  end
  assert(driver_command("charge_start") == case[2],
    "charge_start with " .. host.json_encode(case[1]))
end
host.http_post = good_post
print("Tesla BLE recovery: cold boot, source age, errors, restart budget, wake-only refresh, cable, place, plug-in read and charge_start result pass")
