-- ctc_ecozenith: hold several controls at once and hand each back by itself.
--
-- Usage: lua55 test_ctc_ecozenith_control.lua

local script_dir = arg[0]:match("(.*/)") or "./"
dofile(script_dir .. "host_mock.lua")

local ROOT = script_dir .. "../../../"
local SG, DHW, PRICE, CURVE = 1100, 1007, 1005, 1023
local failed = 0

local function eq(what, got, want)
    if got ~= want then
        failed = failed + 1
        io.stderr:write(string.format("FAIL %s: got %s, want %s\n", what, tostring(got), tostring(want)))
    end
end

local function start()
    host.reset()
    for a = 62000, 62015 do host._modbus_registers.holding[a] = 0 end
    dofile(ROOT .. "drivers/lua/ctc_ecozenith.lua")
    driver_init({})
    host._calls = {}
end

-- What was written since the last call: register -> value, and how many.
local function writes()
    local w, n = {}, 0
    for _, c in ipairs(host._calls) do
        if c.func:match("^modbus_write") then
            w[c.args[1]] = type(c.args[2]) == "table" and c.args[2][1] or c.args[2]
            n = n + 1
        end
    end
    host._calls = {}
    return w, n
end

local function metric(name) return host._metrics[name] and host._metrics[name].value end
local function set(id, v) return driver_command(id, 0, { action = id, value = v }) end
local function release(id) return driver_command(id, 0, { action = id, release = true }) end
local function refuse(on) host._modbus_write_error = on and "timeout" or nil end
local function three()
    start()
    set("set_smartgrid", 3)
    set("set_flow_offset", -2)
    set("set_dhw_mode", 0)
    writes()
end

-- Nothing is written until FTW says so.
start()
driver_poll()
local w, n = writes()
eq("writes without a command", n, 0)

-- Three at once, and each is sent again at every poll.
eq("blocking", set("set_smartgrid", 3), true)
eq("curve", set("set_flow_offset", -2), true)
eq("hot water", set("set_dhw_mode", 0), true)
w = writes()
eq("SmartGrid register", w[SG], 1)
eq("curve register", w[CURVE], 65516)
eq("hot water register", w[DHW], 0)
driver_poll()
w, n = writes()
eq("renewed", n, 3)
eq("hp_smartgrid_held", metric("hp_smartgrid_held"), 3)
eq("hp_flow_offset_c", metric("hp_flow_offset_c"), -2)
eq("hp_dhw_mode_held", metric("hp_dhw_mode_held"), 0)

-- Each goes back alone. The mode is left for the pump to reset: what the
-- owner chose on the display is not known.
for _, t in ipairs({ { "set_smartgrid", SG, 0 }, { "set_flow_offset", CURVE, 0 }, { "set_dhw_mode", DHW, nil } }) do
    three()
    eq("release " .. t[1], release(t[1]), true)
    w = writes()
    eq(t[1] .. " written back", w[t[2]], t[3])
    driver_poll()
    w, n = writes()
    eq(t[1] .. ": the others stay", n, 2)
    eq(t[1] .. ": not renewed", w[t[2]], nil)
end

-- Default mode and cleanup hand back all of them.
for _, f in ipairs({ "driver_default_mode", "driver_cleanup" }) do
    three()
    _G[f]()
    w = writes()
    eq(f .. " SmartGrid", w[SG], 0)
    eq(f .. " curve", w[CURVE], 0)
    driver_poll()
    w, n = writes()
    eq(f .. ": nothing renewed", n, 0)
end

-- A release the pump does not take is reported, and tried again. The old
-- value is never sent again meanwhile.
three()
refuse(true)
eq("refused release", release("set_smartgrid"), false)
eq("refused default", driver_default_mode(), false)
writes()
refuse(false)
driver_poll()
w = writes()
eq("tried again, SmartGrid", w[SG], 0)
eq("tried again, curve", w[CURVE], 0)
driver_poll()
w, n = writes()
eq("done", n, 0)

-- A command that fails is not sent behind FTW's back later.
start()
refuse(true)
eq("refused command", set("set_smartgrid", 3), false)
refuse(false)
writes()
driver_poll()
w = writes()
eq("normal after a refused command", w[SG], 0)

-- Out of range, not whole, not a number, not a control.
start()
for _, t in ipairs({ { "set_smartgrid", 4 }, { "set_smartgrid", 1.5 }, { "set_dhw_mode", 3 }, { "set_dhw_mode", -1 },
    { "set_el_price_mode", 0 }, { "set_flow_offset", 3.5 }, { "set_flow_offset", -4 }, { "set_flow_offset", 0 / 0 },
    { "set_nothing", 1 }, { "set_smartgrid", nil } }) do
    eq("refuses " .. t[1] .. " " .. tostring(t[2]), set(t[1], t[2]), false)
end
w, n = writes()
eq("nothing written", n, 0)
set("set_el_price_mode", 3)
eq("price register", writes()[PRICE], 3)
for v, raw in pairs({ [0] = 0, [1] = 2, [2] = 3, [3] = 1 }) do
    set("set_smartgrid", v)
    eq("SmartGrid " .. v, writes()[SG], raw)
end

-- The controls go on while the pump does not answer reads.
three()
host._modbus_read_fail_addresses[62000] = "timeout"
for _ = 1, 10 do driver_poll() end
w, n = writes()
eq("renewed while reads fail", n, 30)

if failed > 0 then
    print("FAILED " .. failed)
    os.exit(1)
end

-- Thermal metadata for Core heat rules (srcfl/ftw#2300)
local by_id = {}
for _, c in ipairs(DRIVER.controls) do by_id[c.id] = c end
assert(by_id.set_smartgrid.asset == "space_heat", "set_smartgrid asset")
assert(by_id.set_smartgrid.strategy == "discrete_mode", "set_smartgrid strategy")
assert(by_id.set_smartgrid.device_hold_max_s == 300, "set_smartgrid device_hold_max_s")
assert(by_id.set_smartgrid.release_alone == true, "set_smartgrid release_alone")
assert(by_id.set_dhw_mode.asset == "dhw", "set_dhw_mode asset")
assert(by_id.set_dhw_mode.strategy == "discrete_mode", "set_dhw_mode strategy")
assert(by_id.set_dhw_mode.device_hold_max_s == 300, "set_dhw_mode device_hold_max_s")
assert(by_id.set_dhw_mode.release_alone == true, "set_dhw_mode release_alone")
print("PASS")
