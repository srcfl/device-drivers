-- Grid state on the inverter stream, for konja-261-svk.
--
-- Usage: lua55 test_grid_state_konja.lua <driver-path>
--
-- PCS 8063 (FC04, protocol V1.16) is the PCS's operating state: 4 is
-- grid-connected operation and 3 off-grid. Every other state leaves
-- grid_state out, and so does a PCS block that did not answer.
local driver_path = arg[1]
assert(driver_path, "usage: test_grid_state_konja.lua <driver-path>")

dofile("drivers/tests/lua_harness/host_mock.lua")
host.set_warmup_s = function() end

local function set_s16(addr, v)
    if v < 0 then v = v + 65536 end
    host._modbus_registers.input[addr] = v
end

local function fresh(pcs_state)
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    local reg = host._modbus_registers.input
    for i = 0, 15 do reg[8064 + i] = 0x4B4F end   -- PCS SN
    set_s16(8047, -30)          -- AC -3.0 kW
    set_s16(8056, -31)          -- DC -3.1 kW
    set_s16(8054, 8000)         -- 800.0 V
    reg[8063] = pcs_state
    reg[2727] = 550             -- SoC 55.0 %
    driver_init, driver_poll = nil, nil
    dofile(driver_path)
    assert(driver_init({ battery_capacity_wh = 261000 }) == true, "driver_init failed")
end

local function last_inverter()
    local e = host._emitted["inverter"]
    return e and e[#e]
end

local cases = {
    { state = 4, want = "on_grid" },
    { state = 3, want = "off_grid" },
    { state = 0, want = nil },   -- shutdown
    { state = 2, want = nil },   -- standby
    { state = 5, want = nil },   -- fault
}
for _, c in ipairs(cases) do
    fresh(c.state)
    driver_poll()
    local inv = last_inverter()
    assert(inv, "no inverter emit with PCS 8063 = " .. c.state)
    assert(inv.grid_state == c.want, string.format(
        "PCS 8063 = %d: grid_state %s, want %s", c.state, tostring(inv.grid_state), tostring(c.want)))
end

-- A PCS block that did not answer: no inverter emit, so no grid state,
-- never the previous poll's.
fresh(3)
driver_poll()
assert(last_inverter().grid_state == "off_grid")
host._emitted["inverter"] = nil
host._modbus_read_fail_addresses[8034] = "timeout"
driver_poll()
local inv = last_inverter()
assert(inv == nil or inv.grid_state == nil, "grid state replayed after a failed PCS read")

print("ok")
