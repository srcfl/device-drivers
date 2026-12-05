dofile("drivers/tests/lua_harness/host_mock.lua")
-- A charger with no car draws nothing. Easee records TotalPower only on
-- change, so after a start with no car the cloud may hold none for hours;
-- op_mode 1 from a vouched read is then the power reading: 0 W (#289).
local function start()
 host.reset()
 host._millis_step = 0
 host._http_responses["/accounts/login"] = '{"accessToken":"test","expiresIn":3600}'
 host._http_responses["/config"] = '{"maxChargerCurrent":16}'
 host._http_responses["/sessions/ongoing"] = '{}'
 dofile("drivers/lua/easee_cloud.lua")
 driver_init({email="test@example.invalid",password="test",serial="TEST123"})
end
local function poll(mode, mode_at, w, stamp)
 local list = {{id=109,value=mode,timestamp=mode_at},{id=121,value=12.5,timestamp=mode_at}}
 if w ~= nil then table.insert(list, {id=120,value=w,timestamp=stamp}) end
 host._http_responses["/observations?ids="] = host.json_encode(list)
 host._millis_counter = host._millis_counter + 5000
 driver_poll()
 local rows=host._emitted.ev or {}
 return #rows, rows[#rows]
end
local function idle(row, at, why)
 assert(row.w==0 and row.connected==false and row.is_online,why..": not an empty, online charger")
 assert(row.control_power_available and row.control_power_confirmed,why..": 0 W not known")
 assert(row.control_power_observed_at==at,why..": wrong source time "..tostring(row.control_power_observed_at))
 assert(row.power_observed_at==nil,why..": power_observed_at "..tostring(row.power_observed_at))
 assert(row.power_max_age_s==180,why..": power_max_age_s changed")
end

-- 1. A start with no car, and no TotalPower in the cloud.
start()
local count, row = poll(1,"2026-11-28T06:00:00Z")
assert(count==1,"a disconnected charger emitted nothing")
idle(row,"2026-11-28T06:00:00Z","start with no car")
count, row = poll(1,"2026-11-28T06:00:00Z")
assert(count==2,"a steady disconnected charger stopped emitting")
idle(row,"2026-11-28T06:00:00Z","unchanged disconnect")
-- An unreadable op_mode time leaves power unknown, as before.
count, row = poll(1,"invalid")
assert(count==3 and row.w==0,"no sample for a disconnected charger")
assert(not row.control_power_available and not row.control_power_confirmed,
 "power known without a source time")

-- 2. Charging, then disconnect. A stale TotalPower from the session the
-- cloud still holds does not leak through: no car, no power.
start()
count, row = poll(3,"2026-11-28T07:00:00Z",7.2,"2026-11-28T07:00:05Z")
assert(count==1 and row.w==7200 and row.control_power_confirmed,"charging power missing")
count, row = poll(1,"2026-11-28T08:00:00Z",7.2,"2026-11-28T07:00:05Z")
assert(count==2,"the disconnect emitted nothing")
idle(row,"2026-11-28T08:00:00Z","charging then disconnect")

-- 3. Reconnect and charge: TotalPower takes over again, with its own time,
-- and older power is still refused while the car is connected.
count, row = poll(3,"2026-11-28T09:00:00Z",6.9,"2026-11-28T09:00:10Z")
assert(count==3 and row.w==6900 and row.connected and row.charging,"reconnected power missing")
assert(row.control_power_observed_at=="2026-11-28T09:00:10Z" and row.control_power_confirmed,
 "reconnected power lost its source time")
assert(row.power_observed_at=="2026-11-28T09:00:10Z","a new value lost power_observed_at")
local n = poll(3,"2026-11-28T09:00:00Z",0,"2026-11-28T09:00:05Z")
assert(n==count,"older power replaced newer power after a reconnect")
n = poll(3,"2026-11-28T09:00:00Z",0,"2026-11-28T09:00:10Z")
assert(n==count,"conflicting power at one source time was accepted")
n, row = poll(3,"2026-11-28T09:00:00Z",6.9,"2026-11-28T09:00:10Z")
assert(n==count+1 and row.w==6900 and row.power_observed_at==nil and row.control_power_confirmed,
 "unchanged power was not confirmed")
count = n
n, row = poll(3,"2026-11-28T09:00:00Z",5.1,"2026-11-28T09:01:00Z")
assert(n==count+1 and row.w==5100,"newer power after a reconnect was refused")
print("Easee idle power: passed")
