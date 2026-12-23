-- Hoymiles via OpenDTU MQTT Driver (community, untested)
-- Emits: PV
-- MQTT protocol
-- OpenDTU has no grid meter. The inverters' AC output is PV, so this driver
-- sends no meter.
--
-- Subscribes to: solar/#
-- Topics:
--   solar/+/status/AC/Power       (W)
--   solar/+/status/AC/Voltage     (V)
--   solar/+/status/AC/Frequency   (Hz)
--   solar/+/status/DC/0/Voltage   (V, MPPT 1)
--   solar/+/status/DC/0/Current   (A, MPPT 1)
--   solar/+/status/INV/YieldTotal (kWh)
--
-- Sign convention:
--   PV W: negative (generation), following Sourceful convention

PROTOCOL = "mqtt"

-- Last value of each topic; nil until one has arrived.
local dc0_voltage = nil
local dc0_current = nil
local yield_total_kwh = nil

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

-- Match a topic against a pattern, extracting the inverter ID.
-- Returns true and the inverter ID on match, false otherwise.
-- Pattern format uses * for the wildcard segment.
local function topic_ends_with(topic, suffix)
    -- Check if topic ends with the given suffix after "solar/<id>/"
    local prefix = "solar/"
    if string.sub(topic, 1, #prefix) ~= prefix then
        return false
    end
    local rest = string.sub(topic, #prefix + 1)
    -- Find the first / to skip the inverter ID
    local slash_pos = string.find(rest, "/")
    if not slash_pos then return false end
    local after_id = string.sub(rest, slash_pos)
    return after_id == suffix
end

----------------------------------------------------------------------------
-- Driver interface
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Hoymiles")

    host.mqtt_subscribe("solar/#")
end

function driver_poll()
    local messages = host.mqtt_messages()
    if not messages or #messages == 0 then return 2000 end

    local ac_power, ac_voltage, ac_frequency = nil, nil, nil

    for _, msg in ipairs(messages) do
        local topic = msg.topic
        local val = tonumber(msg.payload)

        if topic_ends_with(topic, "/status/AC/Power") then
            ac_power = val
        elseif topic_ends_with(topic, "/status/AC/Voltage") then
            ac_voltage = val
        elseif topic_ends_with(topic, "/status/AC/Frequency") then
            ac_frequency = val
        elseif topic_ends_with(topic, "/status/DC/0/Voltage") then
            dc0_voltage = val
        elseif topic_ends_with(topic, "/status/DC/0/Current") then
            dc0_current = val
        elseif topic_ends_with(topic, "/status/INV/YieldTotal") then
            yield_total_kwh = val
        end
    end

    -- Voltage and frequency may arrive in another poll than the power.
    if ac_frequency then host.emit_metric("grid_hz", ac_frequency, "Hz") end
    if ac_voltage then host.emit_metric("inverter_ac_v", ac_voltage, "V") end

    -- Only a power reading from this poll makes a PV reading.
    if not ac_power then return 2000 end

    -- Negate power: PV generation is negative by convention
    host.emit("pv", {
        W                   = -ac_power,
        mppt1_v             = dc0_voltage,
        mppt1_a             = dc0_current,
        total_generation_Wh = yield_total_kwh and yield_total_kwh * 1000,
    })
    return 2000
end

function driver_cleanup()
    dc0_voltage = nil
    dc0_current = nil
    yield_total_kwh = nil
end
