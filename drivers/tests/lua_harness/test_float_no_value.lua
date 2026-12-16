-- A float register that holds no value is left out, on 32-bit and on 64-bit
-- Lua numbers. Run with the driver id as arg[1].
--
-- NaN and infinity are the usual markers. float32's largest value, 3.4e38, is
-- the one a check after scaling misses: times 1000 it is infinity only where
-- Lua numbers are 32-bit floats, as in ./lua55. FTW's are 64-bit, and there
-- the meter read 3.4e41 W. The values are synthetic, not a capture.

local id = arg[1]

dofile("drivers/tests/lua_harness/host_mock.lua")

-- The mock has these and FTW Core's Lua host (go/internal/drivers/lua.go) does
-- not. A driver that calls one passes against the mock and fails on a box, so
-- the driver here sees the host without them.
local NOT_IN_FTW = {
    decode_f32 = true, decode_f32_be = true, decode_i32 = true,
    decode_u16 = true, decode_u32 = true, decode_u64 = true,
    encode_f32 = true, scale = true, serial_available = true,
}
local ftw_host = setmetatable({}, { __index = function(_, name)
    if NOT_IN_FTW[name] then return nil end
    return host[name]
end })

-- Where each driver reads its floats, high word first: the power that the
-- reading stands on, and the counters it scales from kWh to Wh.
local KWH = { total_import_Wh = 1000, total_export_Wh = 1000 }
local DEVICES = {
    acuvim = {
        kind = "holding", stream = "meter", power = 0x4022,
        others = { [0x4000] = "Hz", [0x4002] = "L1_V", [0x4012] = "L1_A", [0x401C] = "L1_W" },
    },
    carlo_gavazzi = {
        kind = "holding", stream = "meter", power = 40, scale = KWH,
        others = { [0] = "L1_V", [6] = "L1_A", [46] = "Hz",
                   [52] = "total_import_Wh", [78] = "total_export_Wh" },
    },
    chint = {
        kind = "holding", stream = "meter", power = 8196, scale = KWH,
        others = { [8192] = "L1_V", [8198] = "L1_A", [8206] = "Hz",
                   [16384] = "total_import_Wh", [16394] = "total_export_Wh" },
    },
    circutor = {
        kind = "holding", stream = "meter", power = 18, scale = KWH,
        others = { [0] = "L1_V", [6] = "L1_A", [36] = "Hz",
                   [40] = "total_import_Wh", [42] = "total_export_Wh" },
    },
    etrel = {
        kind = "input", stream = "ev", power = 26, power_field = "w",
        keeps_reading_without_power = true,
        scale = { w = 1000, session_wh = 1000 },
        others = { [4] = "max_a", [8] = "l1_v", [14] = "l1_a", [30] = "session_wh" },
    },
    sdm630 = {
        kind = "input", stream = "meter", power = 0x34, scale = KWH,
        others = { [0x00] = "L1_V", [0x06] = "L1_A", [0x0C] = "L1_W", [0x46] = "Hz",
                   [0x48] = "total_import_Wh", [0x4A] = "total_export_Wh" },
    },
}

local device = DEVICES[id] or error("no such device here: " .. tostring(id))
local registers = host._modbus_registers[device.kind]

local NO_VALUE = {
    { "NaN",                       0x7FC0, 0x0000 },
    { "negative NaN",              0xFFFF, 0xFFFF },
    { "infinity",                  0x7F80, 0x0000 },
    { "negative infinity",         0xFF80, 0x0000 },
    { "the largest float",         0x7F7F, 0xFFFF },
    { "the largest float, negative", 0xFF7F, 0xFFFF },
}

local function set(address, value)
    registers[address], registers[address + 1] =
        string.unpack(">I2I2", string.pack(">f", value))
end

-- One poll of a fresh driver: every float reads 5 but the one given.
local function poll(address, hi, lo)
    host.reset()
    registers = host._modbus_registers[device.kind]
    set(device.power, 5)
    for other in pairs(device.others) do set(other, 5) end
    if address then registers[address], registers[address + 1] = hi, lo end
    local driver = setmetatable({ host = ftw_host }, { __index = _G })
    assert(loadfile("drivers/lua/" .. id .. ".lua", "t", driver))()
    driver.driver_init({})
    driver.driver_poll()
    local list = host._emitted[device.stream]
    return list and list[1]
end

local function check(condition, text)
    if not condition then error(id .. ": " .. text, 0) end
end

local power_field = device.power_field or "W"
local scale = device.scale or {}

local healthy = poll()
check(healthy, "sent nothing from a healthy device")
check(healthy[power_field] == 5 * (scale[power_field] or 1),
    power_field .. " = " .. tostring(healthy[power_field]))
for _, field in pairs(device.others) do
    check(healthy[field] == 5 * (scale[field] or 1),
        field .. " = " .. tostring(healthy[field]))
end

for _, case in ipairs(NO_VALUE) do
    local name, hi, lo = case[1], case[2], case[3]

    -- Without its power a meter has no reading, rather than one of 0 W.
    local reading = poll(device.power, hi, lo)
    if device.keeps_reading_without_power then
        check(reading, name .. " as power: sent nothing")
        check(reading[power_field] == nil,
            name .. " as power: " .. power_field .. " = " .. tostring(reading[power_field]))
    else
        check(reading == nil, name .. " as power: sent a reading of "
            .. tostring(reading and reading[power_field]) .. " W")
    end

    for address, field in pairs(device.others) do
        reading = poll(address, hi, lo)
        check(reading, name .. " as " .. field .. ": sent nothing")
        check(reading[field] == nil,
            name .. " as " .. field .. ": sent " .. tostring(reading[field]))
        check(reading[power_field] == healthy[power_field],
            name .. " as " .. field .. ": power changed")
    end
end

-- 0 is a reading, and so is a counter of a billion.
local zero = poll(device.power, 0, 0)
check(zero and zero[power_field] == 0, "0 W was not sent as 0")
for address, field in pairs(device.others) do
    local hi, lo = string.unpack(">I2I2", string.pack(">f", 1e9))
    local reading = poll(address, hi, lo)
    check(reading and reading[field], "left out 1e9 as " .. field)
end
