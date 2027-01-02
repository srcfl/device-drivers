-- GoodWe string inverter driver (grid-tied, no battery)
-- Emits: PV
-- Protocol: Modbus TCP, holding registers (FC 0x03), Unit ID 127
--
-- For GoodWe's inverters without a battery: DT, SDT, SMT, MT, MS, DNS, NS
-- and XS. Hybrids (ET, EH, BT, BH) speak another map: use goodwe.
--
-- Sign convention (site boundary, positive W = into site): PV w is never
-- positive, because generation reduces grid import.
--
-- How the inverter is reached. GoodWe's newer communication modules
-- (WiFi/LAN Kit 2.0, Kit-20 and the LAN module) speak Modbus TCP on port 502.
-- The older Wi-Fi module only answers on UDP port 8899, which FTW does not
-- speak. An owner with that one can use home_assistant_pv instead.
--
-- Register map. GoodWe has no public document for this block. It follows the
-- open goodwe library (dt.py, MIT licence), which Home Assistant's own GoodWe
-- integration is built on. drivers/tests/test_goodwe_string.py runs the
-- values that library's recordings of nine models hold, one of them (a
-- GW10K-MS) taken over Modbus TCP on Unit ID 127.
--
--   30004-30011  serial number, ASCII; characters 6-8 name the model family
--   30012-30016  model name, ASCII; empty on some models
--   30103-30110  PV1..PV4: voltage U16 x 0.1 V, current U16 x 0.1 A
--   30118-30120  phase voltage L1..L3, U16 x 0.1 V
--   30121-30123  phase current L1..L3, U16 x 0.1 A
--   30124        L1 frequency, U16 x 0.01 Hz
--   30127-30128  AC output power, 32 bits, W
--   30129        work mode: 0 waiting, 1 normal, 2 error, 4 self-check
--   30141        temperature, S16 x 0.1 C
--   30145-30146  lifetime production, U32 x 0.1 kWh
--
-- All ones (0xFFFF, or 0xFFFFFFFF in 32 bits) means "no value". A two-string
-- inverter answers so for strings 3 and 4, a single-phase one for L2 and L3,
-- and one GW8K-DT for its lifetime counter. Such a field is left out.
--
-- Not read, on purpose:
--   * 30195-30209, a GoodWe meter on the inverter. Its sign is not known for
--     certain, and FTW guards the main fuse with the meter.
--   * 30137, "total input power". It is 0 or empty in every recording.
--   * PV5 and PV6 (30111-30114). They hold a stray 304.7 V and 0.3 A on a
--     four-string inverter in daylight.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "goodwe_string",
  name         = "GoodWe string inverter",
  manufacturer = "GoodWe",
  version      = "0.1.0",
  protocols    = { "modbus" },
  measurement_version = 1,
  capabilities = { "pv" },
  unit_ids     = { 127 },
  read_only    = true,
  description  = "GoodWe grid-tied inverters without a battery (DT, SDT, SMT, MT, MS, DNS, NS, XS) via Modbus TCP. Read-only: FTW reads the solar production and does not limit it.",
  setup_hint   = "Needs GoodWe's WiFi/LAN Kit 2.0 or LAN module; the older Wi-Fi module has no Modbus TCP.",
  homepage     = "https://en.goodwe.com",
  authors      = { "FTW contributors" },
  tested_models = {},
  verification_status = "experimental",
  verification_notes = "Tested against recordings from nine GoodWe models. Not yet run on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 127,
  },
}

PROTOCOL = "modbus"

local POLL_MS = 5000

-- The runtime block, read whole as the goodwe library does: one request, and
-- the same one the Modbus TCP recording answered.
local RUNTIME, RUNTIME_COUNT = 30100, 73
local IDENTITY, IDENTITY_COUNT = 30001, 40

-- The serial number is asked for only while the inverter answers, and three
-- misses in a row leave it alone until the inverter next goes quiet.
local GIVE_UP_AFTER = 3
local identity_known = false
local identity_failures = 0
local silent = false

local function read_block(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "holding")
    if not ok or regs == nil then return nil end
    -- A short reply leaves the rest nil: take none of it.
    for i = 1, count do
        if regs[i] == nil then return nil end
    end
    return regs
end

-- Each decoder takes a register address and gives nil for "no value".
local function u16(regs, addr, factor)
    local raw = regs[addr - RUNTIME + 1]
    if raw == 0xFFFF then return nil end
    return raw * factor
end

local function words(regs, addr)
    local i = addr - RUNTIME + 1
    return regs[i], regs[i + 1]
end

-- On the 16-bit halves, so the value survives a Lua build with 32-bit
-- integers.
local function u32(regs, addr)
    local hi, lo = words(regs, addr)
    if hi == 0xFFFF and lo == 0xFFFF then return nil end
    return hi * 0x10000 + lo
end

-- 0xFFFF and 0x7FFF both mean "no value" for a temperature.
local function temperature(regs, addr)
    local raw = words(regs, addr)
    if raw == 0xFFFF or raw == 0x7FFF then return nil end
    return host.decode_i16(raw) * 0.1
end

local function ascii(regs, first, count)
    local s = ""
    for i = first, first + count - 1 do
        for _, c in ipairs({ math.floor(regs[i] / 256), regs[i] % 256 }) do
            if c > 32 and c < 127 then s = s .. string.char(c) end
        end
    end
    return s
end

-- GoodWe's serial numbers are 16 characters, and characters 6-8 name the
-- family: DTS, DTT, DTA and DTB for DT and SDT, MSU and MSC for MS, DSN for
-- DNS, KMT and MTO for MT. The first letters are enough to tell these from a
-- hybrid (ETU, EHU, BTU, ESU).
local STRING_FAMILIES = {
    DT = true, MS = true, MT = true, KM = true,
    DS = true, NS = true, SS = true, PS = true,
}

local function read_identity()
    local regs = read_block(IDENTITY, IDENTITY_COUNT)
    if not regs then return nil end
    return ascii(regs, 4, 8), ascii(regs, 12, 5)     -- 30004, 30012
end

local function is_string_inverter(sn)
    return sn ~= nil and #sn == 16 and STRING_FAMILIES[sn:sub(6, 7)] == true
end

-- Discovery (driver_fingerprint, read-only). FTW asks this when a scan finds
-- an open Modbus port. Anything but a GoodWe string inverter's serial number
-- stays unknown.
function driver_fingerprint()
    local sn, model = read_identity()
    if not is_string_inverter(sn) then return nil end
    if model == "" then model = "string inverter" end
    return true, { make = "GoodWe", model = model, serial = sn, confidence = 0.95 }
end

function driver_init(config)
    identity_known = false
    identity_failures = 0
    silent = false
    host.set_make("GoodWe")
end

local function learn_identity()
    if identity_known or identity_failures >= GIVE_UP_AFTER then return end
    local sn, model = read_identity()
    if sn == nil then
        identity_failures = identity_failures + 1
        return
    end
    identity_known = true
    if sn ~= "" then host.set_sn(sn) end
    if model ~= "" and host.set_model then host.set_model(model) end
end

function driver_poll()
    local regs = read_block(RUNTIME, RUNTIME_COUNT)
    if not regs then
        -- Off at night, or the link is down. Nothing is sent, not 0 W.
        if not silent then
            host.log("info", "GoodWe string: the inverter does not answer; " ..
                "sending nothing until it does")
        end
        silent = true
        identity_failures = 0
        return POLL_MS
    end
    if silent then
        host.log("info", "GoodWe string: the inverter answers again")
        silent = false
    end

    local hi, lo = words(regs, 30127)
    if hi == 0xFFFF and lo == 0xFFFF then return POLL_MS end
    -- A negative figure is what the inverter itself draws: it produces 0.
    local ac_w = 0
    if hi < 0x8000 then ac_w = hi * 0x10000 + lo end

    local pv = {
        hz     = u16(regs, 30124, 0.01),
        temp_c = temperature(regs, 30141),
        mode   = u16(regs, 30129, 1),
    }
    pv.w = -ac_w + 0               -- "+ 0" keeps 0 from becoming -0
    for n = 1, 4 do
        pv["mppt" .. n .. "_v"] = u16(regs, 30101 + 2 * n, 0.1)
        pv["mppt" .. n .. "_a"] = u16(regs, 30102 + 2 * n, 0.1)
    end
    for n = 1, 3 do
        pv["l" .. n .. "_v"] = u16(regs, 30117 + n, 0.1)
        pv["l" .. n .. "_a"] = u16(regs, 30120 + n, 0.1)
    end
    local tenths_kwh = u32(regs, 30145)
    if tenths_kwh ~= nil then pv.lifetime_wh = tenths_kwh * 100 end
    host.emit("pv", pv)

    for name, value in pairs({
        pv_mppt1_v = pv.mppt1_v, pv_mppt1_a = pv.mppt1_a,
        pv_mppt2_v = pv.mppt2_v, pv_mppt2_a = pv.mppt2_a,
        pv_mppt3_v = pv.mppt3_v, pv_mppt3_a = pv.mppt3_a,
        pv_mppt4_v = pv.mppt4_v, pv_mppt4_a = pv.mppt4_a,
        inverter_temp_c = pv.temp_c, grid_hz = pv.hz, inverter_mode = pv.mode,
    }) do
        host.emit_metric(name, value)
    end

    learn_identity()
    return POLL_MS
end

function driver_command(action, power_w, cmd)
    return false
end

function driver_default_mode()
    -- Read-only: nothing to put back.
end

function driver_cleanup()
    identity_known = false
    identity_failures = 0
    silent = false
end
