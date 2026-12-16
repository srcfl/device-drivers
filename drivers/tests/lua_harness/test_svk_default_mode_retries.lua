-- SVK drivers: a refused safe revert returns false, is written again at most
-- once a minute, and goes through once the link is back.
--
-- FTW Core blocks every command after a refused default mode until a later
-- default mode call succeeds, so a driver that stops writing after a few
-- refusals keeps the battery out of reach until a restart.
-- Usage: lua55 test_svk_default_mode_retries.lua <driver id>
dofile("drivers/tests/lua_harness/host_mock.lua")

local id = assert(arg[1], "usage: test_svk_default_mode_retries.lua <driver id>")
local REFUSED = "modbus transport failure: i/o timeout"

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/" .. id .. ".lua")
    host._modbus_registers.holding[20] = { 50000, 0 }   -- deye-svk rated power
    pcall(driver_init, {})
end

local function later(ms)
    host._millis_counter = host._millis_counter + ms
end

local function writes()
    local n = 0
    for _, c in ipairs(host._calls) do
        if c.func:match("^modbus_write") then n = n + 1 end
    end
    return n
end

-- Three refusals fit in well under a second of bus trouble. They must not
-- end the retries.
boot()
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false, id .. ": a refused revert reported held")
local tries = writes()
for _ = 1, 5 do assert(driver_default_mode() == false) end
assert(writes() == tries, id .. ": a refused revert was rewritten at once")
for _ = 1, 4 do
    later(61000)
    assert(driver_default_mode() == false)
end
assert(writes() > tries, id .. ": the revert never retried")
host._modbus_write_error = nil
later(61000)
local before = writes()
assert(driver_default_mode() == true, id .. ": the revert did not hold once the link was back")
assert(writes() > before, id .. ": the revert was reported without a write")

-- A command that lands re-arms the revert at once, even within a minute of
-- a refused one.
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false)
host._modbus_write_error = nil
assert(driver_command("deinit", 0, {}) == true)
before = writes()
assert(driver_default_mode() == true and writes() > before, id .. ": a command did not re-arm the revert")

print(id .. " default mode retries passed")
