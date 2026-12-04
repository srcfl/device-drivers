-- A Modbus driver must pick its device up again by itself once the device
-- answers, without a restart, and must keep asking a register it gave up on.
--
-- Several drivers wrapped every read in "give up after three misses until
-- restart". A device asleep at start-up (an inverter at night) or held by
-- another Modbus client answers nothing, so every register used up its three
-- tries on a dead link and the driver never asked again. It then sent nothing
-- until FTW restarted it, and the serial number Core keys the device on was
-- never read.
--
-- The script compares each case with a healthy run of the same driver:
--
--   1. asleep from driver_init for eight polls, then awake;
--   2. awake, then silent for eight polls, then awake again;
--   3. each register the healthy run reads is refused for six polls while the
--      rest answer, then answers: it must be asked again within five minutes.
--
-- After 1 and 2 the driver must emit what the healthy run emits, report the
-- same serial, and read every register the healthy run reads.
--
-- Usage: lua55 test_wakes_after_silence.lua <driver-path> [fixture.lua]
-- A fixture is a Lua file that fills host._modbus_registers for a driver that
-- needs particular values before it reports anything; without one, every
-- register reads 100 and 40000-40001 hold the SunSpec marker.
local driver_path = arg[1]
local fixture = arg[2]
assert(driver_path, "usage: test_wakes_after_silence.lua <driver-path> [fixture.lua]")

dofile("drivers/tests/lua_harness/host_mock.lua")

local CONFIG = {
    host = "127.0.0.1", port = 502, unit_id = 1, slave_id = 1,
    nominal_w = 10000, rated_w = 10000,
}
local TRANSPORT = "modbus transport failure: i/o timeout"
local REFUSAL = "modbus exception function=0x03 code=0x02"
local RETRY_MS = 5 * 60 * 1000
local KINDS = { "pv", "battery", "meter", "ev", "heatpump", "vehicle", "v2x_charger" }

local function fill_registers()
    if fixture then
        dofile(fixture)
        return
    end
    local regs = {}
    for addr = 0, 65535 do regs[addr] = 100 end
    regs[40000] = 0x5375
    regs[40001] = 0x6e53
    host._modbus_registers.holding = regs
    host._modbus_registers.input = regs
end

-- A fresh driver. `asleep` fails every read and write from driver_init on.
local function start(asleep)
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    fill_registers()
    host._modbus_read_error = asleep
    host._modbus_write_error = asleep
    driver_init, driver_poll, driver_command = nil, nil, nil
    driver_default_mode, driver_cleanup = nil, nil
    driver_command_v2, driver_default_mode_v2 = nil, nil
    DRIVER, PROTOCOL = nil, nil
    dofile(driver_path)
    if type(driver_init) == "function" then driver_init(CONFIG) end
end

local function wake()
    host._modbus_read_error = nil
    host._modbus_write_error = nil
end

local function silence()
    host._modbus_read_error = TRANSPORT
    host._modbus_write_error = TRANSPORT
end

-- One poll, after the interval the last one asked for. Returns which register
-- addresses it read (with whether each answered) and which kinds it emitted.
local next_gap = 5000
local function poll(label)
    host._millis_counter = host._millis_counter + next_gap
    local before = #host._calls
    local emitted_before = {}
    for _, kind in ipairs(KINDS) do
        emitted_before[kind] = #(host._emitted[kind] or {})
    end
    local ok, ret = pcall(driver_poll)
    assert(ok, label .. ": driver_poll raised: " .. tostring(ret))
    next_gap = tonumber(ret) or 5000
    if next_gap <= 0 then next_gap = 5000 end
    local r = { reads = {}, kinds = {} }
    for i = before + 1, #host._calls do
        local c = host._calls[i]
        if c.func == "modbus_read" then
            local addr = c.args[1]
            local failed = host._modbus_read_error ~= nil
                or host._modbus_read_fail_addresses[addr] ~= nil
            r.reads[addr] = r.reads[addr] or not failed
        end
    end
    for _, kind in ipairs(KINDS) do
        if #(host._emitted[kind] or {}) > emitted_before[kind] then
            r.kinds[kind] = true
        end
    end
    return r
end

local function serial()
    for i = #host._calls, 1, -1 do
        if host._calls[i].func == "set_sn" then return host._calls[i].args[1] end
    end
    return nil
end

-- Union of what the last `n` of `polls` read and emitted. Some drivers read a
-- slow block on every few polls only.
local function union(polls, n)
    local reads, kinds = {}, {}
    for i = #polls - n + 1, #polls do
        for addr, answered in pairs(polls[i].reads) do
            if answered then reads[addr] = true end
        end
        for kind in pairs(polls[i].kinds) do kinds[kind] = true end
    end
    return reads, kinds
end

local function sorted_keys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    return keys
end

local function run(label, polls_count)
    local polls = {}
    for i = 1, polls_count do polls[#polls + 1] = poll(label .. " " .. i) end
    return polls
end

local WINDOW = 6

----------------------------------------------------------------------------
-- Healthy reference.
----------------------------------------------------------------------------
start(nil)
next_gap = 5000
local healthy = run("healthy", 12)
local want_reads, want_kinds = union(healthy, WINDOW)
local want_sn = serial()
assert(next(want_kinds) ~= nil,
    "the healthy run emitted nothing; give this driver a fixture")

local function check(label, polls)
    local reads, kinds = union(polls, WINDOW)
    for _, kind in ipairs(sorted_keys(want_kinds)) do
        assert(kinds[kind], label .. ": no " .. kind .. " emitted after the device answered")
    end
    for _, addr in ipairs(sorted_keys(want_reads)) do
        assert(reads[addr], label .. ": register " .. addr
            .. " not read after the device answered")
    end
    if want_sn ~= nil then
        assert(serial() == want_sn, label .. ": serial " .. tostring(serial())
            .. ", healthy run reported " .. tostring(want_sn))
    end
end

----------------------------------------------------------------------------
-- 1. Asleep from start-up, then awake.
----------------------------------------------------------------------------
start(TRANSPORT)
next_gap = 5000
run("asleep", 8)
wake()
check("asleep at start-up", run("awake", 12))

----------------------------------------------------------------------------
-- 2. Silent mid-session, then awake again.
----------------------------------------------------------------------------
start(nil)
next_gap = 5000
run("before", 4)
silence()
run("silent", 8)
wake()
check("silent mid-session", run("back", 12))

----------------------------------------------------------------------------
-- 3. A register refused while the rest answer is asked again within five
--    minutes of being given up.
----------------------------------------------------------------------------
for _, addr in ipairs(sorted_keys(want_reads)) do
    start(nil)
    next_gap = 5000
    host._modbus_read_fail_addresses[addr] = REFUSAL
    run("refused " .. addr, 6)
    host._modbus_read_fail_addresses[addr] = nil
    local elapsed, answered = 0, false
    local n = 0
    while elapsed <= RETRY_MS + 2 * next_gap do
        n = n + 1
        local r = poll("register " .. addr .. " after refusal " .. n)
        elapsed = elapsed + next_gap
        if r.reads[addr] then answered = true break end
    end
    assert(answered, "register " .. addr .. " was not asked again within five "
        .. "minutes after it was refused six times")
end

print("ok " .. driver_path)
