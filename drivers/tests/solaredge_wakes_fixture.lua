-- Registers for drivers/lua/solaredge.lua, for
-- lua_harness/test_wakes_after_silence.lua. Without it every register reads
-- 100, which is no scale factor and no meter, so the driver sends nothing.
local regs = {}
for addr = 0, 65535 do regs[addr] = 100 end
regs[40000] = 0x5375
regs[40001] = 0x6e53
regs[40188] = 203   -- a three-phase meter
for _, addr in ipairs({ 40084, 40086, 40095, 40106, 40123, 40124,
                        40194, 40203, 40210, 40242 }) do
    regs[addr] = 0
end
host._modbus_registers.holding = regs
host._modbus_registers.input = regs
