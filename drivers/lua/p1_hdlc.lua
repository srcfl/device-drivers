-- P1 HDLC/DLMS Smart Meter Driver
-- Emits: Meter
-- Protocol: Serial (UART)
--
-- Parses HDLC (IEC 62056-7-5) binary frames with DLMS/COSEM data.
-- Used in: Norway, some Sweden, Austria, Switzerland.
--
-- Config:
--   rx_pin:    GPIO for RX (default 20 on Zap)
--   baud_rate: 2400 or 115200 depending on meter model
--   invert_rx: true if signal is inverted
--   parity:    "none" or "even" depending on meter
--
-- Frame format:
--   0x7E [HDLC header] [LLC] [DLMS APDU with OBIS codes] [FCS] 0x7E

PROTOCOL = "serial"
DRIVER_NAME = "P1 HDLC"

----------------------------------------------------------------------------
-- DLMS OBIS C-code of an instantaneous value (D = 7) → field
----------------------------------------------------------------------------

local DLMS_OBIS = {
    [1]  = "import_w",
    [2]  = "export_w",
    [21] = "l1_import_w",
    [22] = "l1_export_w",
    [41] = "l2_import_w",
    [42] = "l2_export_w",
    [61] = "l3_import_w",
    [62] = "l3_export_w",
    [32] = "l1_v_raw",
    [52] = "l2_v_raw",
    [72] = "l3_v_raw",
    [31] = "l1_a_raw",
    [51] = "l2_a_raw",
    [71] = "l3_a_raw",
}

----------------------------------------------------------------------------
-- Byte helpers
----------------------------------------------------------------------------

local function byte(s, i)
    return string.byte(s, i) or 0
end

local function u16be(s, i)
    return byte(s, i) * 256 + byte(s, i + 1)
end

local function u32be(s, i)
    return byte(s, i) * 16777216 + byte(s, i + 1) * 65536
         + byte(s, i + 2) * 256 + byte(s, i + 3)
end

local function i32be(s, i)
    local v = u32be(s, i)
    if v >= 2147483648 then v = v - 4294967296 end
    return v
end

local function i16be(s, i)
    local v = u16be(s, i)
    if v >= 32768 then v = v - 65536 end
    return v
end

----------------------------------------------------------------------------
-- HDLC frame parser
----------------------------------------------------------------------------

local function parse_hdlc_frame(frame)
    local flen = string.len(frame)
    if flen < 9 then return nil end
    if byte(frame, 1) ~= 0x7E or byte(frame, flen) ~= 0x7E then return nil end
    -- Format type 3: upper nibble 0xA
    if math.floor(byte(frame, 2) / 16) ~= 0x0A then return nil end

    -- Skip variable-length destination address (LSB bit 0 = 1 marks end)
    local pos = 4
    while pos <= flen and byte(frame, pos) % 2 == 0 do pos = pos + 1 end
    pos = pos + 1
    -- Skip source address
    while pos <= flen and byte(frame, pos) % 2 == 0 do pos = pos + 1 end
    pos = pos + 1
    -- Control + HCS
    pos = pos + 3

    -- LLC header (0xE6 DSAP)
    if pos + 2 <= flen and byte(frame, pos) == 0xE6 then pos = pos + 3 end

    local payload_end = flen - 3
    if payload_end < pos then return nil end
    return string.sub(frame, pos, payload_end)
end

----------------------------------------------------------------------------
-- COSEM type decoder
----------------------------------------------------------------------------

-- Bytes that follow the tag of each fixed-length type.
local COSEM_SIZE = {
    [0x05] = 4, [0x06] = 4, [0x0F] = 1, [0x10] = 2,
    [0x11] = 1, [0x12] = 2, [0x16] = 1, [0x19] = 12,
}

-- A value that runs past the end of the data is nil. HDLC does not escape its
-- 0x7E flag, so a frame is cut at a data byte that holds 0x7E, and byte()
-- reads 0 past the end: an export of 4734 W (0x127E) read as 0 W.
local function decode_cosem(data, pos)
    local dlen = string.len(data)
    if pos > dlen then return nil, pos end
    local tag = byte(data, pos)
    pos = pos + 1
    if pos + (COSEM_SIZE[tag] or 0) - 1 > dlen then return nil, dlen + 1 end

    if tag == 0x00 then return nil, pos
    elseif tag == 0x01 or tag == 0x02 then
        -- Array / Structure
        local count = byte(data, pos); pos = pos + 1
        local arr = {}
        for i = 1, count do arr[i], pos = decode_cosem(data, pos) end
        return arr, pos
    elseif tag == 0x05 then return i32be(data, pos), pos + 4
    elseif tag == 0x06 then return u32be(data, pos), pos + 4
    elseif tag == 0x09 or tag == 0x0A then
        local slen = byte(data, pos); pos = pos + 1
        if pos + slen - 1 > dlen then return nil, dlen + 1 end
        return string.sub(data, pos, pos + slen - 1), pos + slen
    elseif tag == 0x0F then
        local v = byte(data, pos); if v >= 128 then v = v - 256 end
        return v, pos + 1
    elseif tag == 0x10 then return i16be(data, pos), pos + 2
    elseif tag == 0x11 then return byte(data, pos), pos + 1
    elseif tag == 0x12 then return u16be(data, pos), pos + 2
    elseif tag == 0x16 then return byte(data, pos), pos + 1
    elseif tag == 0x19 then return string.sub(data, pos, pos + 11), pos + 12
    else return nil, pos end
end

----------------------------------------------------------------------------
-- DLMS APDU parser — scan for OBIS octet-strings and decode values
----------------------------------------------------------------------------

local function parse_dlms_apdu(apdu)
    local values = {}
    local alen = string.len(apdu)
    local pos = 1

    while pos <= alen - 8 do
        -- OBIS: type 0x09, length 0x06, then A B C D E F
        if byte(apdu, pos) == 0x09 and byte(apdu, pos + 1) == 0x06 then
            local c = byte(apdu, pos + 4)
            local d = byte(apdu, pos + 5)
            local e = byte(apdu, pos + 6)
            pos = pos + 8

            local val
            val, pos = decode_cosem(apdu, pos)

            if type(val) == "number" then
                if d == 7 and DLMS_OBIS[c] then values[DLMS_OBIS[c]] = val end
                if c == 1 and d == 8 and e == 0 then values.total_import_wh = val end
                if c == 2 and d == 8 and e == 0 then values.total_export_wh = val end
            elseif c == 96 and d == 1 and type(val) == "string" then
                values.equipment_id = val
            end
        else
            pos = pos + 1
        end
    end

    -- Scale COSEM raw values: voltage /10, current /100
    if values.l1_v_raw then values.l1_v = values.l1_v_raw / 10 end
    if values.l2_v_raw then values.l2_v = values.l2_v_raw / 10 end
    if values.l3_v_raw then values.l3_v = values.l3_v_raw / 10 end
    if values.l1_a_raw then values.l1_a = values.l1_a_raw / 100 end
    if values.l2_a_raw then values.l2_a = values.l2_a_raw / 100 end
    if values.l3_a_raw then values.l3_a = values.l3_a_raw / 100 end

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

local serial_buf = ""

function driver_init(config)
    host.set_make("P1 HDLC")
    serial_buf = ""
end

function driver_poll()
    local ok, data = pcall(host.serial_read, 256, 500)
    if ok and data and string.len(data) > 0 then
        serial_buf = serial_buf .. data
    end

    -- Look for HDLC frame: 0x7E ... 0x7E
    local blen = string.len(serial_buf)
    for i = 1, blen do
        if byte(serial_buf, i) == 0x7E then
            for j = i + 6, blen do
                if byte(serial_buf, j) == 0x7E then
                    local frame = string.sub(serial_buf, i, j)
                    serial_buf = string.sub(serial_buf, j + 1)

                    local payload = parse_hdlc_frame(frame)
                    if payload then
                        local values = parse_dlms_apdu(payload)
                        if values then emit_meter(values) end
                    end
                    return 200
                end
            end
            -- Found start but no end — trim before start, keep buffering
            if i > 1 then serial_buf = string.sub(serial_buf, i) end
            break
        end
    end

    if blen > 8192 then serial_buf = string.sub(serial_buf, blen - 4096) end
    return 200
end

function driver_cleanup()
    serial_buf = ""
end
