-- SolarEdge (solaredge, solaredge_legacy, solaredge_pv): a curtailment the
-- inverter will not release is reported by the stand-down until the release
-- holds, at most one write a minute.
-- Usage: lua55 test_solaredge_release.lua <driver id>
dofile("drivers/tests/lua_harness/host_mock.lua")

local id = assert(arg[1], "usage: test_solaredge_release.lua <driver id>")
local REFUSED = "modbus exception function=0x10 code=0x04"
local APC_ENABLE, APC_LIMIT = 61440, 61441

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    DRIVER = nil
    dofile("drivers/lua/" .. id .. ".lua")
    driver_init({ nominal_w = 10000 })
end

local function later(ms)
    host._millis_counter = host._millis_counter + ms
end

local function writes()
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func == "modbus_write" or c.func == "modbus_write_multiple" then n = n + 1 end
    end
    return n
end

local function released()
    local r = host._modbus_registers.holding
    return r[APC_ENABLE] == 0 and r[APC_LIMIT] == 100
end

-- Core runs the stand-down at every start: a cap left by an FTW that stopped
-- mid-curtail is released, without a command in this run.
boot()
host._modbus_registers.holding[APC_ENABLE], host._modbus_registers.holding[APC_LIMIT] = 1, 0
assert(driver_default_mode() == true and released(), id .. ": a leftover cap was not released at start")

-- An inverter that refuses the APC registers, with nothing curtailed in this
-- run: a refusal reports held and is not written again on every call.
boot()
host._modbus_write_error = REFUSED
for _ = 1, 8 do assert(driver_default_mode() == true, id .. ": nothing curtailed but reported false") end
assert(writes() == 1, id .. ": a refused release was rewritten on every call")

-- A refused release says so, waits a minute before it tries again, and
-- reports true once it holds.
boot()
assert(driver_command("curtail", 0, {}) == true)
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false, id .. ": a refused release reported held")
local tries = writes()
for _ = 1, 5 do assert(driver_default_mode() == false) end
assert(writes() == tries, id .. ": a refused release retried at once")
later(61000)
assert(driver_default_mode() == false)
assert(writes() == tries + 1, id .. ": the release never retried")
host._modbus_write_error = nil
later(61000)
assert(driver_default_mode() == true, id .. ": a release that held reported false")
assert(released(), id .. ": the cap was not released")
local n = writes()
assert(driver_default_mode() ~= false and writes() == n, id .. ": a held release wrote again")

-- A new curtailment re-arms the stand-down at once, even within a minute of
-- a refused one.
assert(driver_command("curtail", 1000, {}) == true)
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false)
host._modbus_write_error = nil
assert(driver_command("curtail", 1000, {}) == true)
assert(driver_default_mode() == true and released(), id .. ": a new curtailment was not released")

-- A curtailment that failed may still have reached the inverter. Core runs the
-- stand-down after it, and a refused release then is not "stood down".
boot()
host._modbus_write_error = REFUSED
assert(driver_command("curtail", 0, {}) == false)
assert(driver_default_mode() == false,
    id .. ": a refused release after a failed curtail reported held")
host._modbus_write_error = nil
later(61000)
assert(driver_default_mode() == true and released(), id .. ": a failed curtail was not released")

print(id .. " release tests passed")
