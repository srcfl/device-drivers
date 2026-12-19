-- mitsubishi_ln35: decode the CN105 Modbus TCP bridge register map.
--
-- Usage: lua55 test_mitsubishi_ln35.lua

local script_dir = arg[0]:match("(.*/)") or "./"
dofile(script_dir .. "host_mock.lua")

local ROOT = script_dir .. "../../../"
local failed = 0

local function fail(msg)
    failed = failed + 1
    io.stderr:write("FAIL " .. msg .. "\n")
end

local function expect(name, value, unit)
    local m = host._metrics[name]
    if not m then return fail(name .. ": not emitted") end
    if type(m.value) ~= "number" or math.abs(m.value - value) > 0.001 then
        fail(name .. ": value " .. tostring(m.value) .. " want " .. tostring(value))
    end
    if unit and m.unit ~= unit then
        fail(name .. ": unit " .. tostring(m.unit) .. " want " .. unit)
    end
end

local function absent(name)
    if host._metrics[name] ~= nil then
        fail(name .. ": emitted " .. tostring(host._metrics[name].value) .. ", want absent")
    end
end

local function load_bridge(input, holding, config)
    host.reset()
    local inp = host._modbus_registers.input
    local hr = host._modbus_registers.holding
    -- Connected, heating, 21.5 °C room, 21.0 °C setpoint, compressor 42 Hz.
    local defaults_in = { 1, 215, 1, 42, 1, 1, 210, 0, 0, 3, 2, 0 }
    local defaults_hr = { 1, 1, 210, 0, 0, 3, 0 }
    for i, v in ipairs(defaults_in) do inp[i - 1] = v end
    for i, v in ipairs(defaults_hr) do hr[i - 1] = v end
    for addr, v in pairs(input or {}) do inp[addr] = v end
    for addr, v in pairs(holding or {}) do hr[addr] = v end
    dofile(ROOT .. "drivers/lua/mitsubishi_ln35.lua")
    driver_init(config or {})
    return driver_poll()
end

local interval = load_bridge()
if interval ~= 5000 then fail("poll interval " .. tostring(interval)) end
if host._make ~= "Mitsubishi Electric" then fail("make " .. tostring(host._make)) end
if host._model ~= "MSZ-LN35" then fail("model " .. tostring(host._model)) end
expect("hp_indoor_temp_c", 21.5, "°C")
expect("hp_target_temp_c", 21.0, "°C")
expect("hp_operating", 1)
expect("hp_compressor_frequency_current", 42, "Hz")
expect("hp_active_power", 1)
expect("hp_active_mode", 1)
expect("hp_comm_status", 1)
expect("hp_poll_age_s", 2, "s")
expect("hp_poll_ok", 1)
expect("hp_setpoint_set_c", 21.0, "°C")
absent("hp_power_w")
absent("hp_remote_temp_c")

-- Negative room temperature, remote override, owner rated_w.
load_bridge({ [1] = -50 }, { [6] = 198 }, { rated_w = 850 })
expect("hp_indoor_temp_c", -5.0, "°C")
expect("hp_remote_temp_c", 19.8, "°C")
expect("hp_power_w", 850, "W")

load_bridge({ [4] = 0 }, nil, { rated_w = 850 })
expect("hp_power_w", 0, "W")

-- Disconnected: keep bridge diagnostics, drop last sample.
load_bridge({ [0] = 0 })
expect("hp_comm_status", 0)
expect("hp_poll_ok", 0)
absent("hp_indoor_temp_c")
absent("hp_target_temp_c")
absent("hp_operating")
if not host._faulted then fail("disconnected bridge should set a device fault") end

-- Stale CN105 sample.
load_bridge({ [0] = 2, [10] = 90 })
expect("hp_comm_status", 2)
expect("hp_poll_ok", 0)
absent("hp_indoor_temp_c")

load_bridge({ [10] = 61 })
expect("hp_poll_ok", 0)
absent("hp_indoor_temp_c")

-- Failed input block: no fabricated temperatures.
host.reset()
host._modbus_read_fail_addresses[0] = "timeout"
dofile(ROOT .. "drivers/lua/mitsubishi_ln35.lua")
driver_init({})
driver_poll()
expect("hp_poll_ok", 0)
absent("hp_indoor_temp_c")
absent("hp_power_w")

-- Control writes holding registers and refuses out-of-range values.
load_bridge()
if not driver_command("heatpump", 0, { power = 0, mode = 3, setpoint_c = 22.5, fan = 5 }) then
    fail("heatpump command refused a valid write")
end
if host._modbus_registers.holding[0] ~= 0 then fail("power not written") end
if host._modbus_registers.holding[1] ~= 3 then fail("mode not written") end
if host._modbus_registers.holding[2] ~= 225 then fail("setpoint not written") end
if host._modbus_registers.holding[3] ~= 5 then fail("fan not written") end

if driver_command("heatpump", 0, { setpoint_c = 15.0 }) then
    fail("setpoint below 16.0 °C should be refused")
end
if driver_command("heatpump", 0, { mode = 4 }) then
    fail("unknown mode should be refused")
end
if driver_command("battery", 1000, {}) then
    fail("battery action should be refused")
end

if not driver_command("curtail", 0, {}) then fail("curtail failed") end
if host._modbus_registers.holding[0] ~= 0 then fail("curtail did not write power 0") end
if not driver_command("curtail_disable", 0, {}) then fail("curtail_disable failed") end
if host._modbus_registers.holding[0] ~= 1 then fail("curtail_disable did not restore owner power") end

-- Default mode restores the owner snapshot taken before the first write.
load_bridge()
driver_command("heatpump", 0, { power = 0, setpoint_c = 18.0 })
if host._modbus_registers.holding[0] ~= 0 then fail("pre-default power") end
if not driver_default_mode() then fail("default_mode restore failed") end
if host._modbus_registers.holding[0] ~= 1 then fail("default_mode did not restore power") end
if host._modbus_registers.holding[2] ~= 210 then fail("default_mode did not restore setpoint") end

-- A refused restore returns false.
load_bridge()
driver_command("heatpump", 0, { power = 0 })
host._modbus_write_error = "modbus exception"
if driver_default_mode() ~= false then fail("refused restore should return false") end

-- Never written: default mode writes nothing.
load_bridge()
local writes_before = host._modbus_write_attempts
if driver_default_mode() ~= true then fail("idle default_mode should hold") end
if host._modbus_write_attempts ~= writes_before then
    fail("idle default_mode wrote")
end

if failed > 0 then
    io.stderr:write(failed .. " check(s) failed\n")
    os.exit(1)
end
print("PASS")
