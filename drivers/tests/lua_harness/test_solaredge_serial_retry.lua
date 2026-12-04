-- A SolarEdge inverter that does not give its serial number at first must
-- still be named once it does, in the same process. Core keys the device on
-- the serial; without it the device stays known only by its address.
--
-- Two ways it went wrong before: the serial was read before the Model 103
-- block, so an inverter asleep or held by another Modbus client at start-up
-- used up the serial's three chances while answering nothing; and after three
-- misses the serial was never asked again until restart.
--
-- Usage: lua55 test_solaredge_serial_retry.lua <driver-path>
local driver_path = arg[1]
assert(driver_path, "usage: test_solaredge_serial_retry.lua <driver-path>")

dofile("drivers/tests/lua_harness/host_mock.lua")

local SERIAL = "TESTSERIAL0001"
local REG_SN = 40052
local POLL_MS = 5000
local RETRY_MS = 5 * 60 * 1000
local AC_W = 1500

local function put_ascii(regs, addr, s, count)
    for i = 0, count - 1 do
        local hi = s:byte(2 * i + 1) or 0
        local lo = s:byte(2 * i + 2) or 0
        regs[addr + i] = hi * 256 + lo
    end
end

local function fresh()
    host.reset()
    host._millis_step = 0          -- the test moves the clock, one poll at a time
    host._millis_counter = 1000000
    local h = host._modbus_registers.holding
    h[40000], h[40001] = 0x5375, 0x6e53   -- SunSpec ID
    put_ascii(h, REG_SN, SERIAL, 16)
    h[40069], h[40070] = 103, 50          -- Model 103 header
    h[40083], h[40084] = AC_W, 0          -- AC power, SF 0
    h[40085], h[40086] = 5000, 0xFFFE     -- 50.00 Hz, SF -2
    driver_init, driver_poll, driver_command = nil, nil, nil
    driver_default_mode, driver_cleanup = nil, nil
    dofile(driver_path)
    driver_init({ host = "127.0.0.1", port = 502, unit_id = 1 })
end

local function failing(addr)
    return host._modbus_read_error ~= nil
        or host._modbus_read_fail_addresses[addr] ~= nil
end

-- One poll, five seconds after the last. Returns what it did.
local function poll(label)
    host._millis_counter = host._millis_counter + POLL_MS
    local before = #host._calls
    local pv_before = #(host._emitted.pv or {})
    local ok, ret = pcall(driver_poll)
    assert(ok, label .. ": driver_poll raised: " .. tostring(ret))
    local r = { ret = ret, ok_reads = 0, failed_reads = 0, sn_reads = 0,
                failed_other = 0, sn = nil, pv = nil }
    for i = before + 1, #host._calls do
        local c = host._calls[i]
        if c.func == "modbus_read" then
            local addr = c.args[1]
            if addr == REG_SN then r.sn_reads = r.sn_reads + 1 end
            if failing(addr) then
                r.failed_reads = r.failed_reads + 1
                if addr ~= REG_SN then r.failed_other = r.failed_other + 1 end
            else
                r.ok_reads = r.ok_reads + 1
            end
        elseif c.func == "set_sn" then
            r.sn = c.args[1]
        end
    end
    local pv = host._emitted.pv or {}
    if #pv > pv_before then r.pv = pv[#pv] end
    return r
end

-- A healthy poll: it read the inverter, emitted PV from that read, and no read
-- but the serial failed. Core keeps such a poll when the device refused the
-- one read it missed.
local function assert_healthy(r, label)
    assert(r.ret == 5000, label .. ": poll returned " .. tostring(r.ret))
    assert(r.pv ~= nil, label .. ": no PV emitted")
    assert(r.pv.w == -AC_W, label .. ": PV w " .. tostring(r.pv.w))
    assert(r.ok_reads > 0, label .. ": no read answered")
    assert(r.failed_other == 0, label .. ": a read other than the serial failed")
end

local function count_set_sn()
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func == "set_sn" then n = n + 1 end
    end
    return n
end

----------------------------------------------------------------------------
-- 1. The inverter answers nothing at start-up, then wakes.
----------------------------------------------------------------------------
fresh()
host._modbus_read_error = "i/o timeout"
for i = 1, 6 do
    local r = poll("asleep " .. i)
    assert(r.pv == nil, "asleep " .. i .. ": PV emitted with nothing read")
    assert(r.sn == nil, "asleep " .. i .. ": serial reported with nothing read")
end
host._modbus_read_error = nil
local woke = poll("woke")
assert_healthy(woke, "woke")
assert(woke.sn == SERIAL, "serial not reported on the first poll after waking: "
    .. tostring(woke.sn))
for i = 1, 3 do
    local r = poll("after waking " .. i)
    assert_healthy(r, "after waking " .. i)
    assert(r.sn_reads == 0, "serial read again after it was reported")
end
assert(count_set_sn() == 1, "set_sn called " .. count_set_sn() .. " times")

----------------------------------------------------------------------------
-- 2. The serial fails three times while the inverter answers, keeps failing
--    at the first retry, and answers at the second.
----------------------------------------------------------------------------
fresh()
host._modbus_read_fail_addresses[REG_SN] = "Slave Device Busy"
local n = 0
local function next_poll()
    n = n + 1
    return poll("poll " .. n)
end

for _ = 1, 3 do
    local r = next_poll()
    assert_healthy(r, "poll " .. n)
    assert(r.sn_reads == 1, "poll " .. n .. ": expected one serial read, got "
        .. r.sn_reads)
end

-- Given up: no serial read until five minutes after the last one.
local quiet = RETRY_MS / POLL_MS - 1
for _ = 1, quiet do
    local r = next_poll()
    assert_healthy(r, "poll " .. n)
    assert(r.sn_reads == 0, "poll " .. n .. ": serial read before the retry was due")
end

-- First retry fails. That poll must still be a good one.
local retry = next_poll()
assert(retry.sn_reads == 1, "poll " .. n .. ": serial not retried after five minutes")
assert(retry.failed_reads == 1, "poll " .. n .. ": failing retry cost "
    .. retry.failed_reads .. " failed reads")
assert_healthy(retry, "poll " .. n .. " (failing retry)")
assert(retry.sn == nil, "serial reported from a failed read")

for _ = 1, quiet do
    local r = next_poll()
    assert_healthy(r, "poll " .. n)
    assert(r.sn_reads == 0, "poll " .. n .. ": serial read again too soon")
end

-- The inverter now answers the serial. The next retry names the device.
host._modbus_read_fail_addresses[REG_SN] = nil
local named = next_poll()
assert_healthy(named, "poll " .. n .. " (retry answers)")
assert(named.sn == SERIAL, "serial not reported at the second retry: "
    .. tostring(named.sn))

local answered_again = false
for _, line in ipairs(host._logs) do
    if line:find("register " .. REG_SN .. " answers again", 1, true) then
        answered_again = true
    end
end
assert(answered_again, "no log line saying the serial answers again")

for _ = 1, 3 do
    local r = next_poll()
    assert_healthy(r, "poll " .. n)
    assert(r.sn_reads == 0, "poll " .. n .. ": serial read after it was reported")
end
assert(count_set_sn() == 1, "set_sn called " .. count_set_sn() .. " times")

print("ok " .. driver_path)
