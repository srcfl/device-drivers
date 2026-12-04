-- A Sungrow inverter that does not give its serial number at first must still
-- be named once it does, in the same process. FTW Core keys the device on the
-- serial; without it the device stays known only by its address, and Core's
-- forecast identity check stays pending.
--
-- Before 1.7.2 the serial was read first in a poll, with its own count of
-- three tries. An inverter asleep or held by another Modbus client at
-- start-up used up those tries while answering nothing, and the serial was
-- never asked again until restart. Device-type detection gave up the same way
-- and stayed on "unknown" after the inverter woke.
--
-- Usage: lua55 test_sungrow_serial_retry.lua <driver-path>
local driver_path = arg[1]
assert(driver_path, "usage: test_sungrow_serial_retry.lua <driver-path>")

dofile("drivers/tests/lua_harness/host_mock.lua")

local SERIAL = "A2312345678"
local REG_SN = 4990
local POLL_MS = 1000
local RETRY_MS = 5 * 60 * 1000

local function put_ascii(regs, addr, s, count)
    for i = 0, count - 1 do
        local hi = s:byte(2 * i + 1) or 0
        local lo = s:byte(2 * i + 2) or 0
        regs[addr + i] = { hi * 256 + lo }
    end
end

local function fresh(asleep)
    host.reset()
    -- Asleep: every read and write fails, from driver_init on.
    host._modbus_read_error = asleep
    host._modbus_write_error = asleep
    host._millis_step = 0          -- the test moves the clock, one poll at a time
    host._millis_counter = 1000000
    local r = host._modbus_registers.input
    r[4999]  = { 0x0E0E }          -- SH10RT: a hybrid
    r[5000]  = { 100 }
    r[5016]  = { 4000, 0 }
    r[12999] = { 0x0000 }
    r[13000] = { 0x0004 }          -- discharging
    r[13002] = { 5000, 0 }
    r[13019] = { 4800, 120, 900, 550 }
    r[13026] = { 1000, 0 }
    r[13036] = { 2000, 0 }
    r[13040] = { 3000, 0 }
    r[13045] = { 4000, 0 }
    r[5600]  = { 1500, 0 }         -- external meter: 1500 W import
    -- The driver reads ten registers from 4990; the tenth is 4999, the device
    -- type, whose bytes it drops as non-printing. Keep the serial off it.
    put_ascii(r, REG_SN, SERIAL, 9)
    driver_init, driver_poll, driver_command = nil, nil, nil
    driver_default_mode, driver_cleanup = nil, nil
    dofile(driver_path)
    driver_init({})
end

local function failing(addr)
    return host._modbus_read_error ~= nil
        or host._modbus_read_fail_addresses[addr] ~= nil
end

-- One poll, one second after the last. Returns what it did.
local function poll(label)
    host._millis_counter = host._millis_counter + POLL_MS
    local before = #host._calls
    local battery_before = #(host._emitted.battery or {})
    local meter_before = #(host._emitted.meter or {})
    local ok, ret = pcall(driver_poll)
    assert(ok, label .. ": driver_poll raised: " .. tostring(ret))
    local r = { ret = ret, ok_reads = 0, sn_reads = 0, failed_other = 0,
                failed_reads = 0, sn = nil, battery = nil, meter = nil }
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
    local battery = host._emitted.battery or {}
    if #battery > battery_before then r.battery = battery[#battery] end
    local meter = host._emitted.meter or {}
    if #meter > meter_before then r.meter = meter[#meter] end
    return r
end

-- A healthy poll: it read the inverter, reported the battery, and no read but
-- the serial failed.
local function assert_healthy(r, label)
    assert(r.battery ~= nil, label .. ": no battery emitted")
    assert(r.battery.w == -900, label .. ": battery w " .. tostring(r.battery.w))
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

local function logged(text)
    for _, line in ipairs(host._logs) do
        if line:find(text, 1, true) then return true end
    end
    return false
end

----------------------------------------------------------------------------
-- 1. The inverter answers nothing at start-up, then wakes.
----------------------------------------------------------------------------
fresh("modbus transport failure: i/o timeout")
for i = 1, 6 do
    local r = poll("asleep " .. i)
    assert(r.sn == nil, "asleep " .. i .. ": serial reported with nothing read")
end
host._modbus_read_error = nil
host._modbus_write_error = nil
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

-- Detection asked a sleeping inverter and gave up. Once it answers, the
-- device type is asked again and the hybrid's meter is named as such.
local after = poll("detected")
assert(after.meter ~= nil, "no meter emitted")
assert(after.meter.power_origin == "external_meter",
    "the hybrid was not detected after it woke: meter power_origin "
    .. tostring(after.meter.power_origin))

----------------------------------------------------------------------------
-- 2. The serial fails three times while the inverter answers, keeps failing
--    at the first retry, and answers at the second.
----------------------------------------------------------------------------
fresh()
host._modbus_read_fail_addresses[REG_SN] = "modbus exception function=0x04 code=0x02"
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

host._modbus_read_fail_addresses[REG_SN] = nil
local named = next_poll()
assert_healthy(named, "poll " .. n .. " (retry answers)")
assert(named.sn == SERIAL, "serial not reported at the second retry: "
    .. tostring(named.sn))
assert(logged("serial number answers again"),
    "no log line saying the serial answers again")

for _ = 1, 3 do
    local r = next_poll()
    assert_healthy(r, "poll " .. n)
    assert(r.sn_reads == 0, "poll " .. n .. ": serial read after it was reported")
end
assert(count_set_sn() == 1, "set_sn called " .. count_set_sn() .. " times")

print("ok " .. driver_path)
