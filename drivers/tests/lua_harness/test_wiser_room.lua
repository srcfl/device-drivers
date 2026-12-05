-- wiser_room: decode one room of the hub's /data/domain/ answer.
--
-- The shape follows what one Wiser Hub R gen 2 (WT704R1B30S4, firmware
-- 4.50.4) returned with a Renova CFMT floor thermostat in a room, with
-- identifiers replaced and unrelated sections removed. Single fields are
-- then changed to cover an offline thermostat, a floor limit and a sensor
-- error.
--
-- Usage: lua55 test_wiser_room.lua

local script_dir = arg[0]:match("(.*/)") or "./"
dofile(script_dir .. "host_mock.lua")

local ROOT = script_dir .. "../../../"
local URL = "https://hub.test/data/domain/"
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

local function hub(o)
    o = o or {}
    return ([[{
 "Device": [
  {"id": 0, "ProductType": "Controller", "ModelIdentifier": "WT704R1B30S4",
   "DisplayedSignalStrength": "VeryGood", "UUID": "HUB-UUID"},
  {"id": 5, "ProductType": "UnderFloorHeating", "RoomId": 7,
   "DisplayedSignalStrength": "%s"},
  {"id": 6, "ProductType": "UnderFloorHeating", "RoomId": 8,
   "DisplayedSignalStrength": "Good"}
 ],
 "Room": [
  {"id": 7, "CalculatedTemperature": %d, "CurrentSetPoint": %d,
   "PercentageDemand": %d, "ControlOutputState": "%s",
   "InputTemperatureType": "%s"},
  {"id": 8, "CalculatedTemperature": 190, "CurrentSetPoint": 200,
   "PercentageDemand": 0, "ControlOutputState": "Off",
   "InputTemperatureType": "Air"}
 ],
 "HeatingActuator": [
  {"id": 1, "DeviceId": 6, "FloorTemperatureSensor":
    {"MeasuredTemperature": 210, "Status": "Normal_Operation"}},
  {"id": 2, "DeviceId": 5, "LocalTemperatureSourceSelect": "%s",
   "FloorTemperatureSensor":
    {"MeasuredTemperature": %d, "Status": "%s"}}
 ]
}]]):format(o.signal or "Good", o.temp or 215, o.setpoint or 240,
        o.demand or 50, o.output or "On", o.input or "Air",
        o.source or "Internal", o.floor or 254, o.floor_status or "Normal_Operation")
end

local function run(body, config)
    host.reset()
    host._http_responses[URL] = body
    dofile(ROOT .. "drivers/lua/wiser_room.lua")
    driver_init(config or { host = "hub.test", secret = "s", room = 7, power_w = 600 })
    return driver_poll()
end

-- A heating room on air control, with its floor sensor.
local interval = run(hub())
if interval ~= 60000 then fail("poll interval " .. tostring(interval)) end
expect("room_temp_c", 21.5, "°C")
expect("floor_temp_c", 25.4, "°C")
expect("setpoint_c", 24.0, "°C")
expect("demand_pct", 50, "%")
expect("hp_power_w", 300, "W")
expect("output_limited", 0)
expect("relay_on", 1)
expect("regulates_floor", 0)
expect("wiser_poll_ok", 1)

-- Floor control, set on the room or on the thermostat.
run(hub({ input = "Floor" }))
expect("regulates_floor", 1)
run(hub({ source = "External" }))
expect("regulates_floor", 1)

-- The floor limit holds the output off: no heat, whatever demand says.
run(hub({ demand = 100, floor_status = "Output_Thermal_Limit" }))
expect("floor_temp_c", 25.4, "°C")
expect("output_limited", 1)
expect("hp_power_w", 0, "W")

-- Without power_w no heat input is estimated.
run(hub(), { host = "hub.test", secret = "s", room = 7 })
absent("hp_power_w")
expect("demand_pct", 50, "%")

-- A floor sensor error and a room switched off give no reading.
run(hub({ floor = 2000, setpoint = -200 }))
absent("floor_temp_c")
absent("setpoint_c")
expect("room_temp_c", 21.5, "°C")

-- An offline thermostat: the hub would serve its last value, so nothing.
run(hub({ signal = "NoSignal" }))
absent("room_temp_c")
absent("floor_temp_c")
absent("hp_power_w")
expect("wiser_poll_ok", 1)

-- The other room's thermostat is not this room's.
run(hub(), { host = "hub.test", secret = "s", room = 8, power_w = 600 })
expect("room_temp_c", 19.0, "°C")
expect("floor_temp_c", 21.0, "°C")
expect("hp_power_w", 0, "W")

-- A room the hub does not have, and a hub that does not answer.
run(hub(), { host = "hub.test", secret = "s", room = 3 })
expect("wiser_poll_ok", 0)
absent("room_temp_c")
run(nil)
expect("wiser_poll_ok", 0)

if failed > 0 then
    print("FAILED " .. failed)
    os.exit(1)
end
print("PASS")
