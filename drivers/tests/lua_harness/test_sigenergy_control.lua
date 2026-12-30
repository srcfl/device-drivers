-- Sigenergy control: a refused write comes back false, and a refused
-- stand-down after FTW commanded the inverter says so until it holds.
dofile("drivers/tests/lua_harness/host_mock.lua")

local REFUSED = "modbus exception function=0x10 code=0x04"

local seen = 0

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/sigenergy.lua")
    host._modbus_registers.input[30069] = 5800   -- rated charging power, W
    host._modbus_registers.input[30071] = 6400   -- rated discharging power, W
    driver_init({})
    seen = 0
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

-- The writes since the last look, as "address=value". A U32 is one number, or
-- "high:low" when the high word is used.
local function sent()
    local out = {}
    for i = seen + 1, #host._calls do
        local c = host._calls[i]
        if c.func == "modbus_write" then
            out[#out + 1] = c.args[1] .. "=" .. c.args[2]
        elseif c.func == "modbus_write_multiple" then
            local high, low = c.args[2][1], c.args[2][2]
            out[#out + 1] = c.args[1] .. "=" .. (high == 0 and low or high .. ":" .. low)
        end
    end
    seen = #host._calls
    return table.concat(out, " ")
end

local function expect(want, what)
    local got = sent()
    assert(got == want, string.format("%s:\n  wrote  %s\n  wanted %s", what, got, want))
end

local function logged(text)
    local n = 0
    for _, entry in ipairs(host._logs) do
        if entry:find(text, 1, true) then n = n + 1 end
    end
    return n
end

-- Every command that writes reports a refusal.
boot()
host._modbus_write_error = REFUSED
for _, c in ipairs({ { "init", 0 }, { "battery", 2000 }, { "battery", -2000 }, { "battery", 0 },
                     { "curtail", 1000 }, { "curtail_disable", 0 }, { "deinit", 0 } }) do
    assert(driver_command(c[1], c[2], {}) == false, c[1] .. " " .. c[2] .. " refused but reported true")
end

-- The power lands and the mode does not, and the other way round.
boot()
assert(driver_command("battery", 0, {}) == true)
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 2
assert(driver_command("battery", 2000, {}) == false, "a refused mode write reported true")
local before = writes()
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 1
assert(driver_command("battery", 2000, {}) == false)
assert(writes() == before + 1, "the sequence went on after a refused power write")

-- Writes that land report true.
boot()
assert(driver_command("battery", -2000, {}) == true)
assert(host._modbus_registers.holding[40031] == 5 and host._modbus_registers.holding[40035] == 2000)
assert(driver_command("curtail_disable", 0, {}) == true)

-- A refused stand-down after a command says so, tries again no more than
-- once a minute, and reports true once it holds.
boot()
assert(driver_command("battery", 2000, {}) == true)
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
assert(host._modbus_registers.holding[40029] == 0)
-- A new command re-arms it at once.
assert(driver_command("battery", -2000, {}) == true)
host._modbus_registers.holding[40029] = 1
assert(driver_default_mode() == true and host._modbus_registers.holding[40029] == 0,
    "a new command did not re-arm the stand-down")

-- An inverter FTW never commanded in this run: the stand-down is tried, a
-- refusal reports held, and the write is not repeated on every call.
boot()
host._modbus_write_error = REFUSED
for _ = 1, 8 do assert(driver_default_mode() == true, "a never-commanded inverter reported false") end
assert(writes() == 1, "a refused stand-down was rewritten on every call")

-- The limits take at most the rated power, 5800 W in and 6400 W out.
boot()
assert(driver_command("battery", 9000, {}) == true)
expect("40031=1 40029=1 40032=5800 40031=4", "a charge above rated power")
assert(driver_command("battery", -9000, {}) == true)
expect("40034=6400 40031=5", "a discharge above rated power")

-- Without the rated power FTW could not lift its limit again, so it sends
-- nothing. The next order asks again.
boot()
for _, broken in ipairs({ "none", "zero", "short" }) do
    host._modbus_read_fail_addresses[30068] = broken == "none" and REFUSED or nil
    host._modbus_read_short_counts[30068] = broken == "short" and 2 or nil
    host._modbus_registers.input[30069] = broken == "zero" and 0 or 5800
    for _, watts in ipairs({ 2000, -2000, 0 }) do
        assert(driver_command("battery", watts, {}) == false, "an order FTW cannot undo reported true")
    end
    expect("", "rated power " .. broken)
end
host._modbus_write_error = REFUSED
assert(driver_default_mode() == true, "FTW wrote nothing, so there is nothing to hand back")
host._modbus_write_error = nil
host._modbus_read_short_counts[30068] = nil
sent()
assert(driver_command("battery", 2000, {}) == true)
expect("40031=1 40029=1 40032=2000 40031=4", "the order once the rated power answers")

-- While the plant may still be charging on FTW's order the limits stay: at
-- rated power it would charge at full speed.
boot()
assert(driver_command("battery", 500, {}) == true)
sent()
host._modbus_write_error = REFUSED
assert(driver_default_mode() == false)
expect("40029=0 40031=2", "a stand-down that ended nothing")
host._modbus_write_error = nil
later(61000)
assert(driver_default_mode() == true)
expect("40029=0 40031=2 40032=5800 40034=6400", "the retry")

-- The solar limit is Core's to lift after a stand-down. A stop lifts it.
boot()
assert(driver_command("curtail", 1500, {}) == true)
expect("40036=1500", "curtail")
assert(driver_default_mode() == true)
expect("40029=0", "the stand-down of a plant whose battery FTW never ordered")
assert(driver_command("curtail_disable", 0, {}) == true)
expect("40036=65535:65534", "curtail_disable")
assert(driver_default_mode() == true and driver_cleanup() == true)
expect("40029=0", "a cleanup with no limit left")
for _, stop in ipairs({ "deinit", "cleanup" }) do
    boot()
    assert(driver_command("curtail", 1500, {}) == true)
    sent()
    local ok
    if stop == "deinit" then ok = driver_command("deinit", 0, {}) else ok = driver_cleanup() end
    assert(ok == true)
    expect("40029=0 40036=65535:65534", stop .. " with a solar limit")
end

-- With its own switch off in the app the plant takes the write and 40029 stays
-- 0. The poll says so once, and the next order turns remote control on again.
boot()
driver_poll()
assert(logged("Remote EMS Scheduling Enable") == 0, "warned before FTW asked for remote control")
assert(driver_command("battery", 2000, {}) == true)
driver_poll()
assert(logged("Remote EMS Scheduling Enable") == 0, "warned with remote control on")
for _ = 1, 3 do
    host._modbus_registers.holding[40029] = 0
    driver_poll()
    sent()
    assert(driver_command("battery", 2000, {}) == true)
    expect("40031=1 40029=1 40032=2000 40031=4", "the order after remote control went off")
end
assert(logged("Remote EMS Scheduling Enable") == 1, "the warning was repeated")

print("sigenergy control tests passed")
