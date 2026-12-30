-- ATMOCE control: a refused write comes back false, and a refused stand-down
-- after FTW commanded the gateway says so until it holds.
dofile("drivers/tests/lua_harness/host_mock.lua")

local REFUSED = "modbus exception function=0x10 code=0x04"

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/atmoce.lua")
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

-- Every command that writes reports a refusal.
boot()
host._modbus_write_error = REFUSED
for _, c in ipairs({ { "init", 0 }, { "battery", 3000 }, { "battery", -3000 }, { "battery", 0 },
                     { "curtail", 1000 }, { "curtail_disable", 0 }, { "deinit", 0 } }) do
    assert(driver_command(c[1], c[2], {}) == false, c[1] .. " " .. c[2] .. " refused but reported true")
end

-- The mode lands and the power does not: the old power still holds.
boot()
host._modbus_write_fail_at = 2
assert(driver_command("battery", 9000, {}) == false, "a refused power write reported true")
local before = writes()
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 1
assert(driver_command("battery", 9000, {}) == false)
assert(writes() == before + 1, "the sequence went on after a refused mode write")

-- Writes that land report true.
boot()
assert(driver_command("battery", 3000, {}) == true)
assert(host._modbus_registers.holding[60310] == 0)
assert(host._modbus_registers.holding[60315] == 3000)

-- A refused stand-down after a command says so, tries again no more than
-- once a minute, and reports true once it holds.
boot()
assert(driver_command("battery", 3000, {}) == true)
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false, "a refused stand-down reported held")
local tries = writes()
for _ = 1, 5 do assert(driver_default_mode() == false) end
assert(writes() == tries, "a refused stand-down retried at once")
later(61000)
assert(driver_default_mode() == false)
assert(writes() > tries, "the stand-down never retried")
host._modbus_write_error = nil
later(61000)
assert(driver_default_mode() == true, "a stand-down that held reported false")
assert(host._modbus_registers.holding[60310] == 2 and host._modbus_registers.holding[60301] == 0)
-- A new command re-arms it at once.
assert(driver_command("battery", -2000, {}) == true)
assert(driver_default_mode() == true and host._modbus_registers.holding[60310] == 2,
    "a new command did not re-arm the stand-down")

-- A gateway FTW never commanded in this run: the stand-down is tried, a
-- refusal reports held, and the write is not repeated on every call.
boot()
host._modbus_write_error = REFUSED
for _ = 1, 8 do assert(driver_default_mode() == true, "a never-commanded gateway reported false") end
assert(writes() == 2, "a refused stand-down was rewritten on every call")

-- A refused exit from forced mode does not keep FTW from turning remote
-- control off, on the default path or on an explicit deinit.
for _, stand_down in ipairs({ function() return driver_default_mode() end, function() return driver_command("deinit", 0, {}) end }) do
    boot()
    assert(driver_command("init", 0, {}) == true)
    assert(host._modbus_registers.holding[60301] == 1)
    host._modbus_write_attempts, host._modbus_write_fail_at = 0, 1
    assert(stand_down() == false, "a half stand-down reported held")
    assert(host._modbus_registers.holding[60301] == 0, "remote control stayed on")
end

print("atmoce control tests passed")
