-- Solis Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP (typical port 502)
--
-- Ported from sourceful-hugin/device-support/drivers/lua/solis.lua.
-- Rewritten to FTW v2.1 host idiom:
--   * DRIVER metadata table for the catalog
--   * host.log(level, msg)         (was host.log(msg))
--   * host.decode_u32_be / i32_be  (was host.decode_u32 / i32)
--   * host.emit_metric(...) diagnostics → long-format TS DB
--   * driver_default_mode + driver_cleanup watchdog fallbacks
--
-- Sign convention (site boundary — positive W = into site):
--   PV w:      always negative (generation)
--   Battery w: positive = charging, negative = discharging
--   Meter w:   positive = import, negative = export
--
-- Register map (INPUT registers unless noted — Big-Endian word order):
--   33049-33050  MPPT1 V / A       U16 × 0.1
--   33051-33052  MPPT2 V / A       U16 × 0.1
--   33029-33030  PV lifetime gen   U32 BE kWh
--   33057-33058  PV DC power       U32 BE W
--   33093        Inverter temp     I16 × 0.1 C
--   33096        Battery temp      I16 × 0.1 C (Solis: "lead-acid battery
--                                  temperature", an inverter probe, not the BMS)
--   33133        Battery V         U16 × 0.1 V
--   33134        Battery A         I16 × 0.1 A
--   33135        Battery direction U16 (0=charge, 1=discharge)
--   33139        Battery SoC       U16 percent
--   33143        BMS charge limit  U16 × 0.1 A (From BMS)
--   33144        BMS dischg limit  U16 × 0.1 A (From BMS)
--   33160        Battery model     U16 code, 0 = no battery model
--   33149-33150  Battery W         I32 BE W (magnitude; some firmware signs it,
--                                  so the direction always comes from 33135)
--   33161-33162  Battery charge    U32 BE kWh
--   33165-33166  Battery discharge U32 BE kWh
--   33251-33256  Per-phase V / A   U16 pairs (V×0.1, A×0.01)
--   33257-33262  Per-phase W       I32 BE W each (vendor sign: + = export)
--   33282        Grid frequency    U16 × 0.01 Hz
--   33283-33284  Import energy     U32 BE × 0.01 kWh
--   33285-33286  Export energy     U32 BE × 0.01 kWh
--   33004-33019  Inverter SN       ASCII, 2 chars per register (16 regs = 32 chars)
--
-- Control registers (HOLDING — Solis Appendix 7 "Storage Control"):
--   43110  Mode bit-field     0x60 (96) = forced charge/discharge enable (bits 5+6)
--                             0x21 (33) = self-consumption + time-of-use
--   43129  Discharge power    U16, 10 W units
--   43130  Charge limit       U16, W (set at init to rated power)
--   43131  Discharge limit    U16, W (set at init to rated power)
--   43135  Mode select        0 = off / 1 = charge / 2 = discharge. Stays as
--                             written until something writes 0.
--   43136  Charge power       U16, 10 W units
--
-- Solis firmware NACKs back-to-back holding writes; space them ~100 ms.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "solis",
  name         = "Solis hybrid inverter",
  manufacturer = "Ginlong Solis",
  version      = "2.3.1",
  protocols    = { "modbus" },
  measurement_version = 1,
  capabilities = { "meter", "pv", "battery" },
  description  = "Solis S5/S6 hybrid inverters via Modbus TCP.",
  setup_hint   = "Fit an S2-WL-ST Wi-Fi/LAN logger and connect its LAN port to your router; it serves Modbus TCP on port 502.",
  homepage     = "https://www.ginlong.com",
  authors      = { "FTW contributors" },
  tested_models = { "S6-EH", "S5-GR", "S6-GR" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

-- Cached state
local sn_read = false
local control_initialized = false
local rated_power_w = 5000  -- default; operator can override via config.rated_w

----------------------------------------------------------------------------
-- Register probing
----------------------------------------------------------------------------

-- A register the inverter never answers costs a failed read on every poll for
-- as long as the driver keeps asking. The host counts those failures against
-- the poll whether or not the pcall caught them. Three tries absorb a
-- transient blip; after that a register is asked again every five minutes
-- rather than never. Core keeps a poll fresh when the inverter refuses one
-- read and others answer, so one refused read in sixty polls is cheap, and a
-- register that answers again is back within minutes instead of after a
-- restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is an inverter asleep, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the inverter up on the first poll it answers. Core
-- reloads a driver with nothing left to read only if an earlier read had
-- succeeded, so giving up during such a start silenced the driver until
-- restart.
--
-- Poll-path reads only. The control path writes rather than reads, so
-- nothing here can veto a command.
local GIVE_UP_AFTER = 3
local RETRY_EVERY_MS = 5 * 60 * 1000
local read_failures = {}
local last_try_ms = {}
-- Whether a read answered in this poll, and which reads missed. A miss is
-- counted only once the poll is over and only if something answered.
local poll_answered = false
local poll_missed = {}

-- Every register asked for, not just the first. A short reply leaves the rest
-- nil, and arithmetic on nil ends the whole poll.
local function complete(regs, count)
    if regs == nil then return false end
    for i = 1, count do
        if regs[i] == nil then return false end
    end
    return true
end

local function probe_read(addr, count, kind)
    local failures = read_failures[addr] or 0
    local now_ms = host.millis()
    if failures >= GIVE_UP_AFTER
        and now_ms - last_try_ms[addr] < RETRY_EVERY_MS then
        return nil
    end
    last_try_ms[addr] = now_ms
    local ok, regs = pcall(host.modbus_read, addr, count, kind)
    if ok and complete(regs, count) then
        poll_answered = true
        if failures >= GIVE_UP_AFTER then
            host.log("info", string.format(
                "Solis: register %d answers again", addr))
        end
        read_failures[addr] = nil
        return regs
    end
    poll_missed[#poll_missed + 1] = addr
    return nil
end

-- Count this poll's misses, if anything answered, and start the next poll.
local function settle_poll()
    if poll_answered then
        for _, addr in ipairs(poll_missed) do
            local failures = (read_failures[addr] or 0) + 1
            read_failures[addr] = failures
            if failures == GIVE_UP_AFTER then
                host.log("info", string.format(
                    "Solis: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

----------------------------------------------------------------------------
-- What the battery can do now (docs/WRITING-A-DRIVER.md)
--
-- Solis's "RS485_MODBUS RTU Hybrid Inverter Protocol" marks 33143 and 33144
-- "(From BMS)": the charge and discharge current the BMS allows now. They
-- move with temperature and charge level, so they are live limits, unlike
-- 43130/43131, which this driver writes itself.
--
-- They count only while 33160, "Current Battery Model", names a battery
-- maker, so a BMS talks to the inverter. A lead-acid or other BMS-less
-- battery reports 0 A there, and 0 W would read as a battery that may not
-- charge. Solis's map gives 0x0000 "no battery model", 0x0002 / 0x0200
-- "User define" and maker codes for LV (low byte) and HV (high byte).
-- Pho3niX90/solis_modbus lists more makers and puts the generic and
-- lead-acid choices at LV 99-103 and HV 0x6300. So a maker is LV 1-98
-- except 2, or HV 0x0100-0x6200 except 0x0200 with a zero low byte. An
-- unknown code sends no limit rather than a wrong 0 W.
--
-- 33096 is the inverter's probe for a lead-acid battery, not a value from
-- a BMS; a lithium pack's BMS temperature is not in this map. Without the
-- probe it reads 200.2 C (Pho3niX90/solis_modbus#186); the range check
-- drops it. Solis protocol V3.2 adds a BMS temperature at 33043, but it is
-- reserved in the published 2020 map and reads 0.0 when the BMS does not
-- report one, so this driver does not use it.
----------------------------------------------------------------------------

-- A temperature outside -40..100 C or a power outside 0..100 kW is a
-- sentinel or a misread, so it is dropped, never clamped.
local function plausible_temp(c)
    if c == nil or c ~= c then return nil end
    if c < -40 or c > 100 then return nil end
    return c
end

local function plausible_power(w)
    if w == nil or w ~= w then return nil end
    if w < 0 or w > 100000 then return nil end
    return w
end

-- Watts the BMS allows now: its current limit times the battery voltage of
-- this poll. Without a fresh voltage there is no figure.
local function limit_w(amps, volts)
    if amps == nil or volts == nil or volts <= 0 then return nil end
    return plausible_power(amps * volts)
end

-- True when 33160 names a battery maker (see above).
local function battery_maker(model)
    if model == nil then return false end
    if model >= 1 and model <= 98 then return model ~= 2 end
    if model % 256 ~= 0 then return false end
    local hv = math.floor(model / 256)
    return hv >= 1 and hv <= 0x62 and hv ~= 2
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Ginlong Solis")
    if config and type(config) == "table" and tonumber(config.rated_w) then
        rated_power_w = math.floor(tonumber(config.rated_w))
    end
    host.log("info", string.format("Solis: driver_init (rated=%dW)", rated_power_w))
end

----------------------------------------------------------------------------
-- Serial number (best-effort, 33004-33019 ASCII)
----------------------------------------------------------------------------

local function try_read_sn()
    local sn_regs = probe_read(33004, 16, "input")
    if not sn_regs then return end
    local sn = ""
    for i = 1, 16 do
        local hi = math.floor(sn_regs[i] / 256)
        local lo = sn_regs[i] % 256
        if hi > 32 and hi < 127 then sn = sn .. string.char(hi) end
        if lo > 32 and lo < 127 then sn = sn .. string.char(lo) end
    end
    -- Trim whitespace
    sn = sn:gsub("^%s+", ""):gsub("%s+$", "")
    if #sn >= 4 then
        host.set_sn(sn)
        host.log("info", "Solis: SN=" .. sn)
        sn_read = true
    end
end

----------------------------------------------------------------------------
-- Discovery (driver_fingerprint, read-only)
--
-- FTW asks this when a scan finds an open Modbus port. Without the hook a
-- Solis hybrid on port 502 stayed "something FTW does not know yet".
--
-- The serial (33004-33019, ASCII) says the device keeps Solis's 33000 map;
-- the battery block says it is a hybrid: 33133 is battery voltage in
-- 0.1 V and 33139 its state of charge. A string inverter or another
-- device that happens to return text at 33004 has no pack there, so it
-- stays unknown rather than offered this driver. A hybrid with no
-- battery fitted also stays unknown; the owner adds it by hand.
----------------------------------------------------------------------------

local function fingerprint_read(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "input")
    if ok and complete(regs, count) then return regs end
    return nil
end

function driver_fingerprint()
    local sn_regs = fingerprint_read(33004, 16)
    if sn_regs == nil then return nil end
    local sn = ""
    for i = 1, 16 do
        local hi = math.floor(sn_regs[i] / 256)
        local lo = sn_regs[i] % 256
        if hi > 32 and hi < 127 then sn = sn .. string.char(hi) end
        if lo > 32 and lo < 127 then sn = sn .. string.char(lo) end
    end
    sn = string.upper(sn)
    if #sn < 10 or #sn > 20 or sn:find("[^0-9A-Z]") then return nil end

    local bat = fingerprint_read(33133, 7)
    if bat == nil then return nil end
    local volts_tenths, soc = bat[1], bat[7]
    local pack = (volts_tenths >= 200 and volts_tenths <= 8000)
        or (soc >= 1 and soc <= 100)
    if not pack then return nil end

    return true, {
        make = "Ginlong Solis",
        serial = sn,
        confidence = 0.9,
    }
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

local function negate(v)
    if v == nil then return nil end
    return -v
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power answered.
local function poll_once()
    ------------------------------------------------------------------------
    -- PV
    ------------------------------------------------------------------------

    -- PV DC power: 33057-33058, U32 BE, W
    local pvw_regs = probe_read(33057, 2, "input")
    local pv_w
    if pvw_regs then
        pv_w = host.decode_u32_be(pvw_regs[1], pvw_regs[2])
    end

    -- MPPT1 V/A: 33049-33050
    local mppt1_regs = probe_read(33049, 2, "input")
    local mppt1_v, mppt1_a
    if mppt1_regs then
        mppt1_v = mppt1_regs[1] * 0.1
        mppt1_a = mppt1_regs[2] * 0.1
    end

    -- MPPT2 V/A: 33051-33052
    local mppt2_regs = probe_read(33051, 2, "input")
    local mppt2_v, mppt2_a
    if mppt2_regs then
        mppt2_v = mppt2_regs[1] * 0.1
        mppt2_a = mppt2_regs[2] * 0.1
    end

    -- PV lifetime energy: 33029-33030, U32 BE × 1 kWh
    local pvgen_regs = probe_read(33029, 2, "input")
    local pv_gen_wh
    if pvgen_regs then
        pv_gen_wh = host.decode_u32_be(pvgen_regs[1], pvgen_regs[2]) * 1000
    end

    -- Inverter temperature: 33093, I16 × 0.1 C
    local itemp_regs = probe_read(33093, 1, "input")
    local inv_temp
    if itemp_regs then
        inv_temp = plausible_temp(host.decode_i16(itemp_regs[1]) * 0.1)
    end

    if pv_w ~= nil then
        host.emit("pv", {
            w           = -pv_w,  -- negative = generation (site convention)
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            lifetime_wh = pv_gen_wh,
            temp_c      = inv_temp,
        })
    end
    metric("pv_mppt1_v",      mppt1_v)
    metric("pv_mppt1_a",      mppt1_a)
    metric("pv_mppt2_v",      mppt2_v)
    metric("pv_mppt2_a",      mppt2_a)
    metric("inverter_temp_c", inv_temp)

    ------------------------------------------------------------------------
    -- Battery
    ------------------------------------------------------------------------

    -- Voltage: 33133, U16 × 0.1 V
    local bv_regs = probe_read(33133, 1, "input")
    local bat_v
    if bv_regs then
        bat_v = bv_regs[1] * 0.1
    end

    -- Current: 33134, I16 × 0.1 A
    local ba_regs = probe_read(33134, 1, "input")
    local bat_a
    if ba_regs then
        bat_a = host.decode_i16(ba_regs[1]) * 0.1
    end

    -- Direction: 33135, U16 (0=charge, 1=discharge)
    local bdir_regs = probe_read(33135, 1, "input")
    local bat_direction
    if bdir_regs then
        bat_direction = bdir_regs[1]
    end

    -- SoC: 33139, U16 percent (0-100) → fraction (0-1)
    local bsoc_regs = probe_read(33139, 1, "input")
    local bat_soc
    if bsoc_regs then
        bat_soc = bsoc_regs[1] / 100
    end

    -- Power magnitude: 33149-33150, I32 BE, W. Without the direction the
    -- sign is unknown, so there is no battery power.
    local bw_regs = probe_read(33149, 2, "input")
    local bat_w
    if bw_regs and bat_direction ~= nil then
        -- An S6-EH3P already signs this one: discharge is negative there. So
        -- take the size here and the direction from 33135, 1 = discharge.
        bat_w = math.abs(host.decode_i32_be(bw_regs[1], bw_regs[2]))
        if bat_direction == 1 then
            bat_w = -bat_w
        end
    end

    -- Charge energy: 33161-33162, U32 BE × 1 kWh
    local bchg_regs = probe_read(33161, 2, "input")
    local bat_charge_wh
    if bchg_regs then
        bat_charge_wh = host.decode_u32_be(bchg_regs[1], bchg_regs[2]) * 1000
    end

    -- Discharge energy: 33165-33166, U32 BE × 1 kWh
    local bdis_regs = probe_read(33165, 2, "input")
    local bat_discharge_wh
    if bdis_regs then
        bat_discharge_wh = host.decode_u32_be(bdis_regs[1], bdis_regs[2]) * 1000
    end

    -- Battery temperature: 33096, I16 × 0.1 C. The inverter's lead-acid
    -- battery probe, not a BMS value (see above).
    local btemp_regs = probe_read(33096, 1, "input")
    local bat_temp
    if btemp_regs then
        bat_temp = plausible_temp(host.decode_i16(btemp_regs[1]) * 0.1)
    end

    -- BMS charge / discharge current limits: 33143-33144, U16 × 0.1 A,
    -- read with the battery model at 33160 in one 18-register read. They
    -- count only for a battery maker's BMS, and the watts need this poll's
    -- battery voltage; a pack that reports no voltage gets no limit rather
    -- than a 0 W one.
    local fresh_v = bat_v
    local charge_a, discharge_a, charge_w, discharge_w
    local blim_regs = probe_read(33143, 18, "input")
    if blim_regs and battery_maker(blim_regs[18]) then
        charge_a = blim_regs[1] * 0.1
        discharge_a = blim_regs[2] * 0.1
        charge_w = limit_w(charge_a, fresh_v)
        discharge_w = limit_w(discharge_a, fresh_v)
    end

    if bat_w ~= nil then
        host.emit("battery", {
            w            = bat_w,
            v            = bat_v,
            a            = bat_a,
            soc          = bat_soc,
            temp_c       = bat_temp,
            charge_wh    = bat_charge_wh,
            discharge_wh = bat_discharge_wh,
            available_charge_W    = charge_w,
            available_discharge_W = discharge_w,
        })
    end
    metric("battery_dc_v",   bat_v)
    metric("battery_dc_a",   bat_a)
    metric("battery_temp_c", bat_temp)
    if charge_w ~= nil then
        host.emit_metric("battery_charge_limit_a", charge_a)
        host.emit_metric("battery_available_charge_w", charge_w)
    end
    if discharge_w ~= nil then
        host.emit_metric("battery_discharge_limit_a", discharge_a)
        host.emit_metric("battery_available_discharge_w", discharge_w)
    end

    ------------------------------------------------------------------------
    -- Meter (grid connection point)
    ------------------------------------------------------------------------

    -- Per-phase V/A: 33251-33256 (V×0.1, A×0.01 interleaved)
    local mva_regs = probe_read(33251, 6, "input")
    local l1_v, l1_a, l2_v, l2_a, l3_v, l3_a
    if mva_regs then
        l1_v = mva_regs[1] * 0.1
        l1_a = mva_regs[2] * 0.01
        l2_v = mva_regs[3] * 0.1
        l2_a = mva_regs[4] * 0.01
        l3_v = mva_regs[5] * 0.1
        l3_a = mva_regs[6] * 0.01
    end

    -- Per-phase power: 33257-33262, I32 BE each pair
    -- Solis vendor sign: positive = export (out of grid meter).
    -- Site convention: positive = import. Flip sign at the boundary.
    local mpw_regs = probe_read(33257, 6, "input")
    local l1_w, l2_w, l3_w, meter_w
    if mpw_regs then
        l1_w = -host.decode_i32_be(mpw_regs[1], mpw_regs[2])
        l2_w = -host.decode_i32_be(mpw_regs[3], mpw_regs[4])
        l3_w = -host.decode_i32_be(mpw_regs[5], mpw_regs[6])
        meter_w = l1_w + l2_w + l3_w
    end

    -- Frequency: 33282, U16 × 0.01 Hz
    local hz_regs = probe_read(33282, 1, "input")
    local hz
    if hz_regs then
        hz = hz_regs[1] * 0.01
    end

    -- Import: 33283-33284, U32 BE × 0.01 kWh
    local imp_regs = probe_read(33283, 2, "input")
    local import_wh
    if imp_regs then
        import_wh = host.decode_u32_be(imp_regs[1], imp_regs[2]) * 0.01 * 1000
    end

    -- Export: 33285-33286, U32 BE × 0.01 kWh
    local exp_regs = probe_read(33285, 2, "input")
    local export_wh
    if exp_regs then
        export_wh = host.decode_u32_be(exp_regs[1], exp_regs[2]) * 0.01 * 1000
    end

    if meter_w ~= nil then
        host.emit("meter", {
            w         = meter_w,
            l1_w      = l1_w,
            l2_w      = l2_w,
            l3_w      = l3_w,
            l1_v      = l1_v,
            l2_v      = l2_v,
            l3_v      = l3_v,
            l1_a      = l1_a,
            l2_a      = l2_a,
            l3_a      = l3_a,
            hz        = hz,
            import_wh = import_wh,
            export_wh = export_wh,
        })
    end
    metric("meter_l1_w", l1_w)
    metric("meter_l2_w", l2_w)
    metric("meter_l3_w", l3_w)
    metric("meter_l1_v", l1_v)
    metric("meter_l2_v", l2_v)
    metric("meter_l3_v", l3_v)
    metric("meter_l1_a", l1_a)
    metric("meter_l2_a", l2_a)
    metric("meter_l3_a", l3_a)
    metric("grid_hz",    hz)

    -- The serial last, and only once the inverter has answered this poll:
    -- a read that times out makes the host skip the rest of the poll.
    if not sn_read and poll_answered then try_read_sn() end

    return 5000
end

function driver_poll()
    -- Reads made by a command since the last poll do not count.
    poll_answered, poll_missed = false, {}
    local interval = poll_once()
    settle_poll()
    return interval
end

----------------------------------------------------------------------------
-- Control
----------------------------------------------------------------------------

local REG_MODE_BITS       = 43110
local REG_DISCHARGE_POWER = 43129
local REG_CHARGE_LIMIT    = 43130
local REG_DISCHARGE_LIMIT = 43131
local REG_MODE            = 43135
local REG_CHARGE_POWER    = 43136

local MODE_BITS_FORCED       = 96  -- 0b0110_0000 — bits 5+6: forced charge/discharge
local MODE_BITS_SELF_CONSUME = 33  -- 0b0010_0001 — self-consumption + TOU

local MODE_OFF       = 0
local MODE_CHARGE    = 1
local MODE_DISCHARGE = 2

local WRITE_DELAY_MS = 100

-- Write a single holding register and pace the bus so the next write
-- doesn't land inside Solis's NACK window.
local function write_reg(addr, val)
    local err = host.modbus_write(addr, val)
    host.sleep(WRITE_DELAY_MS)
    if err ~= nil and err ~= "" then
        host.log("warn", string.format("Solis: write %d=%d failed: %s",
            addr, val, tostring(err)))
        return false
    end
    return true
end

-- The owner's own operating mode (43110), read before FTW changes it.
local owner_mode_bits = nil

local function read_holding(addr)
    local ok, regs = pcall(host.modbus_read, addr, 1, "holding")
    if ok and regs then return regs[1] end
    return nil
end

-- Lazy init: load per-direction power limits (rated power) the first
-- time we actually need to force the inverter. Cheap to retry after
-- failure because the flag stays false until all writes succeed.
local function initialize_control()
    -- MODE_BITS_FORCED is FTW's own, left by an earlier run.
    local bits = read_holding(REG_MODE_BITS)
    if bits ~= nil and bits ~= MODE_BITS_FORCED then owner_mode_bits = bits end
    if not write_reg(REG_CHARGE_LIMIT,    rated_power_w) then return false end
    if not write_reg(REG_DISCHARGE_LIMIT, rated_power_w) then return false end
    control_initialized = true
    host.log("info", string.format("Solis: control initialized (rated=%dW)",
        rated_power_w))
    return true
end

local function clamp_magnitude(power_w)
    local m = math.abs(power_w)
    if m > rated_power_w then m = rated_power_w end
    return m
end

-- Positive W = charge, negative W = discharge (site convention).
-- Magnitude is clamped to rated power and encoded in 10 W units for
-- both the charge and discharge power registers; the mode register
-- (43135) picks which one the inverter acts on.
local function set_battery_power(power_w)
    if not control_initialized and not initialize_control() then
        host.log("error", "Solis: cannot set power, init failed")
        return false
    end

    local mode = MODE_OFF
    if power_w > 0 then
        mode = MODE_CHARGE
    elseif power_w < 0 then
        mode = MODE_DISCHARGE
    end

    local magnitude_10w = math.floor(clamp_magnitude(power_w) / 10 + 0.5)

    if not write_reg(REG_MODE_BITS,       MODE_BITS_FORCED) then return false end
    if not write_reg(REG_DISCHARGE_POWER, magnitude_10w)    then return false end
    if not write_reg(REG_CHARGE_POWER,    magnitude_10w)    then return false end

    -- For 0 W leave the mode register alone so the inverter stays under
    -- forced control with both limits at 0, instead of drifting back to
    -- self-consumption.
    if mode ~= MODE_OFF then
        if not write_reg(REG_MODE, mode) then return false end
    end

    host.log("debug", string.format("Solis: setpoint %dW (mode=%d, mag10W=%d)",
        power_w, mode, magnitude_10w))
    return true
end

-- Hand the battery back to the inverter. Forced charge or discharge sits in
-- 43135 and holds whatever 43110 says, so it goes off first. Then the owner's
-- own mode comes back, or self-consumption when it is not known. An inverter
-- that FTW does not hold is left as it is: Core asks for this at every start.
-- Clears control_initialized so the next forced setpoint re-writes the
-- per-direction limits.
local function hand_back()
    local bits, forced = read_holding(REG_MODE_BITS), read_holding(REG_MODE)
    local ours = bits == nil or bits == MODE_BITS_FORCED
    if forced ~= MODE_OFF and not write_reg(REG_MODE, MODE_OFF) then
        return false
    end
    if ours and not write_reg(REG_MODE_BITS,
            owner_mode_bits or MODE_BITS_SELF_CONSUME) then
        return false
    end
    control_initialized = false
    host.log("debug", "Solis: the inverter runs the battery itself")
    return true
end

function driver_command(action, power_w, cmd)
    if action == "init" then
        return initialize_control()
    elseif action == "battery" then
        return set_battery_power(power_w or 0)
    elseif action == "curtail" or action == "curtail_disable" then
        -- Solar curtailment is not implemented for Solis (no reliable
        -- export-limit register in Appendix 7); matches Zap reference.
        host.log("warn", "Solis: curtailment not implemented")
        return false
    elseif action == "deinit" then
        return hand_back()
    end
    return false
end

-- Watchdog fallback: on EMS timeout, go back to self-consumption.
function driver_default_mode()
    host.log("info", "Solis: standing down")
    return hand_back()
end

function driver_cleanup()
    -- Best-effort: leave the inverter in autonomous mode on shutdown/reload.
    pcall(hand_back)
    owner_mode_bits = nil
    sn_read = false
    control_initialized = false
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
