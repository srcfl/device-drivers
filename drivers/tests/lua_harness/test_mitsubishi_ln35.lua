-- mitsubishi_ln35: decode the CN105 Modbus TCP bridge input registers.
-- Read-only: commands are refused and nothing is written.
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

local function load_bridge(input, config)
    host.reset()
    local inp = host._modbus_registers.input
    -- Connected, heating, 21.5 °C room, 21.0 °C setpoint, compressor 42 Hz.
    local defaults_in = { 1, 215, 1, 42, 1, 1, 210, 0, 0, 3, 2, 0 }
    for i, v in ipairs(defaults_in) do inp[i - 1] = v end
    for addr, v in pairs(input or {}) do inp[addr] = v end
    dofile(ROOT .. "drivers/lua/mitsubishi_ln35.lua")
    driver_init(config or {})
    return driver_poll()
end

local interval = load_bridge()
if DRIVER.read_only ~= true then fail("DRIVER.read_only must be true") end
if interval ~= 5000 then fail("poll interval " .. tostring(interval)) end
if host._make ~= "Mitsubishi Electric" then fail("make " .. tostring(host._make)) end
if host._model ~= "MSZ-LN35" then fail("model " .. tostring(host._model)) end
expect("hp_indoor_temp_c", 21.5, "°C")
expect("hp_target_temp_c", 21.0, "°C")
expect("hp_operating", 1)
expect("hp_compressor_frequency_current", 42, "Hz")
expect("hp_active_power", 1)
expect("hp_active_mode", 1)
expect("hp_active_fan", 0)
expect("hp_active_vane", 0)
expect("hp_active_wide_vane", 3)
expect("hp_comm_status", 1)
expect("hp_poll_age_s", 2, "s")
expect("hp_error_count", 0)
expect("hp_poll_ok", 1)
absent("hp_power_w")
absent("hp_setpoint_set_c")
absent("hp_remote_temp_c")

-- The poll reads the input block only.
local saw_holding = false
local saw_input = false
for _, call in ipairs(host._calls) do
    if call.func == "modbus_read" then
        if call.args[3] == "holding" then saw_holding = true end
        if call.args[3] == "input" and call.args[1] == 0 and call.args[2] == 12 then
            saw_input = true
        end
    end
    if call.func == "modbus_write" or call.func == "modbus_write_multiple" then
        fail("poll wrote a register")
    end
end
if not saw_input then fail("poll did not read input 0..11") end
if saw_holding then fail("poll read holding registers") end

-- Negative room temperature and owner rated_w.
load_bridge({ [1] = -50 }, { rated_w = 850 })
expect("hp_indoor_temp_c", -5.0, "°C")
expect("hp_power_w", 850, "W")

load_bridge({ [4] = 0 }, { rated_w = 850 })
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

-- Read-only: every command is refused and nothing is written.
load_bridge()
local writes_before = host._modbus_write_attempts
if driver_command("heatpump", 0, { power = 0, mode = 3, setpoint_c = 22.5 }) then
    fail("heatpump command should be refused")
end
if driver_command("curtail", 0, {}) then
    fail("curtail should be refused")
end
if driver_command("battery", 1000, {}) then
    fail("battery action should be refused")
end
driver_default_mode()
driver_cleanup()
if host._modbus_write_attempts ~= writes_before then
    fail("read-only driver wrote a holding register")
end

if failed > 0 then
    io.stderr:write(failed .. " check(s) failed\n")
    os.exit(1)
end
print("PASS")
