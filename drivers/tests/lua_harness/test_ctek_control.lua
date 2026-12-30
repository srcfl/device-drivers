-- CTEK: the charging limit never passes the per-phase limit Core named.
-- Core sends ev_resume and ev_start with no budget, so a resume writes a
-- fresh order back, or only the minimum when the order is old and the last
-- limit allows it. With no limit known it writes nothing.
--
-- Usage: lua55 test_ctek_control.lua <driver id>
dofile("drivers/tests/lua_harness/host_mock.lua")

local id = assert(arg[1], "usage: test_ctek_control.lua <driver id>")
local LIMIT = ({ ctek = 0x1200, ctek_v2 = 0x2200, ctek_hybrid = 0x1200 })[id]
assert(LIMIT, "no limit register for " .. id)

-- max_a is 32 A, so a resume at max_a cannot be taken for anything else.
local function boot(config)
    host.reset()
    dofile("drivers/lua/" .. id .. ".lua")
    config = config or {}
    config.max_a = config.max_a or 32
    driver_init(config)
    driver_poll()
end

local function writes()
    local out = {}
    for _, call in ipairs(host._calls) do
        if call.func == "modbus_write" then
            assert(call.args[1] == LIMIT, "wrote register " .. tostring(call.args[1]))
            table.insert(out, call.args[2])
        end
    end
    return out
end

local function wrote(want, why)
    local w = writes()
    assert(w[#w] == want, string.format("%s: wrote %s A, want %s A", why, tostring(w[#w]), tostring(want)))
end

local function later(ms) host._millis_counter = host._millis_counter + ms end
local HOUR = 3600000

-- As Core sends them: the fuse rating with every order, the room left on the
-- phases only with a positive one.
local function order(w, cap)
    return driver_command("ev_set_current", w, {
        action = "ev_set_current", power_w = w, phase_mode = "3p", voltage = 230,
        max_amps_per_phase = 25, cap_amps_per_phase = cap,
    })
end
local function bare(action) return driver_command(action, 0, { action = action }) end

local failed = 0
local function case(name, run)
    local ok, err = pcall(run)
    if not ok then
        failed = failed + 1
        print(id .. ": FAIL " .. name .. ": " .. tostring(err))
    end
end

case("pause then resume brings a fresh order back", function()
    -- The contactor cycle Core runs to wake a car: 3 s between the two, with
    -- a poll that reads the 0 A back in between.
    for _, action in ipairs({ "ev_resume", "ev_start" }) do
        boot()
        assert(order(6900, 12)); wrote(10, "order")
        assert(bare("ev_pause")); wrote(0, "pause")
        later(3000)
        driver_poll()
        assert(bare(action)); wrote(10, action)
    end
end)

case("an old order resumes at the minimum", function()
    boot()
    assert(order(6900, 12))
    assert(bare("ev_pause"))
    later(HOUR)
    assert(bare("ev_resume")); wrote(6, "resume")
end)

case("an old order still standing resumes at the minimum", function()
    boot()
    assert(order(6900, 12))
    later(HOUR)
    driver_poll()
    assert(bare("ev_resume")); wrote(6, "resume")
end)

case("an order of 0 W resumes at no more than the minimum", function()
    -- With the fuse rating, and bare as Core's safety stand-down sends it.
    for _, stop in ipairs({ function() return order(0) end, function() return bare("ev_set_current") end }) do
        for _, wait in ipairs({ 3000, HOUR }) do
            boot()
            assert(order(6900, 12))
            assert(stop()); wrote(0, "0 W")
            later(wait)
            assert(bare("ev_resume")); wrote(6, "resume")
        end
    end
end)

case("no room for the minimum refuses the resume", function()
    -- A 0 W order names only the fuse rating, which must not replace the room.
    for _, cap in ipairs({ 5.8, 4, 0 }) do
        boot()
        assert(order(6900, cap)); wrote(0, "order")
        assert(order(0))
        local before = #writes()
        assert(bare("ev_resume") == false, "a resume without room was accepted")
        later(HOUR)
        assert(bare("ev_resume") == false, "a later resume without room was accepted")
        assert(#writes() == before, "resumed without room for 6 A")
    end
end)

case("a raised min_a needs that much room", function()
    boot({ min_a = 8 })
    assert(order(6900, 7.5))
    assert(bare("ev_resume") == false)
    wrote(0, "resume")
    assert(order(6900, 9)); wrote(9, "order")
    later(HOUR)
    assert(bare("ev_resume")); wrote(8, "resume")
end)

case("with no limit known a resume writes nothing", function()
    boot()
    assert(bare("ev_start") == true, "a start with no known limit was refused")
    assert(bare("ev_resume") == true)
    assert(#writes() == 0, "wrote " .. tostring(writes()[1]) .. " A with no limit known")
    local waits = 0
    for _, line in ipairs(host._logs) do
        if line:find("waits for Core's next order", 1, true) then waits = waits + 1 end
    end
    assert(waits == 1, "the wait was logged " .. waits .. " times")
end)

case("a limit read from the charger is not Core's", function()
    boot()
    host._modbus_registers.holding[LIMIT] = 32
    driver_poll()
    assert(bare("ev_resume") == true)
    assert(#writes() == 0, "wrote " .. tostring(writes()[1]) .. " A read back from the charger")
end)

case("an order stays within the limits Core names", function()
    boot()
    assert(order(11040, 16)); wrote(16, "an order at its cap")
    -- 15.6 A would round to 16 A in the register, 0.4 A over the limit.
    assert(order(10764, 15.6)); wrote(15, "rounding")
    assert(order(10764, 20)); wrote(16, "rounding with room")
    -- max_charge_w 11000 is 15.94 A, and still charges at 16.
    assert(order(11000, 15.94)); wrote(16, "a limit just under a whole amp")
    assert(order(22000, 8)); wrote(8, "cap_amps_per_phase")
    assert(order(22000)); wrote(25, "max_amps_per_phase")
    -- One phase by config, three in the order: 48 A on that phase.
    boot({ phases = 1 })
    assert(order(11040, 16)); wrote(16, "a one-phase charger")
    -- No limit named: max_a alone, as before.
    boot({ max_a = 16 })
    assert(driver_command("ev_set_current", 22000, { power_w = 22000 })); wrote(16, "max_a")
end)

case("a refused write returns false", function()
    boot()
    host._modbus_write_error = "modbus exception function=0x06 code=0x04"
    assert(order(6900, 12) == false)
    assert(bare("ev_resume") == false)
    host._modbus_write_error = nil
    assert(bare("ev_resume")); wrote(10, "resume")
end)

-- What Core sees of the cable after the last poll.
local function connected()
    local list = host._emitted.ev
    return list[#list].connected
end

case("a pause does not read as an unplugged car", function()
    -- Core sends no order to an unplugged car, so the pause would never end.
    for _, stop in ipairs({ function() return order(0) end, function() return bare("ev_pause") end }) do
        boot()
        assert(order(6900, 12))
        assert(stop()); wrote(0, "stop")
        for _ = 1, 3 do later(5000); driver_poll() end
        assert(connected() == true, "a paused car reads as unplugged")
    end
end)

case("a 0 A left by an earlier run does not read as an unplugged car", function()
    host.reset()
    host._modbus_registers.holding[LIMIT] = 0
    host._modbus_registers.holding[LIMIT + 1] = 16
    dofile("drivers/lua/" .. id .. ".lua")
    driver_init({ max_a = 32 })
    driver_poll()
    assert(connected() == true)
    assert(#writes() == 0, "wrote at start")
end)

case("a removed driver gives the charger back at max_a", function()
    boot({ max_a = 16 })
    assert(driver_release() == true)
    assert(#writes() == 0, "wrote to a charger FTW never set")
    assert(order(6900, 12))
    assert(order(0)); wrote(0, "stop")
    host._modbus_write_error = "modbus exception function=0x06 code=0x04"
    assert(driver_release() == false, "a refused handback was reported as done")
    host._modbus_write_error = nil
    assert(driver_release() == true); wrote(16, "handback")
end)

if failed > 0 then os.exit(1) end
print(id .. " control: ok")
