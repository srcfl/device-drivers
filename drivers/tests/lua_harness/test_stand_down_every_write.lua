-- A stand-down made of several independent writes tries them all. If one is
-- refused the others still go out, and the answer is false.
--
-- Usage: lua55 test_stand_down_every_write.lua <driver id>
dofile("drivers/tests/lua_harness/host_mock.lua")

local id = assert(arg[1], "usage: test_stand_down_every_write.lua <driver id>")

local STAND_DOWNS = {
    default_mode = function() return driver_default_mode() end,
    deinit       = function() return driver_command("deinit", 0, {}) end,
}

local function boot()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    DRIVER = nil
    dofile("drivers/lua/" .. id .. ".lua")
    host._modbus_registers.holding[20] = { 50000, 0 }   -- deye-svk rated power
    host._modbus_registers.input[30069] = 5800          -- sigenergy rated power
    host._modbus_registers.input[30071] = 6400
    pcall(driver_init, {})
    driver_command("init", 0, {})
    host._calls = {}
end

-- The registers written so far, in order.
local function written()
    local out = {}
    for _, c in ipairs(host._calls) do
        if c.func:match("^modbus_write") then out[#out + 1] = c.args[1] end
    end
    return out
end

-- Refuse one register and take the rest.
local function refuse(register)
    for _, name in ipairs({ "modbus_write", "modbus_write_multiple" }) do
        local real = host[name]
        host[name] = function(addr, value)
            if addr ~= register then return real(addr, value) end
            host._modbus_write_error = "modbus exception function=0x06 code=0x04"
            local err = real(addr, value)
            host._modbus_write_error = nil
            return err
        end
    end
    host.write, host.modbus_write_multi = host.modbus_write, host.modbus_write_multiple
    host.write_registers = host.modbus_write_multiple
end

for name, stand_down in pairs(STAND_DOWNS) do
    boot()
    assert(stand_down() == true, id .. " " .. name .. ": did not hold")
    local all = written()
    assert(#all > 1, id .. ": one write, nothing to check")
    for _, register in ipairs(all) do
        boot()
        local plain = { host.modbus_write, host.modbus_write_multiple, host.write, host.modbus_write_multi, host.write_registers }
        refuse(register)
        local held = stand_down()
        host.modbus_write, host.modbus_write_multiple, host.write, host.modbus_write_multi, host.write_registers =
            table.unpack(plain)
        assert(held == false, id .. " " .. name .. ": reported held with " .. register .. " refused")
        local seen = {}
        for _, addr in ipairs(written()) do seen[addr] = true end
        for _, addr in ipairs(all) do
            assert(seen[addr], id .. " " .. name .. ": " .. addr .. " was not tried after " .. register .. " was refused")
        end
    end
end

print(id .. " tries every stand-down write")
