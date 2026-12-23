-- P1 DSMR Smart Meter Driver
-- Emits: Meter
-- Protocol: Serial (UART)
--
-- Parses IEC 62056-21 ASCII telegrams from DSMR v2.2/v4/v5 meters.
-- Used in: Netherlands, Belgium, Sweden (Aydon/Ellevio), Denmark.
--
-- Config:
--   rx_pin:    GPIO for RX (default 20 on Zap)
--   baud_rate: 115200 for DSMR v5/Nordic, 9600 for DSMR v2/v4
--   invert_rx: true if signal is inverted (common on Zap hardware)
--   parity:    "none" (default), "even" for some v2/v4 meters
--
-- Telegram format:
--   /ISk5\2MT382-1000         ← header (manufacturer ID)
--   0-0:96.1.1(453030...)     ← meter serial (hex-encoded)
--   1-0:1.7.0(0003.222*kW)   ← import power
--   1-0:21.7.0(0001.100*kW)  ← L1 import power
--   ...
--   !CRC\r\n                  ← end marker + CRC16

PROTOCOL = "serial"
DRIVER_NAME = "P1 DSMR"

----------------------------------------------------------------------------
-- DSMR OBIS code table. Key: "C.D.E" (A-B prefix stripped during matching).
-- The telegram has kW and kWh; fields ending in _w and _wh hold W and Wh.
----------------------------------------------------------------------------

local OBIS = {
    -- Instantaneous active power
    ["1.7.0"]  = "import_w",
    ["2.7.0"]  = "export_w",
    -- Energy counters, total and per tariff
    ["1.8.0"]  = "total_import_wh",
    ["1.8.1"]  = "import_tariffs_wh",
    ["1.8.2"]  = "import_tariffs_wh",
    ["1.8.3"]  = "import_tariffs_wh",
    ["1.8.4"]  = "import_tariffs_wh",
    ["2.8.0"]  = "total_export_wh",
    ["2.8.1"]  = "export_tariffs_wh",
    ["2.8.2"]  = "export_tariffs_wh",
    ["2.8.3"]  = "export_tariffs_wh",
    ["2.8.4"]  = "export_tariffs_wh",
    -- Per-phase power
    ["21.7.0"] = "l1_import_w",
    ["22.7.0"] = "l1_export_w",
    ["41.7.0"] = "l2_import_w",
    ["42.7.0"] = "l2_export_w",
    ["61.7.0"] = "l3_import_w",
    ["62.7.0"] = "l3_export_w",
    -- Phase voltage (V)
    ["32.7.0"] = "l1_v",
    ["52.7.0"] = "l2_v",
    ["72.7.0"] = "l3_v",
    -- Phase current (A)
    ["31.7.0"] = "l1_a",
    ["51.7.0"] = "l2_a",
    ["71.7.0"] = "l3_a",
    -- Frequency
    ["14.7.0"] = "hz",
    -- Equipment identifier (meter serial number)
    ["96.1.0"] = "equipment_id",
    ["96.1.1"] = "equipment_id",
}

----------------------------------------------------------------------------
-- DSMR ASCII parser
----------------------------------------------------------------------------

local function parse_dsmr(telegram)
    local values = {}
    for line in string.gmatch(telegram, "[^\r\n]+") do
        local full_obis, val_str = string.match(line, "^([%d%-:%.]+)%(([^%)]+)%)")
        local field = full_obis and OBIS[string.match(full_obis, ":(.+)$") or full_obis]
        if field == "equipment_id" then
            -- A string (hex-encoded or plain), not a number
            values[field] = val_str
        elseif field then
            local val = tonumber(string.match(val_str, "^[^%*]*"))
            if val and string.find(field, "_wh?$") then val = val * 1000 end
            if val and string.find(field, "tariffs", 1, true) then
                values[field] = (values[field] or 0) + val
            elseif val then
                values[field] = val
            end
        end
    end
    values.total_import_wh = values.total_import_wh or values.import_tariffs_wh
    values.total_export_wh = values.total_export_wh or values.export_tariffs_wh
    -- Every telegram lists all the meter measures, so one without an export
    -- line is read as coming from a meter that measures import only.
    for _, phase in ipairs({ "", "l1_", "l2_", "l3_" }) do
        if values[phase .. "import_w"] and not values[phase .. "export_w"] then
            values[phase .. "export_w"] = 0
        end
    end
    return values
end

----------------------------------------------------------------------------
-- Emit meter telemetry: only the fields the frame carried
----------------------------------------------------------------------------

local sn_set = false

local function net_w(import_w, export_w)
    if import_w and export_w then return import_w - export_w end
    return nil
end

local function emit_meter(values)
    -- Set meter serial from equipment_id (OBIS 96.1.0/96.1.1) on first frame
    if not sn_set and values.equipment_id then
        local sn = values.equipment_id
        if string.find(sn, "[^\32-\126]") then
            sn = (string.gsub(sn, ".", function(c)
                return string.format("%02X", string.byte(c))
            end))
        end
        if string.len(sn) > 0 then
            host.set_sn(sn)
            sn_set = true
        end
    end

    -- A meter emit needs net power. A short HAN list carries import power
    -- only and says nothing about export, so it is not sent.
    local w = net_w(values.import_w, values.export_w)
    if not w then return end

    host.emit("meter", {
        W         = w,
        L1_W      = net_w(values.l1_import_w, values.l1_export_w),
        L2_W      = net_w(values.l2_import_w, values.l2_export_w),
        L3_W      = net_w(values.l3_import_w, values.l3_export_w),
        L1_V      = values.l1_v,
        L2_V      = values.l2_v,
        L3_V      = values.l3_v,
        L1_A      = values.l1_a,
        L2_A      = values.l2_a,
        L3_A      = values.l3_a,
        Hz        = values.hz,
        total_import_Wh = values.total_import_wh,
        total_export_Wh = values.total_export_wh,
    })
end

----------------------------------------------------------------------------
-- Driver interface
----------------------------------------------------------------------------

local chunks = {}
local chunk_len = 0

function driver_init(config)
    host.set_make("P1 DSMR")
    chunks = {}
    chunk_len = 0
end

function driver_poll()
    local ok, data = pcall(host.serial_read, 256, 500)
    if ok and data and string.len(data) > 0 then
        chunks[#chunks + 1] = data
        chunk_len = chunk_len + string.len(data)
    end

    -- Only concat when we have enough data for a potential frame
    if chunk_len < 50 then return 200 end

    local serial_buf = table.concat(chunks)
    chunks = {}
    chunk_len = 0

    -- Look for complete DSMR telegram: "/" start ... "!" end + CRC + newline
    local s = string.find(serial_buf, "/", 1, true)
    if not s then
        -- No start marker — discard
        return 200
    end

    local e = string.find(serial_buf, "!", s, true)
    if not e then
        -- Start found but no end yet — keep leftover from start marker
        chunks[1] = string.sub(serial_buf, s)
        chunk_len = string.len(chunks[1])
        return 200
    end

    local nl = string.find(serial_buf, "\n", e, true)
    if not nl then
        chunks[1] = serial_buf
        chunk_len = string.len(serial_buf)
        return 200
    end

    -- Extract complete telegram
    local telegram = string.sub(serial_buf, s, nl)
    -- Keep any leftover after the telegram
    local leftover = string.sub(serial_buf, nl + 1)
    if string.len(leftover) > 0 then
        chunks[1] = leftover
        chunk_len = string.len(leftover)
    end

    -- Parse and emit
    emit_meter(parse_dsmr(telegram))

    return 200
end

function driver_cleanup()
    chunks = {}
    chunk_len = 0
end
