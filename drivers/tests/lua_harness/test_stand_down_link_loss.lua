-- A stand-down lost on the link says nothing about the device: it may still
-- hold what FTW last asked for, or what an FTW that stopped earlier left.
-- So it is false, and the next call writes again without waiting. FTW Core
-- calls once more on the first good poll after an outage and otherwise spaces
-- its own calls out; a wait here would leave the device forced meanwhile.
--
-- Usage: lua55 test_stand_down_link_loss.lua <driver id>
dofile("drivers/tests/lua_harness/host_mock.lua")

local id = assert(arg[1], "usage: test_stand_down_link_loss.lua <driver id>")

-- The command that leaves the device forced, and a register that shows it,
-- with the value that means handed back. `forced` is what an earlier FTW left,
-- for a driver that leaves any other value alone.
local BATTERY, CURTAIL = { "battery", -3000 }, { "curtail", 1000 }
local CASES = {
    ["atmoce"]              = { BATTERY, 60310, 2 },
    ["sigenergy"]           = { BATTERY, 40029, 0 },
    ["solinteg"]            = { BATTERY, 50000, 257, forced = 771 },
    ["solaredge"]           = { CURTAIL, 61440, 0 },
    ["solaredge_legacy"]    = { CURTAIL, 61440, 0 },
    ["solaredge_pv"]        = { CURTAIL, 61440, 0 },
    -- 50000 W in two words. Nothing is written before a curtailment.
    ["sma_pv"]              = { CURTAIL, 40916, 50000, only_after_command = true },
    ["50-125k-svk"]         = { nil, 44280, 0 },
    ["50-125k-svk-slew"]    = { nil, 44280, 0 },
    ["50-125k-svk-ac-slew"] = { nil, 44280, 0 },
    ["deye-svk"]            = { nil, 1100, 0 },
    ["konja-261-svk"]       = { nil, nil, nil },
}
local case = assert(CASES[id], "no case for " .. id)
local command, register, handed_back = case[1], case[2], case[3]

local LOST = {
    "modbus transport failure: i/o timeout",
    "dial tcp 192.0.2.1:502: connect: connection refused",
    "modbus reconnect backoff active",
    "modbus exception function=0x10 code=0x06",
    "modbus exception function=0x10 code=0x0b",
}

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    DRIVER = nil
    dofile("drivers/lua/" .. id .. ".lua")
    host._modbus_registers.holding[20] = { 50000, 0 }   -- deye-svk rated power
    host._modbus_registers.input[30069] = 5800          -- sigenergy rated power
    host._modbus_registers.input[30071] = 6400
    pcall(driver_init, { nominal_w = 10000 })
end

local function writes()
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func:match("^modbus_write") then n = n + 1 end
    end
    return n
end

for _, lost in ipairs(LOST) do
    for _, commanded in ipairs({ true, false }) do
        if commanded and command or not commanded and not case.only_after_command then
            local label = id .. (commanded and ", commanded, " or ", never commanded, ") .. lost .. ": "
            boot()
            if commanded then
                assert(driver_command(command[1], command[2], {}) == true, label .. "the command did not land")
            end
            if register then host._modbus_registers.holding[register] = case.forced or 9 end

            host._modbus_write_error = lost
            assert(driver_default_mode() == false, label .. "a lost stand-down reported held")

            -- The link is back within the same second.
            host._modbus_write_error = nil
            local before = writes()
            assert(driver_default_mode() == true, label .. "the stand-down did not hold once the link was back")
            assert(writes() > before, label .. "the stand-down reported held without a write")
            if register then
                assert(host._modbus_registers.holding[register] == handed_back, label .. "the device was not handed back")
            end
        end
    end
end

print(id .. " stand-down after a lost link passed")
