-- SMA PV: a curtailment the inverter will not release is reported by the
-- stand-down until the release holds, at most one write a minute.
dofile("drivers/tests/lua_harness/host_mock.lua")

local REFUSED = "modbus exception function=0x10 code=0x04"
local SETPOINT = 40915

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/sma_pv.lua")
    driver_init({})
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

local function setpoint()
    local r = host._modbus_registers.holding
    return r[SETPOINT] * 65536 + r[SETPOINT + 1]
end

-- Nothing curtailed: nothing to release, no write.
boot()
assert(driver_default_mode() ~= false)
assert(writes() == 0, "a stand-down with nothing curtailed wrote")

-- A refused release says so, waits a minute before it tries again, and
-- reports true once it holds.
boot()
assert(driver_command("curtail", 0, {}) == true)
assert(setpoint() == 0)
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false, "a refused release reported held")
local tries = writes()
for _ = 1, 5 do assert(driver_default_mode() == false) end
assert(writes() == tries, "a refused release retried at once")
later(61000)
assert(driver_default_mode() == false)
assert(writes() == tries + 1, "the release never retried")
host._modbus_write_error = nil
later(61000)
assert(driver_default_mode() == true, "a release that held reported false")
assert(setpoint() == 50000, "the cap was not released")
local n = writes()
assert(driver_default_mode() ~= false and writes() == n, "a held release wrote again")

-- A new curtailment re-arms the stand-down at once, even within a minute of
-- a refused one.
assert(driver_command("curtail", 1000, {}) == true)
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false)
host._modbus_write_error = nil
assert(driver_command("curtail", 1000, {}) == true)
assert(driver_default_mode() == true and setpoint() == 50000,
    "a new curtailment was not released")

-- A curtailment that failed may still have reached the inverter. Core runs the
-- stand-down after it, and a refused release then is not "stood down".
boot()
host._modbus_write_error = REFUSED
assert(driver_command("curtail", 0, {}) == false)
assert(driver_default_mode() == false, "a refused release after a failed curtail reported held")
host._modbus_write_error = nil
later(61000)
assert(driver_default_mode() == true and setpoint() == 50000,
    "a failed curtail was not released")

print("sma_pv release tests passed")
