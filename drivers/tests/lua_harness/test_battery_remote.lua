-- FTW Core sends `battery` and never `init`, and it stands every driver down
-- at start. So the driver turns remote control on by itself before the first
-- battery order after a start or a hand-back, without letting an old order in
-- the device run meanwhile.
--
-- Usage: lua55 test_battery_remote.lua <driver id> <case>
dofile("drivers/tests/lua_harness/host_mock.lua")

local id, case = arg[1], arg[2]
local REFUSED = "modbus exception function=0x10 code=0x04"

-- Every write in order, as "address=value". take: what goes first when the
-- device runs its own battery. A U32 is its low word; the high one must be 0.
local DRIVERS = {
    sigenergy = {
        take = "40031=1 40029=1",
        charge = "40032=3000 40031=4", discharge = "40034=2000 40031=5", hold = "40031=1",
        start = "40029=0", release = "40029=0 40031=2 40032=5800 40034=6400",
        -- What a stopped FTW or another controller may have left behind, and
        -- what the device must hold when remote control comes on.
        left = "40029=0 40031=2 40032=5800 40034=6400",
        remote = { 40029, 1 }, old = { [40031] = 6, [40034] = 0, [40035] = 5000 }, quiet = { 40031, 1 },
    },
    atmoce = {
        take = "60301=1 60310=99",
        charge = "60314=3000 60310=0", discharge = "60314=2000 60310=1", hold = "60310=99",
        start = "60310=2 60301=0", release = "60310=2 60301=0", left = "60310=2 60301=0",
        remote = { 60301, 1 },
    },
    solinteg = {
        take = "50207=0 50000=771",
        charge = "50207=65236 50210=0", discharge = "50207=200 50210=0", hold = "50207=0 50210=0",
        -- The owner runs it in economic mode, 258.
        start = "", release = "50000=258", own = { [50000] = 258 },
        left = "50000=257",
        remote = { 50000, 771 }, old = { [50207] = 500 }, quiet = { 50207, 0 },
    },
}
local d = assert(DRIVERS[id], "no driver " .. tostring(id))

local seen = 0

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/" .. id .. ".lua")
    -- Sigenergy: rated charging power 5800 W, discharging 6400 W.
    host._modbus_registers.input[30069] = 5800
    host._modbus_registers.input[30071] = 6400
    for addr, value in pairs(d.own or {}) do host._modbus_registers.holding[addr] = value end
    driver_init({})
    seen = #host._calls
end

-- The writes since the last look, refused ones included.
local function sent()
    local out = {}
    for i = seen + 1, #host._calls do
        local c = host._calls[i]
        if c.func == "modbus_write" then
            out[#out + 1] = c.args[1] .. "=" .. c.args[2]
        elseif c.func == "modbus_write_multiple" then
            assert(c.args[2][1] == 0)
            out[#out + 1] = c.args[1] .. "=" .. c.args[2][2]
        end
    end
    seen = #host._calls
    return table.concat(out, " ")
end

local function expect(want, what)
    local got = sent()
    assert(got == want, string.format("%s %s:\n  wrote  %s\n  wanted %s", id, what, got, want))
end

local function battery(watts, want, what)
    assert(driver_command("battery", watts, {}) == true, what .. " came back false")
    expect(want, what)
end

local function count(list)
    local n = 0
    for _ in list:gmatch("%S+") do n = n + 1 end
    return n
end

local function fail_write(n)
    host._modbus_write_attempts, host._modbus_write_fail_at = 0, n
end

local CASES = {}

function CASES.start_writes_no_more_than_the_stand_down()
    boot()
    expect("", "init")
    driver_poll()
    expect("", "a poll")
    assert(driver_default_mode() == true)
    expect(d.start, "the stand-down at start")
end

-- A power cut stopped the last FTW while it held the battery.
function CASES.an_earlier_run_is_handed_back_at_start()
    boot()
    host._modbus_registers.holding[d.remote[1]] = d.remote[2]
    assert(driver_default_mode() == true)
    expect(d.left, "the stand-down at start")
    host._millis_counter = host._millis_counter + 61000
    assert(driver_default_mode() == true)
end

function CASES.first_order_turns_remote_control_on()
    for _, order in ipairs({ { 3000, d.charge }, { -2000, d.discharge }, { 0, d.hold } }) do
        boot()
        assert(driver_default_mode() == true)
        sent()
        battery(order[1], d.take .. " " .. order[2], "the first order, " .. order[1] .. " W")
    end
end

function CASES.later_orders_leave_remote_control_alone()
    boot()
    battery(3000, d.take .. " " .. d.charge, "the first order")
    battery(3000, d.charge, "the same order again")
    battery(-2000, d.discharge, "a later order the other way")
    battery(0, d.hold, "0 W")
    battery(3000, d.charge, "an order after 0 W")
end

function CASES.an_old_order_does_not_run_when_remote_control_comes_on()
    boot()
    for addr, value in pairs(d.old) do host._modbus_registers.holding[addr] = value end
    local write, checked = host.write, false
    host.write = function(addr, value)
        if addr == d.remote[1] and value == d.remote[2] then
            checked = true
            assert(host._modbus_registers.holding[d.quiet[1]] == d.quiet[2],
                "remote control came on with the old order in the device")
        end
        return write(addr, value)
    end
    local ok = driver_command("battery", 3000, {})
    host.write = write
    assert(ok == true and checked, "remote control never came on")
end

function CASES.release_then_an_order_turns_it_on_again()
    for name, release in pairs({
        default = function() return driver_default_mode() end,
        deinit = function() return driver_command("deinit", 0, {}) end,
        cleanup = function() return driver_cleanup() end,
    }) do
        boot()
        battery(3000, d.take .. " " .. d.charge, "the first order")
        battery(-2000, d.discharge, "a later order")
        assert(release() == true, name .. " came back false")
        expect(d.release, name)
        battery(-2000, d.take .. " " .. d.discharge, "the first order after " .. name)
    end
end

function CASES.cleanup_after_a_stand_down_writes_nothing()
    boot()
    battery(3000, d.take .. " " .. d.charge, "the first order")
    assert(driver_default_mode() == true)
    sent()
    assert(driver_cleanup() == true)
    expect("", "cleanup")
end

-- A write the device refuses ends the order, comes back false and leaves
-- nothing that keeps the next stand-down or order from being complete.
function CASES.a_refused_write_fails_the_first_order()
    local whole = d.take .. " " .. d.charge
    for n = 1, count(whole) do
        boot()
        fail_write(n)
        assert(driver_command("battery", 3000, {}) == false, "write " .. n .. " refused but reported true")
        assert(count(sent()) == n, "the order went on after refused write " .. n)
        assert(driver_default_mode() == true)
        expect(d.release, "the stand-down after refused write " .. n)
        battery(3000, whole, "the order after refused write " .. n)
    end
end

function CASES.a_refused_write_fails_a_later_order()
    for n = 1, count(d.discharge) do
        boot()
        battery(3000, d.take .. " " .. d.charge, "the first order")
        fail_write(n)
        assert(driver_command("battery", -2000, {}) == false, "write " .. n .. " refused but reported true")
        assert(count(sent()) == n, "the order went on after refused write " .. n)
    end
end

function CASES.a_refused_release_is_false_and_tried_again()
    for name, release in pairs({
        default = function() return driver_default_mode() end,
        deinit = function() return driver_command("deinit", 0, {}) end,
        cleanup = function() return driver_cleanup() end,
    }) do
        for n = 1, count(d.release) do
            boot()
            battery(3000, d.take .. " " .. d.charge, "the first order")
            fail_write(n)
            assert(release() == false, name .. " reported held with write " .. n .. " refused")
            expect(d.release, name .. " with write " .. n .. " refused")
            host._millis_counter = host._millis_counter + 61000
            assert(driver_default_mode() == true, "the retry came back false")
            expect(d.release, "the retry")
        end
    end
end

function CASES.init_takes_control_and_the_order_does_not_repeat_it()
    boot()
    assert(driver_command("init", 0, {}) == true)
    expect(d.take, "init")
    battery(3000, d.charge, "the order after init")
end

assert(CASES[case], "no case " .. tostring(case))()
print(id .. " " .. case .. " passed")
