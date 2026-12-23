-- P1/HAN Smart Meter Driver — Full Protocol Parser
-- Emits: Meter
-- Protocol: Serial
--
-- Reads raw serial bytes via host.serial_read() and parses all supported
-- European smart meter protocols in Lua:
--
--   DSMR v2.2/v4/v5    (NL, BE, SE, DK)  — IEC 62056-21 ASCII
--   HDLC/DLMS/COSEM    (NO, SE, AT, CH)  — IEC 62056-7-5 binary
--   M-Bus + DLMS       (AT, some CH)     — EN 13757-2 framing
--   GCM encryption     (BE, AT, LU)      — AES-128-GCM (via host.aes_gcm_decrypt)
--
-- Host provides only raw I/O:
--   host.serial_read(max_bytes, timeout_ms) → raw byte string
--   host.aes_gcm_decrypt(key, iv, ct, aad, tag) → plaintext

PROTOCOL = "serial"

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
-- M-Bus frame parser
----------------------------------------------------------------------------

local function parse_mbus_frame(frame)
    local flen = string.len(frame)
    if flen < 9 then return nil end
    if byte(frame, 1) ~= 0x68 or byte(frame, flen) ~= 0x16 then return nil end
    if byte(frame, 2) ~= byte(frame, 3) then return nil end
    if byte(frame, 4) ~= 0x68 then return nil end

    local payload_end = flen - 2
    if payload_end < 8 then return nil end
    return string.sub(frame, 8, payload_end)
end

----------------------------------------------------------------------------
-- GCM decryption
----------------------------------------------------------------------------

local encryption_key = nil
local auth_key = nil
local decrypt_warned = false

-- data is the payload after the 0xDB or 0xDC tag: system title length,
-- system title, BER length, security control byte (SC), invocation counter,
-- ciphertext, 12-byte tag. The AAD is SC followed by the auth key. A frame
-- whose SC lacks the authentication bit has no tag, and the host's AES-GCM
-- cannot open it.
local function decrypt_gcm(data)
    if not encryption_key then return nil end

    local title_len = byte(data, 1)
    local sys_title = string.sub(data, 2, 1 + title_len)
    local pos = 2 + title_len

    local len = byte(data, pos); pos = pos + 1
    if len == 0x81 then pos = pos + 1
    elseif len == 0x82 then pos = pos + 2 end

    local sc = byte(data, pos)
    local iv = sys_title .. string.sub(data, pos + 1, pos + 4)
    pos = pos + 5

    local ct_end = string.len(data) - 12
    if ct_end < pos then return nil end
    local ok, plaintext = pcall(host.aes_gcm_decrypt, encryption_key, iv,
        string.sub(data, pos, ct_end), string.char(sc) .. (auth_key or ""),
        string.sub(data, ct_end + 1))
    if not ok or not plaintext then
        -- A wrong key fails on every frame, so say it once.
        if not decrypt_warned then
            decrypt_warned = true
            host.log("warn", string.format("cannot decrypt the meter's frames "
                .. "(security control 0x%02X): check encryption_key and auth_key", sc))
        end
        return nil
    end
    return plaintext
end

----------------------------------------------------------------------------
-- Frame detection from serial buffer
----------------------------------------------------------------------------

local serial_buf = ""
-- Set once a frame of this kind yields a field, so bytes that only look
-- like a frame never pin the driver to the wrong protocol.
local protocol = nil  -- "dsmr", "hdlc", "mbus"

local function detect_frame()
    local buf = serial_buf
    local blen = string.len(buf)

    -- DSMR: "/" ... "!" CRC \r\n
    -- Binary frames often hold '/', '!' and a newline in that order. DSMR
    -- text never holds 0x7E, so a buffer with one is not searched for it.
    if protocol == "dsmr" or (not protocol and not string.find(buf, "\126", 1, true)) then
        local s = string.find(buf, "/", 1, true)
        if s then
            local e = string.find(buf, "!", s, true)
            if e then
                local nl = string.find(buf, "\n", e, true)
                if nl then
                    local telegram = string.sub(buf, s, nl)
                    serial_buf = string.sub(buf, nl + 1)
                    return "dsmr", telegram
                end
            end
        end
    end

    -- HDLC: 0x7E ... 0x7E
    if not protocol or protocol == "hdlc" then
        for i = 1, blen do
            if byte(buf, i) == 0x7E then
                for j = i + 6, blen do
                    if byte(buf, j) == 0x7E then
                        local frame = string.sub(buf, i, j)
                        serial_buf = string.sub(buf, j + 1)
                        return "hdlc", frame
                    end
                end
                break
            end
        end
    end

    -- M-Bus: 0x68 len len 0x68 ... checksum 0x16
    if not protocol or protocol == "mbus" then
        for i = 1, blen do
            if byte(buf, i) == 0x68 and i + 3 <= blen then
                local mlen = byte(buf, i + 1)
                local fe = i + 3 + mlen + 2
                if fe <= blen and byte(buf, fe) == 0x16 and byte(buf, i + 2) == mlen and byte(buf, i + 3) == 0x68 then
                    local frame = string.sub(buf, i, fe)
                    serial_buf = string.sub(buf, fe + 1)
                    return "mbus", frame
                end
                break
            end
        end
    end

    -- Prevent unbounded buffer growth
    if blen > 8192 then serial_buf = string.sub(buf, blen - 4096) end
    return nil, nil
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

function driver_init(config)
    host.set_make("P1 Meter")
    serial_buf = ""
    protocol = nil
    if config.encryption_key then encryption_key = config.encryption_key end
    if config.auth_key then auth_key = config.auth_key end
end

function driver_poll()
    local ok, data = pcall(host.serial_read, 2048, 500)
    if ok and data and string.len(data) > 0 then
        serial_buf = serial_buf .. data
    end

    local proto, frame = detect_frame()
    if not proto then return 200 end

    local values

    if proto == "dsmr" then
        values = parse_dsmr(frame)

    elseif proto == "hdlc" then
        local payload = parse_hdlc_frame(frame)
        if payload then
            local first = byte(payload, 1)
            if first == 0xDB or first == 0xDC then
                payload = decrypt_gcm(string.sub(payload, 2))
            end
            if payload then values = parse_dlms_apdu(payload) end
        end

    elseif proto == "mbus" then
        local payload = parse_mbus_frame(frame)
        if payload then values = parse_dlms_apdu(payload) end
    end

    if values and next(values) then
        protocol = proto
        emit_meter(values)
    end
    return 200
end

function driver_cleanup()
    serial_buf = ""
    protocol = nil
    encryption_key = nil
    auth_key = nil
end
