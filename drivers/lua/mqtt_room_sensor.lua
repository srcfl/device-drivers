-- Generic MQTT room temperature sensor — read-only telemetry for FTW's
-- thermal twin and house model (heattwin).
--
-- Supports both plain numeric payloads (e.g. "21.4" from ESPHome or Home
-- Assistant) and JSON object payloads (e.g. {"temperature": 21.4, "humidity": 45}
-- from Zigbee2MQTT or Shelly). One room per driver instance.
--
-- Emits: metrics only, via host.emit_metric.
--   room_temp_c   room temperature in °C
--   humidity_pct  relative humidity in % (when present)
--
-- Config example (config.yaml):
--   drivers:
--     - name: living_room
--       lua: drivers/mqtt_room_sensor.lua
--       config:
--         topic: "zigbee2mqtt/living_room_sensor"
--         # temp_key: "temperature"     # JSON key (default: temperature)
--         # humidity_key: "humidity"    # optional JSON key (default: humidity)
--         # humidity_topic: ""          # optional separate topic for plain humidity
--         # stale_after_s: 1800         # drop cached value if silent (default 1800 s)
--       capabilities:
--         mqtt:
--           broker: "tcp://192.168.1.10:1883"
--           topics: ["zigbee2mqtt/living_room_sensor"]

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "mqtt_room_sensor",
  name         = "Generic MQTT Room Sensor",
  manufacturer = "Generic",
  version      = "0.1.0",
  protocols    = { "mqtt" },
  capabilities = { "heatpump" },
  description  = "Read-only room temperature (and optional humidity) over MQTT, supporting plain numeric payloads and JSON objects (Zigbee2MQTT, ESPHome, Home Assistant). One room per instance.",
  authors      = { "hannesb90" },
  read_only    = true,
  controls     = {},
  sensors      = {
    { metric = "room_temp_c", asset = "space_heat" },
  },
}

PROTOCOL = "mqtt"

local MIN_TEMP_C = -40
local MAX_TEMP_C = 85

local topic          = ""
local humidity_topic = ""
local temp_key       = "temperature"
local humidity_key   = "humidity"
local stale_after_ms = 1800 * 1000

local room_temp_c  = nil
local humidity_pct = nil
local last_temp_ts = 0
local last_hum_ts  = 0

local function finite(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function valid_temp(v)
    return finite(v) and v >= MIN_TEMP_C and v <= MAX_TEMP_C
end

local function valid_humidity(v)
    return finite(v) and v >= 0 and v <= 100
end

local function extract_number(payload, key)
    if type(payload) ~= "string" then return nil end
    local num = tonumber(payload)
    if num ~= nil then
        return num, nil
    end
    local ok, data = pcall(host.json_decode, payload)
    if not ok or type(data) ~= "table" then
        return nil, nil
    end
    return tonumber(data[key]), data
end

function driver_init(config)
    config = config or {}
    host.set_make("Generic")
    topic          = type(config.topic) == "string" and config.topic or ""
    humidity_topic = type(config.humidity_topic) == "string" and config.humidity_topic or ""
    temp_key       = type(config.temp_key) == "string" and config.temp_key ~= "" and config.temp_key or "temperature"
    humidity_key   = type(config.humidity_key) == "string" and config.humidity_key ~= "" and config.humidity_key or "humidity"
    local stale_s  = tonumber(config.stale_after_s)
    if stale_s ~= nil and stale_s > 0 then
        stale_after_ms = stale_s * 1000
    else
        stale_after_ms = 1800 * 1000
    end
    room_temp_c  = nil
    humidity_pct = nil
    last_temp_ts = 0
    last_hum_ts  = 0
    if topic == "" then
        host.log("warn", "mqtt_room_sensor: config.topic is empty")
    else
        host.mqtt_subscribe(topic)
    end
    if humidity_topic ~= "" then
        host.mqtt_subscribe(humidity_topic)
    end
end

function driver_poll()
    local now = host.millis()
    local messages = host.mqtt_messages()
    if messages then
        for _, msg in ipairs(messages) do
            if topic ~= "" and msg.topic == topic then
                local t, obj = extract_number(msg.payload, temp_key)
                if valid_temp(t) then
                    room_temp_c  = t
                    last_temp_ts = now
                end
                if type(obj) == "table" and humidity_key ~= "" then
                    local h = tonumber(obj[humidity_key])
                    if valid_humidity(h) then
                        humidity_pct = h
                        last_hum_ts  = now
                    end
                end
            elseif humidity_topic ~= "" and msg.topic == humidity_topic then
                local h = tonumber(msg.payload)
                if valid_humidity(h) then
                    humidity_pct = h
                    last_hum_ts  = now
                end
            end
        end
    end

    if last_temp_ts > 0 and (now - last_temp_ts) > stale_after_ms then
        room_temp_c  = nil
        last_temp_ts = 0
    end
    if last_hum_ts > 0 and (now - last_hum_ts) > stale_after_ms then
        humidity_pct = nil
        last_hum_ts  = 0
    end

    if room_temp_c  ~= nil then host.emit_metric("room_temp_c",  room_temp_c,  "°C") end
    if humidity_pct ~= nil then host.emit_metric("humidity_pct", humidity_pct, "%")  end

    return 15000
end

function driver_command(_action, _power_w, _cmd)
    return false
end

function driver_default_mode()
end

function driver_cleanup()
    room_temp_c  = nil
    humidity_pct = nil
    last_temp_ts = 0
    last_hum_ts  = 0
end
