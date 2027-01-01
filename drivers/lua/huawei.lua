-- Huawei SUN2000 Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP, ALL HOLDING registers, Big-Endian word order
--
-- Ported from sourceful-hugin/device-support/drivers/lua/huawei.lua
-- for FTW Lua host v2.1.
--
-- Reference: Huawei SUN2000 Modbus Interface Definition
-- (inverter + LUNA2000 battery module via SDongle / embedded Modbus TCP).
-- The battery, limit and control registers below were checked against
-- Huawei's "Solar Inverter Modbus Interface Definitions", issue 02
-- (2021-08-12), issue 05 (2023-02-16) and issue 09 (2025-06-13), table 3-2
-- "Battery Equipment Register". Huawei does not publish that document at a
-- public URL of its own; the copies found were forum uploads, so it is named
-- here instead of in upstream_docs.
--
-- Sign convention (site convention — positive W = INTO the site):
--   pv.w:       always negative (generation)
--   battery.w:  positive = charging, negative = discharging
--   meter.w:    positive = import from grid, negative = export
--
-- Huawei's meter register reports power with the OPPOSITE sign from our
-- convention (positive = export on Huawei), so meter power + per-phase
-- power + per-phase current are all negated at the boundary.
--
-- Control (LUNA2000), from the same table:
--   47075-47076  Maximum charging power     U32 W, RW, range includes 0
--   47077-47078  Maximum discharging power  U32 W, RW, range includes 0
--   47083        Forcible period            U16 minutes, not stored
--   47100        Forcible charge/discharge  0=stop, 1=charge, 2=discharge
--   47246        Forcible setting mode      0=duration
--   47247-47248  Forcible charge power      U32, unit kW gain 1000 (watts)
--   47249-47250  Forcible discharge power   U32, unit kW gain 1000 (watts)
-- Charge and discharge use the forcible sequence. A 0 W command stops
-- forcible mode and writes both ceilings to 0 W so the battery cannot
-- charge or discharge while FTW is holding zero. Stopping forcible mode
-- alone returns the inverter to self-consumption, which is not a hold.
-- UINT32 values need a multi-register write. None of this path has been
-- proved on hardware yet.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "huawei",
  name         = "Huawei SUN2000 Hybrid Inverter",
  manufacturer = "Huawei",
  version      = "2.4.0",
  protocols    = { "modbus" },
  ports        = { 502, 6607 },
  capabilities = { "meter", "pv", "battery" },
  description  = "Huawei SUN2000 hybrid inverter with LUNA2000 battery via Modbus TCP. Battery charge, discharge and a 0 W hold; telemetry still reports PV and battery when no Huawei meter answers.",
  setup_hint   = "Ask your installer to set Modbus TCP on the SDongle to Enable (unrestricted) in FusionSolar.",
  homepage     = "https://solar.huawei.com",
  authors      = { "FTW contributors" },
  tested_models = { "SUN2000L1", "SUN2000-LUNA2000" },
  verification_status = "experimental",
  verification_notes = "Telemetry was ported from a reference implementation. The control path writes Huawei's documented LUNA2000 forcible-charge/discharge registers and holds 0 W by setting maximum charge and discharge power to 0 W, then restoring the ceilings it saved. Synthetic harness tests cover charge, discharge, held zero, default mode, release, refused writes and a missing meter register. No SUN2000/LUNA2000 model or firmware has yet proved held zero or a safe release on hardware.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

local sn_read = false

-- True once energy storage unit 1 has reported a rated charge or discharge
-- power above 0 (37007/37009). Kept for the run, since a rating does not
-- change while the inverter runs; a restart reads it again.
local esu1_rated = false
local rated_charge_w = nil
local rated_discharge_w = nil

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

-- Decode a 10-register ASCII string (20 bytes, big-endian packing).
-- Skips bytes outside printable ASCII.
local function decode_ascii(regs, n)
    local s = ""
    for i = 1, n do
        local hi = math.floor(regs[i] / 256)
        local lo = regs[i] % 256
        if hi > 32 and hi < 127 then s = s .. string.char(hi) end
        if lo > 32 and lo < 127 then s = s .. string.char(lo) end
    end
    return s
end

-- Registers this device has stopped answering.
--
-- The host counts every failed host.modbus_read against the poll whether or
-- not this driver caught the error — "driver_poll: N of M modbus reads
-- failed". So a register retried on every poll costs a failed poll on every
-- poll, and the stale-telemetry watchdog takes the driver offline. The site
-- then reports nothing at all, which is worse than reporting one field less.
--
-- Three attempts absorb a transient blip; after that a register is asked
-- again every five minutes rather than never. Core keeps a poll fresh when
-- the device refuses one read and others answer, so one refused read in sixty
-- polls is cheap, and a register that answers again is back within minutes
-- instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is an inverter asleep, restarting or held by another
-- Modbus client, and says nothing about any one register.
--
-- The Huawei meter power register (37113) is optional. A site whose grid
-- meter is a Sourceful Zap on HAN/P1 has no DTSU666-H, so 37113 never
-- answers. PV and battery still emit. If 37113, PV power and battery power
-- all fail, the driver emits nothing so the watchdog can see a silent
-- inverter.
local GIVE_UP_AFTER = 3
local RETRY_EVERY_MS = 5 * 60 * 1000
local read_failures = {}
local last_try_ms = {}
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
                "Huawei: register %d answers again", addr))
        end
        read_failures[addr] = nil
        return regs
    end
    poll_missed[#poll_missed + 1] = addr
    return nil
end

local function settle_poll()
    if poll_answered then
        for _, addr in ipairs(poll_missed) do
            local failures = (read_failures[addr] or 0) + 1
            read_failures[addr] = failures
            if failures == GIVE_UP_AFTER then
                host.log("info", string.format(
                    "Huawei: register %d did not answer %d times; asking again " ..
                    "every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

-- What the battery can do now (docs/WRITING-A-DRIVER.md). A value outside
-- these bounds is a sentinel or a decoding slip, not a reading, so it is
-- left out rather than sent.
--
-- A temperature in tenths of a degree, as the register holds it. Compared
-- in tenths so -40.0 and 100.0 stay in on any float width.
local function temp_c_from_tenths(tenths)
    if tenths < -400 or tenths > 1000 then return nil end
    return tenths * 0.1
end

local function plausible_power_w(v)
    if v == nil or v ~= v or v < 0 or v > 100000 then return nil end
    return v
end

local function positive_w(v)
    local w = plausible_power_w(v)
    return w ~= nil and w > 0
end

local function write_ok(err)
    return err == nil or err == ""
end

local function first_write_error(...)
    for i = 1, select("#", ...) do
        local err = select(i, ...)
        if not write_ok(err) then return tostring(err) end
    end
    return nil
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

-- Discovery (driver_fingerprint, read-only). FTW asks this when a scan
-- finds an open Modbus port: 502 for a network cable in the inverter, 6607
-- for the Smart Dongle once FusionSolar sets Modbus TCP to Enable
-- (unrestricted). Holding registers 30000-30014 hold the model name in
-- ASCII; a SUN2000 names itself there. Anything else stays unknown.
function driver_fingerprint()
    local ok, regs = pcall(host.modbus_read, 30000, 15, "holding")
    if not ok or not complete(regs, 15) then return nil end
    local model = ""
    for i = 1, 15 do
        local hi = math.floor(regs[i] / 256)
        local lo = regs[i] % 256
        if hi >= 32 and hi < 127 then model = model .. string.char(hi) end
        if lo >= 32 and lo < 127 then model = model .. string.char(lo) end
    end
    model = model:gsub("^%s+", ""):gsub("%s+$", "")
    if model:sub(1, 7) ~= "SUN2000" then return nil end
    return true, {
        make = "Huawei",
        model = model,
        confidence = 0.95,
    }
end

function driver_init(config)
    host.set_make("Huawei")
    host.log("info", "Huawei SUN2000: driver_init")
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

-- Serial number (register 30015, 10 registers, ASCII). FTW Core keys the
-- device on it. Read last in a poll that already answered: a timeout here
-- starts the host's reconnect backoff, which would skip any read after it.
local function read_serial()
    if sn_read then return end
    local sn_regs = probe_read(30015, 10, "holding")
    if sn_regs then
        local sn = decode_ascii(sn_regs, 10)
        if string.len(sn) > 0 then
            host.set_sn(sn)
            sn_read = true
            host.log("info", "Huawei SUN2000: SN=" .. sn)
        end
    end
end

local meter_silent = false

local function note_meter(answered)
    if answered then
        if meter_silent then
            host.log("info", "Huawei: meter power answers again")
            meter_silent = false
        end
        return
    end
    if not meter_silent then
        host.log("info", "Huawei: meter power did not answer; reporting PV and battery without a Huawei meter")
        meter_silent = true
    end
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

local function negate(v)
    if v == nil then return nil end
    return -v
end

local function poll_once()
    -- Liveness: meter power, PV input power, battery power. A site with a
    -- Huawei meter answers 37113. A site whose grid meter is a Zap answers
    -- PV or battery instead. If none of the three answers, emit nothing.
    local mw_regs = probe_read(37113, 2, "holding")
    local meter_w = nil
    if mw_regs then
        meter_w = host.decode_i32_be(mw_regs[1], mw_regs[2])
        note_meter(true)
    end

    -- PV input power is also a liveness read, so ask it before deciding the
    -- inverter is silent.
    local pvw_regs = probe_read(32064, 2, "holding")
    local pv_w = nil
    if pvw_regs then
        pv_w = host.decode_i32_be(pvw_regs[1], pvw_regs[2]) * 0.001 * 1000
    end

    local bw_regs = probe_read(37001, 2, "holding")
    local bat_w = nil
    if bw_regs then
        bat_w = host.decode_i32_be(bw_regs[1], bw_regs[2])
    end

    if mw_regs == nil and pvw_regs == nil and bw_regs == nil then
        note_meter(false)
        return 5000
    end
    if mw_regs == nil then note_meter(false) end

    -- A field whose register did not answer is left out, never sent as 0.

    -- ---- PV ----

    -- PV1 V/A: 32016-32017, I16 × 0.1 V, I16 × 0.01 A
    local pv1_regs = probe_read(32016, 2, "holding")
    local pv1_v, pv1_a = nil, nil
    if pv1_regs then
        pv1_v = host.decode_i16(pv1_regs[1]) * 0.1
        pv1_a = host.decode_i16(pv1_regs[2]) * 0.01
    end

    -- PV2 V/A: 32018-32019, I16 × 0.1 V, I16 × 0.01 A
    local pv2_regs = probe_read(32018, 2, "holding")
    local pv2_v, pv2_a = nil, nil
    if pv2_regs then
        pv2_v = host.decode_i16(pv2_regs[1]) * 0.1
        pv2_a = host.decode_i16(pv2_regs[2]) * 0.01
    end

    -- Inverter internal temperature: 32087, I16 × 0.1 °C. Left out when the
    -- read fails: 0 °C is a reading, not a placeholder.
    local itemp_regs = probe_read(32087, 1, "holding")
    local inv_temp = nil
    if itemp_regs then
        inv_temp = temp_c_from_tenths(host.decode_i16(itemp_regs[1]))
    end

    -- PV lifetime yield: 32106-32107, U32 BE × 0.01 kWh → × 1000 for Wh
    local yield_regs = probe_read(32106, 2, "holding")
    local pv_gen_wh = nil
    if yield_regs then
        pv_gen_wh = host.decode_u32_be(yield_regs[1], yield_regs[2]) * 0.01 * 1000
    end

    -- ---- Battery ----

    -- Battery power: 37001-37002, I32 BE, watts
    -- Huawei sign: positive = charging, negative = discharging (matches site convention).

    -- Battery bus voltage: 37003, U16 × 0.1 V
    local bv_regs = probe_read(37003, 1, "holding")
    local bat_v = nil
    if bv_regs then
        bat_v = bv_regs[1] * 0.1
    end

    -- Battery SoC: 37004, U16 × 0.1 percent (convert to 0-1 fraction).
    local bsoc_regs = probe_read(37004, 1, "holding")
    local bat_soc = nil
    if bsoc_regs then
        bat_soc = bsoc_regs[1] * 0.1 / 100
    end

    -- Battery current: 37021, I16 × 0.1 A
    local ba_regs = probe_read(37021, 1, "holding")
    local bat_a = nil
    if ba_regs then
        bat_a = host.decode_i16(ba_regs[1]) * 0.1
    end

    -- Is a battery fitted? A SUN2000 with no LUNA2000 may still answer the
    -- battery registers, with 0, so an answer alone proves nothing. Its
    -- temperature would then read 0 °C and its limits 0 W, "may not charge
    -- now". 37007-37008 "[Energy storage unit 1] Rated charge power" and
    -- 37009-37010 "Rated discharge power" (U32 BE, W) say whether a unit is
    -- there: a rating above 0 does. Until one is seen it is read on each poll
    -- the battery answers, so a pack found late is picked up.
    -- Only unit 1 is read, as for power and SoC above; a second unit
    -- (37700-37755) is not.
    if not esu1_rated and (bw_regs or bsoc_regs) then
        local rated_regs = probe_read(37007, 4, "holding")
        if rated_regs then
            local charge_rating = host.decode_u32_be(rated_regs[1], rated_regs[2])
            local discharge_rating = host.decode_u32_be(rated_regs[3], rated_regs[4])
            if positive_w(charge_rating) then rated_charge_w = charge_rating end
            if positive_w(discharge_rating) then rated_discharge_w = discharge_rating end
            esu1_rated = rated_charge_w ~= nil or rated_discharge_w ~= nil
        end
    end

    -- Battery temperature: 37022, I16 × 0.1 °C, "[Energy storage unit 1]
    -- battery temperature" -- the LUNA2000's own value, not the inverter's.
    -- Left out when the read fails or no unit is fitted: 0 °C looks like a
    -- cold battery.
    -- Per-pack maximum and minimum temperatures are documented too
    -- (38452-38463, I16 × 0.1 °C, two per pack for three packs on each of two
    -- ESUs), but Huawei does not say what a pack slot with no pack answers,
    -- so they are not read: a 0 there would pass for a real cell reading.
    local bat_temp = nil
    if esu1_rated then
        local btemp_regs = probe_read(37022, 1, "holding")
        if btemp_regs then
            bat_temp = temp_c_from_tenths(host.decode_i16(btemp_regs[1]))
        end
    end

    -- What the battery may charge and discharge at now:
    -- 37046-37047 "[Energy storage] Maximum charge power" and 37048-37049
    -- "Maximum discharge power", U32 BE, W, read-only. Huawei defines each as
    -- the smaller of the inverter's and the connected ESU's charge/discharge
    -- capability, and keeps the ESU's rated charge/discharge power apart at
    -- 37007/37009. It does not say whether the value follows the BMS (for a
    -- cold or full pack), and no one has seen it move on hardware: it is the
    -- device's own limit, not shown to be live. If a site shows it flat while
    -- the battery is held back, it is a rating and does not belong in
    -- available_*.
    -- Read only when unit 1 is fitted (above), so a SUN2000 with no LUNA2000
    -- never reports "may not charge now" for a battery it does not have.
    local avail_charge_w, avail_discharge_w = nil, nil
    if esu1_rated then
        local lim_regs = probe_read(37046, 4, "holding")
        if lim_regs then
            avail_charge_w = plausible_power_w(
                host.decode_u32_be(lim_regs[1], lim_regs[2]))
            avail_discharge_w = plausible_power_w(
                host.decode_u32_be(lim_regs[3], lim_regs[4]))
        end
    end

    -- Battery charge/discharge lifetime energy: 37066-37069, U32 BE × 0.01 kWh pairs.
    local benergy_regs = probe_read(37066, 4, "holding")
    local bat_charge_wh, bat_discharge_wh = nil, nil
    if benergy_regs then
        bat_charge_wh    = host.decode_u32_be(benergy_regs[1], benergy_regs[2]) * 0.01 * 1000
        bat_discharge_wh = host.decode_u32_be(benergy_regs[3], benergy_regs[4]) * 0.01 * 1000
    end

    -- Fresh control registers, so Core can compare a command with what the
    -- inverter latched. Left out when a read fails.
    local setpoint_w = nil
    if esu1_rated then
        local force_regs = probe_read(47100, 1, "holding")
        local ceil_regs = probe_read(47075, 4, "holding")
        if force_regs and ceil_regs then
            local forcible = force_regs[1]
            local max_charge = host.decode_u32_be(ceil_regs[1], ceil_regs[2])
            local max_discharge = host.decode_u32_be(ceil_regs[3], ceil_regs[4])
            if forcible == 1 then
                local p_regs = probe_read(47247, 2, "holding")
                if p_regs then
                    setpoint_w = host.decode_u32_be(p_regs[1], p_regs[2])
                end
            elseif forcible == 2 then
                local p_regs = probe_read(47249, 2, "holding")
                if p_regs then
                    setpoint_w = -host.decode_u32_be(p_regs[1], p_regs[2])
                end
            elseif forcible == 0 and max_charge == 0 and max_discharge == 0 then
                setpoint_w = 0
            end
        end
    end

    -- ---- Meter ----
    -- The rest of the Huawei meter block is asked only when 37113 answered.
    -- A meterless inverter would otherwise pay a failed read for every
    -- phase register on every poll until each one settled.

    local l1_v, l2_v, l3_v = nil, nil, nil
    local l1_a, l2_a, l3_a = nil, nil, nil
    local hz = nil
    local export_wh, import_wh = nil, nil
    local l1_w, l2_w, l3_w = nil, nil, nil
    if mw_regs then
        -- Per-phase voltage: 37101-37106, I32 BE × 0.1 pairs (L1 V, L2 V, L3 V)
        local lv_regs = probe_read(37101, 6, "holding")
        if lv_regs then
            l1_v = host.decode_i32_be(lv_regs[1], lv_regs[2]) * 0.1
            l2_v = host.decode_i32_be(lv_regs[3], lv_regs[4]) * 0.1
            l3_v = host.decode_i32_be(lv_regs[5], lv_regs[6]) * 0.1
        end

        -- Per-phase current: 37107-37112, I32 BE × 0.01 pairs (L1 A, L2 A, L3 A)
        local la_regs = probe_read(37107, 6, "holding")
        if la_regs then
            l1_a = host.decode_i32_be(la_regs[1], la_regs[2]) * 0.01
            l2_a = host.decode_i32_be(la_regs[3], la_regs[4]) * 0.01
            l3_a = host.decode_i32_be(la_regs[5], la_regs[6]) * 0.01
        end

        -- Grid frequency: 37118, I16 × 0.01 Hz
        local hz_regs = probe_read(37118, 1, "holding")
        if hz_regs then
            hz = host.decode_i16(hz_regs[1]) * 0.01
        end

        -- Export/Import lifetime energy: 37119-37122, I32 BE × 0.01 kWh pairs
        local energy_regs = probe_read(37119, 4, "holding")
        if energy_regs then
            export_wh = host.decode_i32_be(energy_regs[1], energy_regs[2]) * 0.01 * 1000
            import_wh = host.decode_i32_be(energy_regs[3], energy_regs[4]) * 0.01 * 1000
        end

        -- Per-phase power: 37132-37137, I32 BE pairs, watts (Huawei sign).
        local lpw_regs = probe_read(37132, 6, "holding")
        if lpw_regs then
            l1_w = host.decode_i32_be(lpw_regs[1], lpw_regs[2])
            l2_w = host.decode_i32_be(lpw_regs[3], lpw_regs[4])
            l3_w = host.decode_i32_be(lpw_regs[5], lpw_regs[6])
        end
    end

    -- ---- Emit what answered ----

    -- PV telemetry (site convention: generation is negative). Sent only when
    -- the PV input power answered: 0 W would read as panels in the dark.
    if pv_w ~= nil then
        host.emit("pv", {
            w           = -pv_w,
            mppt1_v     = pv1_v,
            mppt1_a     = pv1_a,
            mppt2_v     = pv2_v,
            mppt2_a     = pv2_a,
            lifetime_wh = pv_gen_wh,
            temp_c      = inv_temp,
        })
    end
    metric("pv_mppt1_v",      pv1_v)
    metric("pv_mppt1_a",      pv1_a)
    metric("pv_mppt2_v",      pv2_v)
    metric("pv_mppt2_a",      pv2_a)
    metric("inverter_temp_c", inv_temp)

    -- Battery telemetry, sent only when battery power answered: 0 W and 0 %
    -- would read as an empty battery the planner could dispatch into. A
    -- field set to nil is left out of the table.
    if bat_w ~= nil then
        host.emit("battery", {
            w                     = bat_w,
            v                     = bat_v,
            a                     = bat_a,
            soc                   = bat_soc,
            temp_c                = bat_temp,
            charge_wh             = bat_charge_wh,
            discharge_wh          = bat_discharge_wh,
            available_charge_W    = avail_charge_w,
            available_discharge_W = avail_discharge_w,
            setpoint_w            = setpoint_w,
        })
    end
    metric("battery_dc_v",    bat_v)
    metric("battery_dc_a",    bat_a)
    metric("battery_temp_c", bat_temp)
    metric("battery_available_charge_w", avail_charge_w)
    metric("battery_available_discharge_w", avail_discharge_w)

    -- Negate meter power + per-phase power + per-phase current to site convention
    -- (positive = import from grid). Emitted only when 37113 answered: a
    -- fabricated meter reading would hide a Zap that is the real site meter.
    if meter_w ~= nil then
        host.emit("meter", {
            w         = -meter_w,
            l1_w      = negate(l1_w),
            l2_w      = negate(l2_w),
            l3_w      = negate(l3_w),
            l1_v      = l1_v,
            l2_v      = l2_v,
            l3_v      = l3_v,
            l1_a      = negate(l1_a),
            l2_a      = negate(l2_a),
            l3_a      = negate(l3_a),
            hz        = hz,
            import_wh = import_wh,
            export_wh = export_wh,
        })
        metric("meter_l1_w", negate(l1_w))
        metric("meter_l2_w", negate(l2_w))
        metric("meter_l3_w", negate(l3_w))
        metric("meter_l1_v", l1_v)
        metric("meter_l2_v", l2_v)
        metric("meter_l3_v", l3_v)
        metric("meter_l1_a", negate(l1_a))
        metric("meter_l2_a", negate(l2_a))
        metric("meter_l3_a", negate(l3_a))
        metric("grid_hz",    hz)
    end

    if poll_answered then read_serial() end

    return 5000
end

function driver_poll()
    poll_answered, poll_missed = false, {}
    local interval = poll_once()
    settle_poll()
    return interval
end

----------------------------------------------------------------------------
-- Battery control
----------------------------------------------------------------------------

local REG_MAX_CHARGE      = 47075
local REG_MAX_DISCHARGE   = 47077
local REG_FORCE_PERIOD    = 47083
local REG_FORCIBLE        = 47100
local REG_FORCE_KIND      = 47246
local REG_FORCE_CHARGE    = 47247
local REG_FORCE_DISCHARGE = 47249

local FORCE_STOP      = 0
local FORCE_CHARGE    = 1
local FORCE_DISCHARGE = 2
local FORCE_BY_TIME   = 0
local FORCE_MINUTES   = 1440

local WRITE_ATTEMPTS = 3
local STAND_DOWN_RETRY_MS = 60 * 1000

local owner_max_charge_w = nil
local owner_max_discharge_w = nil
local ceilings_held = false
local commanded = false
local write_failures = 0
local stood_down = false
local stand_down_try_ms = nil

local function write_u16(addr, value)
    return host.modbus_write(addr, value)
end

-- UINT32 holding values occupy two registers, high word first. Huawei's
-- 32-bit battery settings are written as a block, not as two single writes.
local function write_u32(addr, value)
    value = math.floor(math.abs(value))
    local hi = math.floor(value / 65536)
    local lo = value % 65536
    return host.modbus_write_multi(addr, { hi, lo })
end

local function read_u32(addr)
    local ok, regs = pcall(host.modbus_read, addr, 2, "holding")
    if not ok or not complete(regs, 2) then return nil end
    return host.decode_u32_be(regs[1], regs[2])
end

local function read_u16(addr)
    local ok, regs = pcall(host.modbus_read, addr, 1, "holding")
    if not ok or not complete(regs, 1) then return nil end
    return regs[1]
end

local function note_write(err)
    if write_ok(err) then
        write_failures = 0
        return
    end
    write_failures = write_failures + 1
end

local function battery_present()
    if esu1_rated then return true end
    local ok, regs = pcall(host.modbus_read, 37007, 4, "holding")
    if not ok or not complete(regs, 4) then return false end
    local charge_rating = host.decode_u32_be(regs[1], regs[2])
    local discharge_rating = host.decode_u32_be(regs[3], regs[4])
    if positive_w(charge_rating) then rated_charge_w = charge_rating end
    if positive_w(discharge_rating) then rated_discharge_w = discharge_rating end
    esu1_rated = rated_charge_w ~= nil or rated_discharge_w ~= nil
    return esu1_rated
end

-- Save the ceilings the owner (or installer) had before FTW wrote them.
-- A leftover 0 W hold from an earlier run is not an owner setting.
local function remember_owner_ceilings()
    if owner_max_charge_w ~= nil and owner_max_discharge_w ~= nil then
        return true
    end
    local charge = read_u32(REG_MAX_CHARGE)
    local discharge = read_u32(REG_MAX_DISCHARGE)
    if charge == nil or discharge == nil then return false end
    if charge > 0 then owner_max_charge_w = charge end
    if discharge > 0 then owner_max_discharge_w = discharge end
    if owner_max_charge_w == nil then
        owner_max_charge_w = rated_charge_w
    end
    if owner_max_discharge_w == nil then
        owner_max_discharge_w = rated_discharge_w
    end
    return owner_max_charge_w ~= nil and owner_max_discharge_w ~= nil
end

local function restore_target_ceilings()
    local charge = owner_max_charge_w or rated_charge_w
    local discharge = owner_max_discharge_w or rated_discharge_w
    return charge, discharge
end

local function restore_ceilings()
    local charge, discharge = restore_target_ceilings()
    if charge == nil or discharge == nil then
        if not remember_owner_ceilings() then
            -- Last resort after a restart that found a leftover 0 W hold:
            -- put back the unit rating so the battery is not stranded.
            if not battery_present() then return "no battery rating to restore" end
            charge, discharge = rated_charge_w, rated_discharge_w
        else
            charge, discharge = restore_target_ceilings()
        end
    end
    if charge == nil or discharge == nil then
        return "cannot restore charge and discharge ceilings"
    end
    local err = first_write_error(
        write_u32(REG_MAX_CHARGE, charge),
        write_u32(REG_MAX_DISCHARGE, discharge))
    if err then return err end
    ceilings_held = false
    return nil
end

local function clamp_power(power_w, ceiling)
    local watts = math.floor(math.abs(power_w))
    if ceiling ~= nil and watts > ceiling then watts = math.floor(ceiling) end
    -- Never write more than Core asked for.
    local asked = math.floor(math.abs(power_w))
    if watts > asked then watts = asked end
    return watts
end

local function stop_forcible()
    return write_u16(REG_FORCIBLE, FORCE_STOP)
end

local function set_held_zero()
    if not remember_owner_ceilings() then
        host.log("warn", "Huawei: 0 W hold refused — charge/discharge ceilings did not answer")
        return false
    end
    local err = first_write_error(
        stop_forcible(),
        write_u32(REG_MAX_CHARGE, 0),
        write_u32(REG_MAX_DISCHARGE, 0))
    note_write(err)
    if err then
        host.log("warn", "Huawei: 0 W hold write failed: " .. err)
        return false
    end
    ceilings_held = true
    commanded = true
    stood_down = false
    local forcible = read_u16(REG_FORCIBLE)
    local charge = read_u32(REG_MAX_CHARGE)
    local discharge = read_u32(REG_MAX_DISCHARGE)
    if forcible ~= nil and forcible ~= FORCE_STOP then
        host.log("warn", "Huawei: forcible mode still running after 0 W hold")
        return false
    end
    if charge ~= nil and charge ~= 0 then
        host.log("warn", "Huawei: max charge power not latched at 0 W")
        return false
    end
    if discharge ~= nil and discharge ~= 0 then
        host.log("warn", "Huawei: max discharge power not latched at 0 W")
        return false
    end
    host.log("debug", "Huawei: holding battery at 0 W")
    return true
end

local function start_forcible(direction, watts)
    if ceilings_held or (owner_max_charge_w ~= nil) then
        local restore_err = restore_ceilings()
        if restore_err then
            host.log("warn", "Huawei: could not restore ceilings before forcible command: " .. restore_err)
            return false
        end
    end
    local power_reg = direction == FORCE_CHARGE and REG_FORCE_CHARGE or REG_FORCE_DISCHARGE
    local err = first_write_error(
        write_u32(power_reg, watts),
        write_u16(REG_FORCE_KIND, FORCE_BY_TIME),
        write_u16(REG_FORCE_PERIOD, FORCE_MINUTES),
        write_u16(REG_FORCIBLE, direction))
    note_write(err)
    if err then
        host.log("warn", "Huawei: forcible command write failed: " .. err)
        return false
    end
    commanded = true
    stood_down = false
    local forcible = read_u16(REG_FORCIBLE)
    local latched = read_u32(power_reg)
    if forcible ~= nil and forcible ~= direction then
        host.log("warn", "Huawei: forcible mode not latched")
        return false
    end
    if latched ~= nil and math.abs(latched - watts) > 10 then
        host.log("warn", string.format(
            "Huawei: forcible power not latched (got %dW want %dW)", latched, watts))
        return false
    end
    host.log("debug", string.format("Huawei: force %s %dW",
        direction == FORCE_CHARGE and "charge" or "discharge", watts))
    return true
end

local function set_battery_power(power_w)
    if type(power_w) ~= "number" then
        host.log("warn", "Huawei: battery command refused — power_w is missing")
        return false
    end
    if not battery_present() then
        host.log("warn", "Huawei: battery command refused — no LUNA2000 rating answered")
        return false
    end
    if power_w > 0 then
        local ceiling = owner_max_charge_w or rated_charge_w
        return start_forcible(FORCE_CHARGE, clamp_power(power_w, ceiling))
    elseif power_w < 0 then
        local ceiling = owner_max_discharge_w or rated_discharge_w
        return start_forcible(FORCE_DISCHARGE, clamp_power(power_w, ceiling))
    end
    return set_held_zero()
end

-- Hand the battery back to the inverter. Stop any forcible run and put
-- back the ceilings FTW wrote. Working mode is left as the owner set it.
local function hand_back()
    local err = stop_forcible()
    if ceilings_held or commanded then
        local restore_err = restore_ceilings()
        err = first_write_error(err, restore_err)
    else
        -- A previous run may have left a 0 W hold. Restore only when both
        -- ceilings currently read 0 and a battery is fitted.
        local charge = read_u32(REG_MAX_CHARGE)
        local discharge = read_u32(REG_MAX_DISCHARGE)
        if charge == 0 and discharge == 0 and battery_present() then
            local restore_err = restore_ceilings()
            err = first_write_error(err, restore_err)
        end
    end
    note_write(err)
    if err then
        host.log("warn", "Huawei: release write failed: " .. tostring(err))
        return false
    end
    ceilings_held = false
    host.log("debug", "Huawei: handed the battery back")
    return true
end

function driver_command(action, power_w, cmd)
    if action == "init" then
        return true
    elseif action == "battery" then
        return set_battery_power(power_w)
    elseif action == "deinit" then
        return hand_back()
    elseif action == "curtail" or action == "curtail_disable" then
        host.log("warn", "Huawei: PV curtailment is not implemented")
        return false
    end
    return false
end

-- Watchdog, lease expiry and shutdown. A device FTW never steered and that
-- refuses the release is reported as held after three refusals. Once FTW
-- has written, a refused stand-down returns false and is retried at most
-- once a minute.
function driver_default_mode()
    if stood_down then return true end
    if write_failures >= WRITE_ATTEMPTS and not commanded then
        return true
    end
    if commanded then
        local now = host.millis()
        if stand_down_try_ms and now - stand_down_try_ms < STAND_DOWN_RETRY_MS then
            return false
        end
        stand_down_try_ms = now
    end
    host.log("info", "Huawei: standing down to self-consumption")
    if hand_back() then
        stood_down = true
        commanded = false
        stand_down_try_ms = nil
        write_failures = 0
        return true
    end
    if not commanded and write_failures >= WRITE_ATTEMPTS then
        return true
    end
    return false
end

-- The owner removed or disabled the driver. Put back the ceilings FTW
-- saved, or the unit rating if a leftover 0 W hold is still in place.
function driver_release()
    stood_down = false
    local ok = hand_back()
    if ok then
        commanded = false
        stood_down = true
    end
    return ok
end

function driver_cleanup()
    pcall(hand_back)
    sn_read = false
    esu1_rated = false
    rated_charge_w = nil
    rated_discharge_w = nil
    owner_max_charge_w = nil
    owner_max_discharge_w = nil
    ceilings_held = false
    commanded = false
    write_failures = 0
    stood_down = false
    stand_down_try_ms = nil
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
    meter_silent = false
end
