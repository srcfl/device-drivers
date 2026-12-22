-- The P1 drivers report only what a frame carries.
--
-- A HAN meter sends a short list (only 1.7.0) every few seconds and the full
-- list with the counters less often. A field the frame lacks must stay out of
-- the emit, not read as 0. Also covers protocol detection on binary data and
-- decryption of an authenticated frame.
--
-- Usage: lua55 test_p1_frames.lua <scenario>
dofile("drivers/tests/lua_harness/host_mock.lua")

local function check(cond, msg)
    if not cond then error(msg, 2) end
end

local function be32(v)
    return string.char((v >> 24) & 255, (v >> 16) & 255, (v >> 8) & 255, v & 255)
end

-- One list entry: OBIS octet string, then a double-long-unsigned value.
local function obis(c, d, e, val)
    return "\x09\x06\x01\x00" .. string.char(c, d, e, 255) .. "\x06" .. be32(val)
end

-- 7E A0 len dst src ctl hcs(2) LLC(E6 E7 00) payload fcs(2) 7E
local function hdlc(payload)
    return "\x7E\xA0\x00\x03\x13\x13\x00\x00\xE6\xE7\x00" .. payload .. "\x00\x00\x7E"
end

local function list(items)
    return hdlc("\x02" .. string.char(#items) .. table.concat(items) .. string.rep("\x00", 9))
end

local function run(id, config, frames)
    host.reset()
    DRIVER = nil
    dofile("drivers/lua/" .. id .. ".lua")
    driver_init(config or {})
    for _, f in ipairs(frames) do
        host._serial_buffer = f
        repeat driver_poll() until host._serial_buffer == ""
    end
    return host._emitted.meter or {}
end

local DLMS = { "p1_meter", "p1_hdlc", "p1_encrypted" }
local DLMS_CONFIG = { p1_encrypted = { encryption_key = "000102030405060708090a0b0c0d0e0f" } }

local scenarios = {}

-- List 3 carries power and counters; list 1 carries import power only.
scenarios["short-list"] = function()
    local list3 = list({ obis(1, 7, 0, 0), obis(2, 7, 0, 5000),
                         obis(1, 8, 0, 1234567), obis(2, 8, 0, 7654321) })
    local list1 = list({ obis(1, 7, 0, 0) })
    for _, id in ipairs(DLMS) do
        local e = run(id, DLMS_CONFIG[id], { list3, list1 })
        check(#e == 1, id .. ": want one emit, got " .. #e)
        local m = e[1]
        check(m.W == -5000, id .. ": W " .. tostring(m.W))
        check(m.total_import_Wh == 1234567, id .. ": import counter " .. tostring(m.total_import_Wh))
        check(m.total_export_Wh == 7654321, id .. ": export counter " .. tostring(m.total_export_Wh))
        for _, k in ipairs({ "L1_V", "L2_V", "L3_V", "L1_A", "L2_A", "L3_A", "L1_W", "Hz" }) do
            check(m[k] == nil, id .. ": " .. k .. " was not in the frame but read " .. tostring(m[k]))
        end
    end
end

-- List 2 carries power, voltage and current but no counters.
scenarios["no-counters"] = function()
    -- 0.0.96.1.0 equipment id as a binary octet string
    local id_item = "\x09\x06\x00\x00\x60\x01\x00\xFF" .. "\x09\x04\x01\x02\xAB\xCD"
    local list2 = list({ id_item, obis(1, 7, 0, 1200), obis(2, 7, 0, 0),
                         obis(32, 7, 0, 2301), obis(31, 7, 0, 512) })
    for _, id in ipairs(DLMS) do
        local e = run(id, DLMS_CONFIG[id], { list2 })
        check(#e == 1, id .. ": want one emit, got " .. #e)
        local m = e[1]
        check(m.W == 1200, id .. ": W " .. tostring(m.W))
        check(host._sn == "0102ABCD", id .. ": serial " .. tostring(host._sn))
        check(math.abs(m.L1_V - 230.1) < 1e-9, id .. ": L1_V " .. tostring(m.L1_V))
        check(math.abs(m.L1_A - 5.12) < 1e-9, id .. ": L1_A " .. tostring(m.L1_A))
        check(m.L2_V == nil and m.L2_A == nil, id .. ": L2 was not in the frame")
        check(m.total_import_Wh == nil and m.total_export_Wh == nil,
            id .. ": counters were not in the frame")
    end
end

local DSMR_FULL =
    "/ISk5\\2MT382-1000\r\n\r\n" ..
    "1-0:1.7.0(01.500*kW)\r\n" ..
    "1-0:2.7.0(00.250*kW)\r\n" ..
    "1-0:1.8.1(005000.000*kWh)\r\n" ..
    "1-0:1.8.2(003000.000*kWh)\r\n" ..
    "1-0:2.8.1(001000.000*kWh)\r\n" ..
    "1-0:2.8.2(000500.000*kWh)\r\n" ..
    "1-0:21.7.0(00.800*kW)\r\n" ..
    "1-0:22.7.0(00.000*kW)\r\n" ..
    "1-0:32.7.0(230.1*V)\r\n" ..
    "1-0:31.7.0(003.5*A)\r\n" ..
    "!ABCD\r\n"

-- An import-only meter has no export lines. IEC 62056-21 lets a line leave
-- its unit out.
local DSMR_IMPORT_ONLY =
    "/KFM5KAIFA-METER\r\n\r\n" ..
    "0-0:96.1.1(4530303030303030303030303030303030)\r\n" ..
    "1-0:1.7.0(00.420)\r\n" ..
    "1-0:21.7.0(00.420*kW)\r\n" ..
    "!\r\n"

scenarios["dsmr"] = function()
    for _, id in ipairs({ "p1_meter", "p1_dsmr" }) do
        local e = run(id, {}, { DSMR_FULL })
        check(#e == 1, id .. ": want one emit, got " .. #e)
        local m = e[1]
        check(m.W == 1250, id .. ": W " .. tostring(m.W))
        check(m.L1_W == 800, id .. ": L1_W " .. tostring(m.L1_W))
        check(m.L2_W == nil and m.L3_W == nil, id .. ": L2 and L3 were not in the telegram")
        check(m.L1_V == 230.1 and m.L1_A == 3.5, id .. ": L1 voltage or current")
        check(m.Hz == nil, id .. ": Hz was not in the telegram")
        check(m.total_import_Wh == 8000000, id .. ": import counter " .. tostring(m.total_import_Wh))
        check(m.total_export_Wh == 1500000, id .. ": export counter " .. tostring(m.total_export_Wh))

        e = run(id, {}, { DSMR_IMPORT_ONLY })
        check(#e == 1, id .. ": import-only telegram, want one emit, got " .. #e)
        m = e[1]
        check(m.W == 420, id .. ": import-only W " .. tostring(m.W))
        check(m.L1_W == 420, id .. ": import-only L1_W " .. tostring(m.L1_W))
        check(host._sn == "4530303030303030303030303030303030", id .. ": serial " .. tostring(host._sn))
        check(m.total_import_Wh == nil and m.total_export_Wh == nil,
            id .. ": counters were not in the telegram")
    end
end

-- A valid HDLC frame whose import counter is 3 088 650 Wh holds the bytes
-- 00 2F 21 0A, which are '/' '!' and a newline, the shape of a DSMR telegram.
scenarios["binary-not-dsmr"] = function()
    local f1 = list({ obis(1, 7, 0, 1500), obis(2, 7, 0, 0), obis(1, 8, 0, 3088650) })
    local f2 = list({ obis(1, 7, 0, 1700), obis(2, 7, 0, 0), obis(1, 8, 0, 3088900) })
    local e = run("p1_meter", {}, { f1, f2 })
    check(#e == 2, "want two emits, got " .. #e)
    check(e[1].W == 1500 and e[2].W == 1700,
        "W " .. tostring(e[1].W) .. " then " .. tostring(e[2].W))

    -- The serial port hands over a frame in pieces, cut at any byte.
    for cut = 1, #f1 - 1 do
        e = run("p1_meter", {}, { f1:sub(1, cut), f1:sub(cut + 1), f2 })
        check(#e == 2 and e[1].W == 1500 and e[2].W == 1700,
            "frame cut after byte " .. cut .. ": " .. #e .. " emits")
    end

    -- The driver starts in the middle of a frame, so the first bytes hold
    -- '/', '!' and a newline but no HDLC flag. It must not settle on DSMR.
    e = run("p1_meter", {}, { f1:sub(2, -2), "\x7E", f2, f2 })
    check(#e > 0 and e[#e].W == 1700, "started in the middle of a frame: no reading")

    -- DSMR text holds no HDLC flag, so it is still found.
    e = run("p1_meter", {}, { DSMR_FULL })
    check(#e == 1 and e[1].W == 1250, "the DSMR telegram was not read")
end

-- General-glo-ciphering frame with security control 0x30 (authenticated and
-- encrypted). Vector from python-cryptography AES-GCM: key 00..0f, AK d0..df,
-- system title 4b464d1020304050, IC 00000102, AAD = SC || AK, 12-byte tag.
local function unhex(h)
    return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end))
end

scenarios["gcm"] = function()
    local KEY = "000102030405060708090a0b0c0d0e0f"
    local AK = "d0d1d2d3d4d5d6d7d8d9dadbdcdddedf"
    local TITLE = unhex("4b464d1020304050")
    local IC = unhex("00000102")
    local CT = unhex("ff4116f66f38d7d645531c5c11574dfaa1a4b2e5c77dfaf818c7817f0fa03bc9bbcfb323ea")
    local TAG = unhex("b3623777d9a6ad6a877876ef")
    -- 1.7.0 = 2500 W, 2.7.0 = 0 W
    local PT = unhex("020209060100010700ff06000009c409060100020700ff0600000000000000000000000000")

    -- Accepts only the tuple real AES-GCM accepts for this vector, with the
    -- argument forms FTW's host takes: a hex key, and an AAD of one raw byte
    -- followed by the hex auth key.
    local function aes_gcm_decrypt(key, iv, ct, aad, tag)
        if key == KEY and iv == TITLE .. IC and ct == CT and tag == TAG
            and aad == "\x30" .. AK then
            return PT
        end
        error("aes_gcm_decrypt: authentication failed")
    end

    -- DB | title length 08 | title | length 36 | SC 30 | IC | ciphertext | tag
    local frame = hdlc("\xDB\x08" .. TITLE .. "\x36\x30" .. IC .. CT .. TAG)
    for _, id in ipairs({ "p1_meter", "p1_encrypted" }) do
        host.reset()
        DRIVER = nil
        dofile("drivers/lua/" .. id .. ".lua")
        host.aes_gcm_decrypt = aes_gcm_decrypt
        driver_init({ encryption_key = KEY, auth_key = AK })
        host._serial_buffer = frame
        driver_poll()
        local e = host._emitted.meter or {}
        check(#e == 1 and e[1].W == 2500, id .. ": did not decrypt the frame")
    end
end

-- A wrong key fails on every frame. The log must say so once, not per frame.
scenarios["wrong-key"] = function()
    local frame = hdlc("\xDB\x08" .. string.rep("\x01", 8) .. "\x36\x30" .. string.rep("\x02", 40))
    for _, id in ipairs({ "p1_meter", "p1_encrypted" }) do
        local warnings = 0
        local log = host.log
        host.log = function(level) if level == "warn" then warnings = warnings + 1 end end
        host.aes_gcm_decrypt = function() error("aes_gcm_decrypt: authentication failed") end
        local e = run(id, DLMS_CONFIG.p1_encrypted, { frame, frame, frame })
        host.log = log
        check(#e == 0, id .. ": emitted from a frame it could not open")
        check(warnings == 1, id .. ": want one warning for three frames, got " .. warnings)
    end
end

-- HDLC does not escape its flag, so a data byte of 0x7E ends the frame early.
-- A value cut off there must be left out, not read with zeros for the rest.
scenarios["flag-byte-in-data"] = function()
    local import_w, export_w = obis(1, 7, 0, 0), obis(2, 7, 0, 5000)
    for _, id in ipairs(DLMS) do
        -- 4734 W is 0x127E.
        local e = run(id, DLMS_CONFIG[id], { list({ import_w, obis(2, 7, 0, 4734) }) })
        check(#e == 0, id .. ": exporting 4734 W, read " .. tostring(e[1] and e[1].W))

        e = run(id, DLMS_CONFIG[id], { list({ import_w, export_w, obis(1, 8, 0, 0x7E1234) }) })
        check(#e == 1 and e[1].W == -5000, id .. ": the power before the cut was lost")
        check(e[1].total_import_Wh == nil,
            id .. ": cut-off counter read " .. tostring(e[1].total_import_Wh))

        local id_item = "\x09\x06\x00\x00\x60\x01\x00\xFF" .. "\x09\x06\x01\x02\x03\x7E\x05\x06"
        run(id, DLMS_CONFIG[id], { list({ import_w, export_w, id_item }) })
        check(host._sn == nil, id .. ": cut-off serial number " .. tostring(host._sn))
    end
end

local name = arg[1]
check(scenarios[name], "unknown scenario " .. tostring(name))
scenarios[name]()
print("p1 " .. name .. " passed")
