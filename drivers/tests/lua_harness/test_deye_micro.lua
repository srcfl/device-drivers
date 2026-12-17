-- deye_micro: the register map, the site's sign, and what is left out.

dofile("drivers/tests/lua_harness/host_mock.lua")

local function inverter(changes)
    local regs = {
        [0] = 0x0400,
        -- "2210990001" in ASCII
        [3] = 0x3232, [4] = 0x3130, [5] = 0x3939, [6] = 0x3030, [7] = 0x3031,
        [16] = 8000, [17] = 0, [18] = 0x0201,
        [59] = 2,
        [63] = 0x8001, [64] = 1,      -- 98305, so 9830.5 kWh
        [73] = 2312, [76] = 24, [79] = 5001,
        [86] = 5543, [87] = 0,
        [90] = 3550,
        [109] = 334, [110] = 88, [111] = 329, [112] = 85,
    }
    for addr, value in pairs(changes or {}) do regs[addr] = value end
    return regs
end

local function start(regs)
    host.reset()
    dofile("drivers/lua/deye_micro.lua")
    host._modbus_registers = { holding = regs, input = {} }
    driver_init({})
end

local function pv()
    local list = host._emitted.pv
    return list and list[#list]
end

local function close(got, want, what)
    if type(got) ~= "number" or math.abs(got - want) > 1e-6 then
        error(what .. ": got " .. tostring(got) .. ", want " .. tostring(want))
    end
end

local function calls(name)
    local out = {}
    for _, call in ipairs(host._calls) do
        if (call.name or call[1]) == name then out[#out + 1] = call end
    end
    return out
end

start(inverter())
driver_poll()
local got = pv() or error("no pv emit")
close(got.w, -554.3, "generation is negative")
close(got.lifetime_wh, 9830500, "lifetime energy joins its two words, low first")
close(got.l1_v, 231.2, "grid voltage")
close(got.l1_a, 2.4, "AC current")
close(got.hz, 50.01, "frequency")
close(got.temp_c, 25.5, "temperature")
close(got.mppt1_v, 33.4, "input 1 voltage")
close(got.mppt2_a, 8.5, "input 2 current")
if got.mppt3_v ~= nil then error("an input the model lacks was reported") end

-- State 4 comes from inverters that deliver power: it is no fault.
start(inverter({ [59] = 4 }))
driver_poll()
if not pv() or pv().status ~= 4 then error("state 4 was not passed on") end
for _, call in ipairs(calls("set_device_fault")) do
    error("a working inverter was called faulty")
end

-- The inverter sleeps: nothing is reported, and it is read again at dawn.
start(inverter())
driver_poll()
local before = #host._emitted.pv
host._modbus_read_error = "timeout"
for _ = 1, 20 do driver_poll() end
if #host._emitted.pv ~= before then error("a reading was made up") end
host._modbus_read_error = nil
driver_poll()
if #host._emitted.pv ~= before + 1 then error("not read again after the night") end

-- Started at night, it is identified at dawn.
start(inverter())
host._modbus_read_error = "timeout"
driver_poll()
if pv() then error("reported before it was identified") end
host._modbus_read_error = nil
driver_poll()
if not pv() then error("not identified once it answered") end

-- A Deye hybrid means other things by these registers.
start(inverter({ [0] = 0x0005 }))
for _ = 1, 3 do driver_poll() end
if pv() then error("a hybrid was read as a microinverter") end

-- Part of the block is no reading.
start(inverter())
host._modbus_read_short_counts[59] = 20
driver_poll()
if pv() then error("half an answer was reported") end

if driver_command("pv", 0, {}) ~= false then error("a command was taken") end
print("OK")
