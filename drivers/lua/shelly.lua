-- Shelly Gen2/Gen3/Gen4 Family HTTP Driver
-- Emits: Meter only
-- Supports all Shelly devices with energy metering via auto-detection:
--   EM component:  Pro 3EM, 3EM Gen3, 3EM-63W Gen3 (3-phase)
--   EM1 component: Pro EM-50, EM Gen3 (single-phase, 1-2 channels)
--   PM1 component: Mini PM Gen3, EM Mini Gen4 (power monitor, no relay)
--   Switch component: Plus 1PM/2PM, 1PM Gen3, 2PM Gen3, Pro 4PM,
--                     Plus Plug S, Plug S Gen3, 1PM Mini Gen3 (relay + metering)
--
-- All Gen2+ Shelly devices share a JSON-RPC 2.0 API over HTTP.
-- This driver auto-detects the device type via Shelly.GetDeviceInfo and polls
-- the appropriate status endpoint.
--
-- Sign convention: Shelly positive = consumption/import (matches Sourceful meter convention)

PROTOCOL = "http"

-- Module state
local base_url = nil
local device_type = nil    -- "em", "em1", "pm1", "switch"
local channel_count = 0
local silence_logged = false

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

-- HTTP GET + JSON decode with error handling
local function http_get_json(path)
    local ok, body = pcall(host.http_get, base_url .. path)
    if not ok or not body then return nil end
    local ok2, data = pcall(host.json_decode, body)
    if not ok2 or not data then return nil end
    return data
end

-- Map Shelly app name (from GetDeviceInfo.app) to device type and channel count.
-- This covers Gen2, Gen3, and Gen4 models with energy metering.
-- Unrecognized models fall back to endpoint probing.
local app_map = {
    -- 3-phase energy meters (EM component)
    Pro3EM     = { type = "em", channels = 1 },
    ["3EMG3"]  = { type = "em", channels = 1 },  -- 3EM Gen3
    S3EMG3     = { type = "em", channels = 1 },  -- 3EM Gen3 (alt)
    ["3EM63G3"]= { type = "em", channels = 1 },  -- 3EM-63W Gen3

    -- Single-phase energy meters (EM1 component)
    ProEM      = { type = "em1", channels = 2 },  -- Pro EM-50 (2-channel)
    EMG3       = { type = "em1", channels = 1 },   -- EM Gen3

    -- Power monitors (PM1 component, no relay)
    MiniPMG3   = { type = "pm1", channels = 1 },  -- Mini PM Gen3 (confirmed)
    EMMiniG4   = { type = "pm1", channels = 1 },  -- EM Mini Gen4

    -- Switches with power metering (Switch component)
    Plus1PM    = { type = "switch", channels = 1 },
    Plus2PM    = { type = "switch", channels = 2 },
    Pro4PM     = { type = "switch", channels = 4 },
    PlusPlugS  = { type = "switch", channels = 1 },
    ["1PMG3"]  = { type = "switch", channels = 1 },  -- 1PM Gen3
    S1PMG3     = { type = "switch", channels = 1 },  -- 1PM Gen3 (alt)
    ["2PMG3"]  = { type = "switch", channels = 2 },  -- 2PM Gen3
    S2PMG3     = { type = "switch", channels = 2 },  -- 2PM Gen3 (alt)
    PlugSG3    = { type = "switch", channels = 1 },  -- Plug S Gen3
    Mini1PMG3  = { type = "switch", channels = 1 },  -- 1PM Mini Gen3
    ["1MiniG3"]= { type = "switch", channels = 1 },  -- 1 Mini Gen3
    ["1PMG4"]  = { type = "switch", channels = 1 },  -- 1PM Gen4
    ["2PMG4"]  = { type = "switch", channels = 2 },  -- 2PM Gen4
}

-- Try to detect device type by probing status endpoints
local function detect_by_probing()
    local em = http_get_json("/rpc/EM.GetStatus?id=0")
    if em then return "em", 1 end

    local em1 = http_get_json("/rpc/EM1.GetStatus?id=0")
    if em1 then
        local em1_ch2 = http_get_json("/rpc/EM1.GetStatus?id=1")
        return "em1", em1_ch2 and 2 or 1
    end

    local pm1 = http_get_json("/rpc/PM1.GetStatus?id=0")
    if pm1 then
        local pm1_ch2 = http_get_json("/rpc/PM1.GetStatus?id=1")
        return "pm1", pm1_ch2 and 2 or 1
    end

    local sw = http_get_json("/rpc/Switch.GetStatus?id=0")
    if sw then
        local count = 1
        for i = 1, 3 do
            local ch = http_get_json("/rpc/Switch.GetStatus?id=" .. i)
            if ch then count = count + 1 else break end
        end
        return "switch", count
    end

    return nil, 0
end

-- An energy counter's total in Wh, or nil when the reply has none: Core
-- takes a counter sent as 0 for a real one.
local function counter(energy)
    if type(energy) ~= "table" then return nil end
    return energy.total
end

-- A sum of counters, nil once any part is missing.
local function add(total, value)
    if total == nil or type(value) ~= "number" then return nil end
    return total + value
end

----------------------------------------------------------------------------
-- EM polling (Pro 3EM -- 3-phase)
----------------------------------------------------------------------------

local function poll_em()
    local data = http_get_json("/rpc/EM.GetStatus?id=0")
    if not data or data.a_act_power == nil or data.b_act_power == nil or data.c_act_power == nil then
        return nil
    end

    local meter = {}

    -- Per-phase power, voltage, current
    meter.l1_w = data.a_act_power
    meter.l2_w = data.b_act_power
    meter.l3_w = data.c_act_power
    meter.w    = meter.l1_w + meter.l2_w + meter.l3_w

    meter.l1_v = data.a_voltage
    meter.l2_v = data.b_voltage
    meter.l3_v = data.c_voltage

    meter.l1_a = data.a_current
    meter.l2_a = data.b_current
    meter.l3_a = data.c_current

    meter.hz = data.a_freq

    -- Energy counters (Wh natively)
    meter.import_wh = add(add(counter(data.a_aenergy),
        counter(data.b_aenergy)), counter(data.c_aenergy))
    meter.export_wh = add(add(counter(data.a_ret_aenergy),
        counter(data.b_ret_aenergy)), counter(data.c_ret_aenergy))

    return meter
end

----------------------------------------------------------------------------
-- Per-channel polling: EM1 (Pro EM-50, EM Gen3), PM1 (Mini PM Gen3) and
-- Switch (Plus 1PM/2PM, Pro 4PM, Plus Plug S). Channel 0 is L1, 1 is L2 and
-- 2 is L3; a fourth channel counts only in the total.
----------------------------------------------------------------------------

local function poll_channels(component, power_field)
    local meter = {}
    local total_w = 0
    local total_import = 0
    local total_export = 0

    for i = 0, channel_count - 1 do
        local data = http_get_json("/rpc/" .. component .. ".GetStatus?id=" .. i)
        if not data or data[power_field] == nil then return nil end
        local phase_w = data[power_field]
        total_w = total_w + phase_w

        local phase = i + 1
        if phase <= 3 then
            meter["l" .. phase .. "_w"] = phase_w
            meter["l" .. phase .. "_v"] = data.voltage
            meter["l" .. phase .. "_a"] = data.current
        end

        meter.hz = data.freq or meter.hz

        total_import = add(total_import, counter(data.aenergy))
        total_export = add(total_export, counter(data.ret_aenergy))
    end

    meter.w = total_w
    meter.import_wh = total_import
    meter.export_wh = total_export

    return meter
end

----------------------------------------------------------------------------
-- Driver interface
----------------------------------------------------------------------------

-- Find out what the device measures with. Until it answers this runs on every
-- poll: after a power cut FTW can be up before the Shelly is.
local function detect()
    local info = http_get_json("/rpc/Shelly.GetDeviceInfo")
    if info and info.app then
        local mapping = app_map[info.app]
        if mapping then
            device_type = mapping.type
            channel_count = mapping.channels
            host.log("info", "Shelly detected: " .. info.app .. " -> " .. device_type .. " (" .. channel_count .. " ch)")
            return
        end
    end

    -- Fallback: probe endpoints
    device_type, channel_count = detect_by_probing()
    if device_type then
        host.log("info", "Shelly probed: " .. device_type .. " (" .. channel_count .. " ch)")
    elseif not silence_logged then
        silence_logged = true
        host.log("warn", "Shelly: no meter answers yet; asking on every poll")
    end
end

function driver_init(config)
    local port = config.port or 80
    base_url = "http://" .. config.host .. ":" .. port
    host.set_make("Shelly")
    detect()
end

function driver_poll()
    if not device_type then detect() end
    if not device_type then return 5000 end

    local meter = nil
    if device_type == "em" then
        meter = poll_em()
    elseif device_type == "em1" then
        meter = poll_channels("EM1", "act_power")
    elseif device_type == "pm1" then
        meter = poll_channels("PM1", "apower")
    elseif device_type == "switch" then
        meter = poll_channels("Switch", "apower")
    end

    if meter then
        host.emit("meter", meter)
    end

    return 5000
end

function driver_cleanup()
    base_url = nil
    device_type = nil
    channel_count = 0
    silence_logged = false
end
