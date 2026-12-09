-- A Modbus read that fails returns (nil, err) without raising, so pcall
-- reports success with a nil table. deye-svk indexed that table in
-- detect_hv and read_rated_w. read_rated_w runs from driver_poll while
-- the rated power is unknown, so one unanswered register (20-21) raised
-- in every poll and the battery telemetry never arrived. It is now asked
-- for again with a growing gap instead of on every poll.
--
-- Usage: lua55 test_deye_svk_failed_read.lua drivers/lua/deye-svk.lua
local driver_path = arg[1]
assert(driver_path, "usage: test_deye_svk_failed_read.lua <driver-path>")

dofile("drivers/tests/lua_harness/host_mock.lua")

local function fresh()
    host.reset()
    local reg = host._modbus_registers.holding
    for i = 0, 7 do reg[3 + i] = 0x4142 end   -- serial number
    reg[588] = 55                             -- SoC 55 %
    reg[590] = 0                              -- battery power
    driver_init, driver_poll, driver_command = nil, nil, nil
    dofile(driver_path)
end

local function poll(label)
    local ok, err = pcall(driver_poll)
    assert(ok, label .. ": driver_poll raised: " .. tostring(err))
end

-- 1. Model (0) and rated power (20-21) do not answer: init still succeeds
--    and every poll still reports the battery.
fresh()
host._modbus_read_fail_addresses[0] = "Illegal Data Address"
host._modbus_read_fail_addresses[20] = "Illegal Data Address"
local ok, res = pcall(driver_init, {})
assert(ok, "driver_init raised: " .. tostring(res))
assert(res ~= false, "driver_init failed")
local function failed_reads_of(addr)
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func == "modbus_read" and c.args[1] == addr then n = n + 1 end
    end
    return n
end
for i = 1, 10 do poll("rated power unanswered, poll " .. i) end
-- Asked again with a growing gap (init, polls 1, 3, 7), not every poll.
assert(failed_reads_of(20) <= 4,
    "rated power asked for on every poll: " .. failed_reads_of(20) .. " reads")
local bat = host._emitted.battery and host._emitted.battery[#host._emitted.battery]
assert(bat, "no battery reading while the rated power is unknown")

-- 2. Rated power answers later: a later poll picks it up and stops asking.
host._modbus_read_fail_addresses[20] = nil
host._modbus_registers.holding[20] = 50000   -- 5000.0 W, U32 LE low word
host._modbus_registers.holding[21] = 0
for i = 1, 20 do poll("rated power answers, poll " .. i) end
local reads = failed_reads_of(20)
for i = 1, 5 do poll("rated power known, poll " .. i) end
assert(failed_reads_of(20) == reads, "rated power read again after it answered")

-- 3. Serial number does not answer: init returns false instead of raising.
fresh()
host._modbus_read_fail_addresses[3] = "Illegal Data Address"
host.sleep = function() end
ok, res = pcall(driver_init, {})
assert(ok, "driver_init raised on a failed serial read: " .. tostring(res))
assert(res == false, "driver_init accepted a missing serial number")

print("ok")
