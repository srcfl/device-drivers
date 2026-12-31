-- Solinteg control: a refused write comes back false, and a refused
-- stand-down after FTW commanded the inverter says so until it holds.
dofile("drivers/tests/lua_harness/host_mock.lua")

local REFUSED = "modbus exception function=0x06 code=0x04"
local MODE_GENERAL = 257

local seen = 0

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    dofile("drivers/lua/solinteg.lua")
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
for _, c in ipairs({ { "init", 0 }, { "battery", 2000 }, { "battery", -2000 },
                     { "battery", 0 }, { "deinit", 0 } }) do
    assert(driver_command(c[1], c[2], {}) == false, c[1] .. " " .. c[2] .. " refused but reported true")
end

-- The power lands and the PV priority does not.
boot()
assert(driver_command("battery", 0, {}) == true)
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 2
assert(driver_command("battery", 2000, {}) == false, "a refused priority write reported true")
local before = writes()
host._modbus_write_attempts, host._modbus_write_fail_at = 0, 1
assert(driver_command("battery", 2000, {}) == false)
assert(writes() == before + 1, "the sequence went on after a refused power write")

-- Writes that land report true.
boot()
assert(driver_command("battery", 2000, {}) == true)
assert(host._modbus_registers.holding[50207] == 65536 - 200)

-- A refused stand-down after a command says so, tries again no more than
-- once a minute, and reports true once it holds.
boot()
assert(driver_command("init", 0, {}) == true)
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
assert(host._modbus_registers.holding[50000] == MODE_GENERAL)
-- A new command re-arms it at once.
assert(driver_command("init", 0, {}) == true)
assert(driver_default_mode() == true and host._modbus_registers.holding[50000] == MODE_GENERAL,
    "a new command did not re-arm the stand-down")

-- An inverter FTW never commanded in this run: the stand-down is tried, a
-- refusal reports held, and the write is not repeated on every call.
boot()
host._modbus_registers.holding[50000] = 771   -- left so by an earlier run
host._modbus_write_error = REFUSED
for _ = 1, 8 do assert(driver_default_mode() == true, "a never-commanded inverter reported false") end
assert(writes() == 1, "a refused stand-down was rewritten on every call")

-- The mode cannot be read on a lost link: nothing is written over it, and the
-- stand-down goes out again.
boot()
host._modbus_registers.holding[50000] = 0x0103   -- UPS
host._modbus_read_error = "modbus transport failure: i/o timeout"
assert(driver_default_mode() == false, "an unread mode reported held")
expect("", "the stand-down on a lost link")
host._modbus_read_error = nil
assert(driver_default_mode() == true)

-- A mode the owner chose is left alone at start and comes back after an order.
boot()
host._modbus_registers.holding[50000] = 0x0103   -- UPS
assert(driver_default_mode() == true)
expect("", "the stand-down at start")
assert(driver_command("battery", 2000, {}) == true)
assert(driver_default_mode() == true)
assert(host._modbus_registers.holding[50000] == 0x0103, "the owner's mode did not come back")

-- No public register limits solar power. Up to 1.2.2 the driver charged the
-- battery at the limit instead. It refuses, says why once, and touches nothing.
boot()
for _ = 1, 3 do assert(driver_command("curtail", 1000, {}) == false, "a limit the driver lacks reported true") end
assert(driver_command("curtail_disable", 0, {}) == true, "nothing to lift, but it reported a failure")
expect("", "curtail")
assert(logged("solar limit refused") == 1, "the refusal was not logged once")
host._modbus_write_error = REFUSED
assert(driver_default_mode() == true, "a refused curtail counted as an order")

print("solinteg control tests passed")
