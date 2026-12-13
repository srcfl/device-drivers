-- SAJ eManager with three inverters behind it, for
-- lua_harness/test_wakes_after_silence.lua. Without it every register reads
-- 100, DeviceNum 100 is not a device count, and the driver reads no serial.
local holding = {}

local function ascii(text, words, into)
    for i = 1, words do
        local hi = text:byte(2 * i - 1) or 0
        local lo = text:byte(2 * i) or 0
        into[#into + 1] = hi * 256 + lo
    end
end

-- 0x4A00 DeviceNum, then 12 words per inverter from 0x4A01.
holding[0x4A00] = { 3 }
local slots = {}
for i = 1, 3 do
    ascii(string.format("CHS2WAKE%010d", i), 10, slots)
    slots[#slots + 1] = i  -- Modbus unit id
    slots[#slots + 1] = 0  -- reserved
end
holding[0x4A01] = slots

-- 0x848A summary: mode 2, rated 150 kW, PV 12 kW, battery 3 kW discharge,
-- SoC 50.00 %, grid 0.8 kW import, capacity 200.
holding[0x848A] = {
    2, 2, 18928, 0, 0, 0, 12000, 0, 3000, 0, 9000,
    5000, 0, 800, 0, 0, 0, 200, 0, 146,
}

-- 0x849E phases R, S, T: V x0.1, A x0.1, Hz x0.01, W int32, S, PF.
local phases = {}
for _ = 1, 3 do
    for _, word in ipairs({ 2304, 35, 5002, 0, 266, 0, 0, 1000 }) do
        phases[#phases + 1] = word
    end
end
holding[0x849E] = phases

-- 0x8500 energy pairs, 0.01 kWh. Pair 3 PV, 7 charge, 11 discharge.
local energy = {}
for i = 1, 80 do energy[i] = 0 end
energy[8] = 50000
energy[16] = 20000
energy[24] = 10000
holding[0x8500] = energy

host._modbus_registers.holding = holding
