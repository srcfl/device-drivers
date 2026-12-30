-- ATMOCE control: a refused write comes back false, and a refused stand-down
-- after FTW commanded the gateway says so until it holds.
dofile("drivers/tests/lua_harness/host_mock.lua")

local REFUSED = "modbus exception function=0x10 code=0x04"

local seen = 0

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/atmoce.lua")
    host._modbus_registers.holding[60026] = 0x0106   -- protocol 1.6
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
for _, c in ipairs({ { "init", 0 }, { "battery", 3000 }, { "battery", -3000 }, { "battery", 0 },
                     { "curtail", 1000 }, { "curtail_disable", 0 }, { "deinit", 0 } }) do
    assert(driver_command(c[1], c[2], {}) == false, c[1] .. " " .. c[2] .. " refused but reported true")
end

-- The power lands and the direction does not, and the other way round.
boot()
assert(driver_command("battery", 0, {}) == true)
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 2
assert(driver_command("battery", 9000, {}) == false, "a refused direction write reported true")
local before = writes()
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 1
assert(driver_command("battery", 9000, {}) == false)
assert(writes() == before + 1, "the sequence went on after a refused power write")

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

-- A solar limit goes to the gateway's own register and leaves the battery
-- order alone. Up to 1.1.3 it charged the battery at that power.
boot()
assert(driver_command("battery", -2000, {}) == true)
sent()
assert(driver_command("curtail", 1500, {}) == true)
expect("60322=1500", "curtail while FTW runs the battery")
assert(driver_command("curtail_disable", 0, {}) == true)
expect("60322=65535:65535", "curtail_disable while FTW runs the battery")

-- While the gateway runs the battery, it gets the battery straight back.
boot()
assert(driver_command("curtail", 1500, {}) == true)
expect("60301=1 60310=99 60322=1500 60310=2 60301=0", "curtail while the gateway runs the battery")
assert(driver_command("curtail_disable", 0, {}) == true)
expect("60301=1 60310=99 60322=65535:65535 60310=2 60301=0", "curtail_disable after it")

-- A run that did not set the limit lifts it too: Core remembers across a
-- restart that it owes that.
boot()
assert(driver_command("curtail_disable", 0, {}) == true)
expect("60301=1 60310=99 60322=65535:65535 60310=2 60301=0", "curtail_disable after a restart")

-- A refused write is false, and the battery goes back whatever was refused.
for n = 1, 5 do
    boot()
    host._modbus_write_attempts, host._modbus_write_fail_at = 0, n
    assert(driver_command("curtail", 1500, {}) == false, "write " .. n .. " refused but reported true")
    assert(sent():find("60310=2 60301=0$"), "the battery was not handed back after refused write " .. n)
end

-- A stand-down leaves the limit to Core. A stop lifts it.
boot()
assert(driver_command("battery", 3000, {}) == true and driver_command("curtail", 1500, {}) == true)
sent()
assert(driver_default_mode() == true)
expect("60310=2 60301=0", "a stand-down with a solar limit")
assert(driver_cleanup() == true)
expect("60301=1 60310=99 60322=65535:65535 60310=2 60301=0", "a cleanup with a solar limit")
boot()
assert(driver_command("battery", 3000, {}) == true and driver_command("curtail", 1500, {}) == true)
sent()
assert(driver_command("deinit", 0, {}) == true)
expect("60322=65535:65535 60310=2 60301=0", "deinit with a solar limit")

-- A gateway before protocol 1.6 has no solar limit: refused without a write,
-- said once, and there is nothing to lift.
boot()
host._modbus_registers.holding[60026] = 0x0105
for _ = 1, 3 do assert(driver_command("curtail", 1500, {}) == false, "a limit the gateway lacks reported true") end
assert(logged("solar limit refused") == 1, "the refusal was not logged once")
assert(driver_command("curtail_disable", 0, {}) == true)
expect("", "a gateway without a solar limit")

-- A gateway that does not answer may still hold a limit.
boot()
host._modbus_read_error = "modbus transport failure: i/o timeout"
assert(driver_command("curtail", 1500, {}) == false)
assert(driver_command("curtail_disable", 0, {}) == false, "a limit nobody could check reported lifted")
expect("", "a gateway that does not answer")
host._modbus_read_error = nil
assert(driver_command("curtail", 1500, {}) == true, "the protocol version was not asked for again")

print("atmoce control tests passed")
