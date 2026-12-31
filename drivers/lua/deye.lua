-- Deye Hybrid Inverter Driver
-- Ported from sourceful-hugin/device-support/drivers/lua/deye.lua
-- Emits: PV, Battery, Meter telemetry + battery control
-- Protocol: Modbus TCP (holding registers throughout)
-- Byte order: Little-Endian for multi-register U32 values

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "deye",
  name         = "Deye hybrid inverter",
  manufacturer = "Deye",
  version      = "2.3.0",
  protocols    = { "modbus" },
  measurement_version = 1,
  capabilities = { "meter", "pv", "battery" },
  description  = "Deye SUN three-phase hybrid inverters via Modbus. Detects LV vs HV battery from register 0. A single-phase hybrid keeps its values elsewhere and is not supported yet.",
  homepage     = "https://www.deyeinverter.com",
  authors      = { "FTW contributors" },
  tested_models = { "SUN-SG04LP3" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}
--
-- Register conventions (all holding, FC 0x03/0x06):
--   0        : device type code. High byte == 6 → HV battery variant.
--              0x0005/0x0500 = LV three-phase hybrid, 0x0006 = HV
--              three-phase hybrid (ha-solarman deye_p3.yaml).
--   3-7      : serial number, packed 2 bytes/register, big-endian within each word.
--   20-21    : rated power, U32 LE × 0.1 kW
--   141      : energy management mode (0=Selling First, 1=Zero Export To Load,
--              2=Zero Export To CT, 3=External EMS / forced)
--   143      : grid-charge enable (bit 0)
--   144      : power limit for forced charge/discharge (W)
--   111      : battery operation mode: 0 = by voltage, 1 = by capacity
--              (lithium with a BMS link), 2 = no battery
--   212-213  : BMS charge / discharge current limit, U16, A
--   217      : BMS battery temperature, U16, actual C = (val - 1000) / 10
--   516-519  : battery charge/discharge energy counters, U32 LE × 0.1 kWh
--   522-525  : grid import/export energy, U32 LE × 0.1 kWh
--   534-535  : total PV generation, U32 LE × 0.1 kWh
--   541      : heatsink temperature, U16, actual C = (val - 1000) / 10
--   587-591  : battery V/SoC/power/current
--   598-612  : per-phase V/current, grid frequency
--   619, 622 : total + per-phase meter power (I16, W)
--   672-679  : PV power + MPPT V/A
--
-- Sign convention (site view, see docs/site-convention.md):
--   pv.w      : always negative (generation flowing into the site)
--   battery.w : positive = charging, negative = discharging
--   meter.w   : positive = importing, negative = exporting

PROTOCOL = "modbus"

-- Cached across polls
local is_hv = false
-- Register 0; nil until it answers.
local device_type = nil
-- Logged once when register 0 is given up and LV is assumed.
local lv_assumed = false
local single_phase_logged = false
local sn_read = false
local control_initialized = false
local rated_power_w = 0
-- True once config.rated_w or registers 20-21 set rated_power_w.
local rated_power_read = false
-- Grid → battery charge current cap (reg 128). Sized to the install's main
-- fuse / grid subscription, not the battery's max charge rate. Overridable
-- via config.max_grid_charge_a; default 31 A matches Zap's init profile.
local grid_charge_current_a = 31
-- These limits are read during driver_init(), so their declarations must be
-- above that function. Declaring them near the command helpers made init see
-- nil globals instead of the intended driver-local defaults.
local soc_max = 100
local soc_min = 20

-- Registers this device has stopped answering.
--
-- The host counts every failed host.modbus_read against the poll whether or
-- not this driver caught the error — "driver_poll: N of M modbus reads
-- failed". So a register retried on every poll costs a failed read on every
-- poll. Three tries absorb a transient blip; after that a register is asked
-- again every five minutes rather than never. Core keeps a poll fresh when
-- the device refuses one read and others answer, so one refused read in
-- sixty polls is cheap, and a register that answers again is back within
-- minutes instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is an inverter asleep, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the inverter up on the first poll it answers. Core
-- reloads a driver with nothing left to read only if an earlier read had
-- succeeded, so giving up during such a start silenced the driver until
-- restart.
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
                "Deye: register %d answers again", addr))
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
                    "Deye: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

----------------------------------------------------------------------------
-- What the battery can do now (docs/WRITING-A-DRIVER.md)
----------------------------------------------------------------------------
--
-- Sources, read for addresses and scales only: kellerza/sunsynk
-- definitions/three_phase_common.py and davidrapan/ha-solarman
-- inverter_definitions/deye_p3.yaml, which cites Deye's MODBUS RTU
-- V105.1 and V104.3 documents. Both cover the three-phase hybrids only, so
-- the BMS reads below are made only for those device type codes.
--
-- 212 and 213 are the BMS charge and discharge current limits in whole
-- amps, for LV and HV alike. Both sources name them a BMS limit; neither
-- says how often the BMS changes them, and the Deye documents themselves
-- were not checked. The limits are reported only while register 111 says
-- the battery runs on its BMS: with a lead-acid bank or no battery there is
-- no BMS behind them. 218 and 219 ("BMS max charge/discharge current") are
-- not read: no source says they are live.
local REG_BATTERY_OPERATION = 111
local BATTERY_BY_BMS        = 1
local REG_BMS_LIMIT_A       = 212   -- 212 charge, 213 discharge
-- Register 111 is a setting, so a read a minute is enough.
local BATTERY_MODE_EVERY_POLLS = 12
-- Register 111 has its own retry instead of probe_read's: three misses
-- there last until restart, so a few timeouts at start-up would turn the
-- limits off for good. After three misses in a row it is asked again every
-- BATTERY_MODE_RETRY_POLLS polls (five minutes at the 5 s poll), which
-- costs one failed read per retry on a unit that never answers.
local BATTERY_MODE_RETRY_POLLS = 60
-- true / false once register 111 has answered; nil before.
local battery_uses_bms = nil
local polls_until_mode_read = 0
local battery_mode_misses = 0

local function read_battery_mode()
    local ok, regs = pcall(host.modbus_read, REG_BATTERY_OPERATION, 1, "holding")
    if ok and regs and regs[1] ~= nil then return regs[1] end
    return nil
end

local TEMP_MIN_C, TEMP_MAX_C = -40, 100
local POWER_MAX_W = 100000
-- No home battery's BMS allows more than this. A larger value is a
-- sentinel or a misread, not a current.
local LIMIT_MAX_A = 1000

local function three_phase_hybrid()
    return device_type == 0x0005 or device_type == 0x0500
        or device_type == 0x0006
end

-- Deye stores temperatures as (C * 10) + 1000.
local function offset_temp(raw)
    local c = (raw - 1000) / 10
    if c < TEMP_MIN_C or c > TEMP_MAX_C then return nil end
    return c
end

local function limit_amps(raw)
    if raw == nil or raw > LIMIT_MAX_A then return nil end
    return raw
end

-- Amps to watts at the battery voltage read in the same poll.
local function limit_watts(amps, volts)
    if amps == nil or volts == nil or volts <= 0 then return nil end
    local w = amps * volts
    if w < 0 or w > POWER_MAX_W then return nil end
    return w
end

-- Register 0 sets the scale of PV power, battery voltage and battery power,
-- and of the power registers control writes. Strict HV detect: raw value 6
-- is the HV variant per Deye protocol docs. Earlier ports also accepted the
-- value in the high byte, but the Zap reference on real hardware uses
-- strict equality and we match that to avoid false HV positives on LV units.
local function set_device_type(val)
    device_type = val
    is_hv = (val == 6)
    host.log("info", string.format("Deye: device type 0x%04x (%s battery)",
        val, is_hv and "HV" or "LV"))
end

-- A single-phase hybrid (SG0xLP1) has battery, solar and settings at other
-- registers (ha-solarman deye_hybrid.yaml). What sits at the ones below means
-- something else there, so it is neither read nor written.
local function single_phase()
    return device_type == 0x0003 or device_type == 0x0300
end

-- Whether the scale is known. A unit that never answers register 0 is taken
-- as LV once that register has missed three times on an inverter that
-- answers otherwise, as releases before 2.2.1 did straight away.
local function scale_known()
    return device_type ~= nil or (read_failures[0] or 0) >= GIVE_UP_AFTER
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

-- U32 LE in tenths of a kilo-unit (0.1 kWh, 0.1 kW), as Wh or W.
local function tenths_kilo(regs)
    if regs == nil then return nil end
    return host.decode_u32_le(regs[1], regs[2]) * 0.1 * 1000
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Deye")

    local mode_regs = probe_read(0, 1, "holding")
    if mode_regs then
        set_device_type(mode_regs[1])
    else
        host.log("warn", "Deye: device type did not answer; asking on each " ..
            "poll, PV and battery wait for it")
    end

    -- Rated power drives curtailment ceiling and the init profile's max-sell
    -- register. Prefer an operator-supplied value from YAML, else pull the
    -- device-reported rating from regs 20-21 (U32 LE × 0.1 kW), else default.
    if config and type(config) == "table" and tonumber(config.rated_w) then
        rated_power_w = math.floor(tonumber(config.rated_w))
        rated_power_read = true
    else
        local rated_regs = probe_read(20, 2, "holding")
        if rated_regs then
            rated_power_w = math.floor(
                host.decode_u32_le(rated_regs[1], rated_regs[2]) * 0.1 * 1000)
            rated_power_read = rated_power_w > 0
        end
    end
    if rated_power_w <= 0 then rated_power_w = 5000 end

    if config and type(config) == "table" and tonumber(config.max_grid_charge_a) then
        local a = math.floor(tonumber(config.max_grid_charge_a))
        if a < 0 then a = 0 end
        if a > 185 then a = 185 end  -- register ceiling per Deye V105.3 spec
        grid_charge_current_a = a
    end

    local function clamp_soc(v)
        v = math.floor(v)
        if v < 0   then v = 0   end
        if v > 100 then v = 100 end
        return v
    end
    if config and type(config) == "table" then
        if tonumber(config.soc_max) then soc_max = clamp_soc(tonumber(config.soc_max)) end
        if tonumber(config.soc_min) then soc_min = clamp_soc(tonumber(config.soc_min)) end
        if soc_min > soc_max then
            host.log("warn", string.format(
                "Deye: soc_min (%d) > soc_max (%d); swapping", soc_min, soc_max))
            soc_min, soc_max = soc_max, soc_min
        end
    end

    host.log("info", string.format(
        "Deye: driver_init (rated=%.0fW, max_grid_charge=%dA, soc=%d..%d)",
        rated_power_w, grid_charge_current_a, soc_min, soc_max))
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

local function read_serial()
    -- Registers 3..7 hold 10 ASCII bytes (2 chars per register, big-endian
    -- within each word).
    local sn_regs = probe_read(3, 5, "holding")
    if not sn_regs then return end
    local sn = ""
    for i = 1, 5 do
        local hi = math.floor(sn_regs[i] / 256)
        local lo = sn_regs[i] % 256
        if hi > 32 and hi < 127 then sn = sn .. string.char(hi) end
        if lo > 32 and lo < 127 then sn = sn .. string.char(lo) end
    end
    if #sn > 0 then
        host.set_sn(sn)
        sn_read = true
    end
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power register answered, and
-- PV and battery only once register 0 says how to scale them.
local function poll_once()
    if device_type == nil then
        local regs = probe_read(0, 1, "holding")
        if regs then set_device_type(regs[1]) end
    end
    if single_phase() then
        if not single_phase_logged then
            single_phase_logged = true
            host.log("warn", "Deye: a single-phase hybrid keeps its values at " ..
                "registers this driver does not know; sending nothing")
        end
        probe_read(0, 1, "holding")    -- the inverter still answers
        return 60000
    end
    local scaled = scale_known()
    if scaled and device_type == nil and not lv_assumed then
        host.log("warn", "Deye: device type does not answer; assuming LV")
        lv_assumed = true
    end

    -- ---- PV ----

    -- PV1-PV4 power: 672-675, U16 each (×1 LV, ×10 HV)
    local pvw_regs = probe_read(672, 4, "holding")
    local pv_total_w = nil
    if pvw_regs and scaled then
        local pv_scale = is_hv and 10 or 1
        pv_total_w = 0
        for i = 1, 4 do
            pv_total_w = pv_total_w + pvw_regs[i] * pv_scale
        end
    end

    -- MPPT1 V/A: 676-677, MPPT2 V/A: 678-679, U16 × 0.1 each
    local m1_regs = probe_read(676, 2, "holding")
    local mppt1_v = m1_regs and m1_regs[1] * 0.1 or nil
    local mppt1_a = m1_regs and m1_regs[2] * 0.1 or nil
    local m2_regs = probe_read(678, 2, "holding")
    local mppt2_v = m2_regs and m2_regs[1] * 0.1 or nil
    local mppt2_a = m2_regs and m2_regs[2] * 0.1 or nil

    -- Total generation: 534-535, U32 LE × 0.1 kWh
    local pv_gen_wh = tenths_kilo(probe_read(534, 2, "holding"))

    -- Rated power: 20-21, U32 LE × 0.1 kW. Also feeds control when neither
    -- config nor the read at init gave it.
    local rated_w = tenths_kilo(probe_read(20, 2, "holding"))
    if rated_w ~= nil and rated_w > 0 and not rated_power_read then
        rated_power_w = math.floor(rated_w)
        rated_power_read = true
        host.log("info", string.format("Deye: rated power %dW", rated_power_w))
    end

    -- Heatsink temperature: 541, U16 offset-encoded like 217. Releases
    -- before 2.2.0 read it as val * 0.1, which is 100 C too high; both open
    -- maps above apply the offset. Left out when the read fails.
    local temp_regs = probe_read(541, 1, "holding")
    local heatsink_c = nil
    if temp_regs then
        heatsink_c = offset_temp(temp_regs[1])
    end

    if pv_total_w ~= nil then
        host.emit("pv", {
            w           = -pv_total_w,  -- negate: PV generation is negative in site convention
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            lifetime_wh = pv_gen_wh,
            rated_w     = rated_w,
            temp_c      = heatsink_c,
        })
    end
    metric("pv_mppt1_v",      mppt1_v)
    metric("pv_mppt1_a",      mppt1_a)
    metric("pv_mppt2_v",      mppt2_v)
    metric("pv_mppt2_a",      mppt2_a)
    metric("inverter_temp_c", heatsink_c)

    -- ---- Battery ----

    -- Battery voltage: 587, U16 (×0.01 LV, ×0.1 HV)
    local bv_regs = probe_read(587, 1, "holding")
    local bat_v = nil
    if bv_regs and scaled then
        bat_v = bv_regs[1] * (is_hv and 0.1 or 0.01)
    end

    -- Battery SoC: 588, U16 percent → 0..1 fraction
    local bsoc_regs = probe_read(588, 1, "holding")
    local bat_soc = bsoc_regs and bsoc_regs[1] / 100 or nil

    -- Battery power: 590, I16 (×1 LV, ×10 HV).  Deye native: positive = charging.
    local bw_regs = probe_read(590, 1, "holding")
    local bat_w = nil
    if bw_regs and scaled then
        bat_w = host.decode_i16(bw_regs[1]) * (is_hv and 10 or 1)
    end

    -- Battery current: 591, I16 × 0.01 A
    local ba_regs = probe_read(591, 1, "holding")
    local bat_a = ba_regs and host.decode_i16(ba_regs[1]) * 0.01 or nil

    -- Battery operation mode, three-phase hybrids only, and only in a poll
    -- where the inverter has answered. A failed read keeps the last answer:
    -- it is a setting, not a measurement. A miss is tried again on the next
    -- poll; after three in a row, every BATTERY_MODE_RETRY_POLLS polls until
    -- it answers.
    if three_phase_hybrid() and poll_answered then
        if polls_until_mode_read <= 0 then
            local mode = read_battery_mode()
            if mode ~= nil then
                battery_uses_bms = (mode == BATTERY_BY_BMS)
                battery_mode_misses = 0
                polls_until_mode_read = BATTERY_MODE_EVERY_POLLS
            else
                battery_mode_misses = battery_mode_misses + 1
                if battery_mode_misses < GIVE_UP_AFTER then
                    polls_until_mode_read = 1
                else
                    polls_until_mode_read = BATTERY_MODE_RETRY_POLLS
                end
            end
        end
        polls_until_mode_read = polls_until_mode_read - 1
    end

    -- BMS temperature: 217, U16 offset-encoded (actual = (val-1000)/10).
    -- Left out when the read fails or the value is out of range, and not
    -- read when register 111 says there is no BMS.
    local bat_temp = nil
    if battery_uses_bms ~= false then
        local btemp_regs = probe_read(217, 1, "holding")
        if btemp_regs then
            bat_temp = offset_temp(btemp_regs[1])
        end
    end

    -- BMS charge / discharge current limits: 212-213, U16, A. Watts use the
    -- battery voltage from 587 above, read in this same poll.
    local charge_limit_a, discharge_limit_a = nil, nil
    if three_phase_hybrid() and battery_uses_bms == true then
        local lim_regs = probe_read(REG_BMS_LIMIT_A, 2, "holding")
        if lim_regs then
            charge_limit_a    = limit_amps(lim_regs[1])
            discharge_limit_a = limit_amps(lim_regs[2])
        end
    end
    local avail_charge_w    = limit_watts(charge_limit_a, bat_v)
    local avail_discharge_w = limit_watts(discharge_limit_a, bat_v)

    -- Battery charge / discharge energy: 516-517 / 518-519, U32 LE × 0.1 kWh
    local bat_charge_wh    = tenths_kilo(probe_read(516, 2, "holding"))
    local bat_discharge_wh = tenths_kilo(probe_read(518, 2, "holding"))

    -- Deye reports positive = charging already, which matches site convention.
    if bat_w ~= nil then
        host.emit("battery", {
            w            = bat_w,
            v            = bat_v,
            a            = bat_a,
            soc          = bat_soc,
            temp_c       = bat_temp,
            charge_wh    = bat_charge_wh,
            discharge_wh = bat_discharge_wh,
            available_charge_W    = avail_charge_w,
            available_discharge_W = avail_discharge_w,
        })
    end
    metric("battery_dc_v",                  bat_v)
    metric("battery_dc_a",                  bat_a)
    metric("battery_temp_c",                bat_temp)
    metric("battery_charge_limit_a",        charge_limit_a)
    metric("battery_discharge_limit_a",     discharge_limit_a)
    metric("battery_available_charge_w",    avail_charge_w)
    metric("battery_available_discharge_w", avail_discharge_w)

    -- ---- Meter ----

    -- Per-phase voltage: 598-600, U16 × 0.1 V
    local lv_regs = probe_read(598, 3, "holding")
    local l1_v, l2_v, l3_v = nil, nil, nil
    if lv_regs then
        l1_v = lv_regs[1] * 0.1
        l2_v = lv_regs[2] * 0.1
        l3_v = lv_regs[3] * 0.1
    end

    -- Grid frequency: 609, U16 × 0.01 Hz
    local hz_regs = probe_read(609, 1, "holding")
    local hz = hz_regs and hz_regs[1] * 0.01 or nil

    -- Per-phase current: 610-612, I16 × 0.01 A
    local la_regs = probe_read(610, 3, "holding")
    local l1_a, l2_a, l3_a = nil, nil, nil
    if la_regs then
        l1_a = host.decode_i16(la_regs[1]) * 0.01
        l2_a = host.decode_i16(la_regs[2]) * 0.01
        l3_a = host.decode_i16(la_regs[3]) * 0.01
    end

    -- Total meter power: 619, I16 W (positive = import, negative = export)
    local tw_regs = probe_read(619, 1, "holding")
    local meter_w = tw_regs and host.decode_i16(tw_regs[1]) or nil

    -- Per-phase power: 622-624, I16 W
    local lw_regs = probe_read(622, 3, "holding")
    local l1_w, l2_w, l3_w = nil, nil, nil
    if lw_regs then
        l1_w = host.decode_i16(lw_regs[1])
        l2_w = host.decode_i16(lw_regs[2])
        l3_w = host.decode_i16(lw_regs[3])
    end

    -- Import / export energy: 522-523 / 524-525, U32 LE × 0.1 kWh
    local import_wh = tenths_kilo(probe_read(522, 2, "holding"))
    local export_wh = tenths_kilo(probe_read(524, 2, "holding"))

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
    if not sn_read and poll_answered then read_serial() end

    return 5000
end

function driver_poll()
    -- Reads made at init or by a command since the last poll do not count.
    poll_answered, poll_missed = false, {}
    local interval = poll_once()
    settle_poll()
    return interval
end

----------------------------------------------------------------------------
-- Battery control
----------------------------------------------------------------------------
--
-- Register map (holding, all FC 0x06):
--   108 : Max battery charge current           (A)
--   109 : Max battery discharge current        (A)
--   128 : Charging current                     (A)
--   129 : Generator charge enable              (0/1)
--   130 : Utility (grid) charge enable         (0/1)
--   141 : Energy management mode
--           0 = Selling First (self-consume)
--           1 = Load First    (self-consume, battery tops up after load)
--           2 = Zero Export To CT
--           3 = External EMS / Forced
--   142 : Limit control
--           0 = enable discharge
--           1 = no CT clamps
--           2 = extraposition enable (forced-setpoint gate)
--   143 : Max sell power                       (W, scaled HV/LV) — also curtail setpoint
--   145 : PV sell enable                       (0/1)
--   146 : Advanced peak-shaving enable
--   148 : TOU timestamp 1
--   149 : TOU timestamp 2
--   154 : Battery output (discharge) power     (W, scaled HV/LV)
--   166 : Battery SoC target                   (percent, 20=min / 100=max)
--   172 : Charge enable                        (3 = grid + PV)
--   178 : Control-board special function       (vendor magic 11816)
--   587 : Battery voltage                      (HV × 0.1 V, LV × 0.01 V)
--
-- HV models encode 10 W per register unit on 143/154; LV models 1 W.
-- Charging is expressed as current on reg 108 (A = W / V).
-- Deye firmware tolerates ≥50 ms between consecutive holding writes.

local REG_MAX_CHARGE_A       = 108
local REG_MAX_DISCHARGE_A    = 109
local REG_CHARGE_CURRENT     = 128
local REG_GEN_CHARGE_ENABLE  = 129
local REG_GRID_CHARGE_ENABLE = 130
local REG_EMS_MODE           = 141
local REG_LIMIT_CONTROL      = 142
local REG_MAX_SELL_POWER     = 143
local REG_PV_SELL_ENABLE     = 145
local REG_PEAK_SHAVING       = 146
local REG_TOU_TS1            = 148
local REG_TOU_TS2            = 149
local REG_DISCHARGE_POWER    = 154
local REG_SOC_TARGET         = 166
local REG_CHARGE_ENABLE      = 172
local REG_SPECIAL_FUNC       = 178
local REG_BATTERY_VOLTAGE    = 587

local EMS_LOAD_FIRST  = 1  -- native self-consumption, battery tops up load
local EMS_EXTERNAL    = 3  -- forced setpoints via reg 108/154

-- SoC targets written to reg 166. Charge commands aim for soc_max,
-- discharge commands floor at soc_min. Defaults match Zap; overridable
-- via config.soc_max / config.soc_min.

local CHARGE_CURRENT_DEFAULT_A = 31  -- matches Zap init profile

local WRITE_DELAY_MS = 50

local function write_reg(addr, val)
    local err = host.modbus_write(addr, val)
    host.sleep(WRITE_DELAY_MS)
    if err ~= nil and err ~= "" then
        host.log("warn", string.format("Deye: write %d=%d failed: %s",
            addr, val, tostring(err)))
        return false
    end
    return true
end

local function write_sequence(writes)
    for i = 1, #writes do
        if not write_reg(writes[i][1], writes[i][2]) then return false end
    end
    return true
end

local function clamp_u16(v)
    if v < 0 then return 0 end
    if v > 65535 then return 65535 end
    return math.floor(v)
end

-- HV registers are in 10 W units; LV in 1 W. Returns the register value.
local function scale_power(watts)
    local abs_w = math.abs(watts)
    if is_hv then abs_w = abs_w / 10 end
    return clamp_u16(abs_w)
end

-- What the owner had before FTW took over, by register, and nil while FTW has
-- not. FTW changes all of these, and the inverter keeps what it is told.
local OWNER_BLOCKS = {
    { REG_EMS_MODE, 9 }, { REG_MAX_CHARGE_A, 2 }, { REG_CHARGE_CURRENT, 3 },
    { REG_DISCHARGE_POWER, 1 }, { REG_SOC_TARGET, 1 }, { REG_CHARGE_ENABLE, 1 },
}
-- Work mode first: that ends a forced order.
local OWNER_WRITES = {
    REG_LIMIT_CONTROL, REG_EMS_MODE, REG_DISCHARGE_POWER,
    REG_CHARGE_ENABLE, REG_GRID_CHARGE_ENABLE, REG_SOC_TARGET,
    REG_MAX_CHARGE_A, REG_MAX_DISCHARGE_A, REG_CHARGE_CURRENT,
    REG_GEN_CHARGE_ENABLE, REG_MAX_SELL_POWER, REG_PV_SELL_ENABLE,
    REG_PEAK_SHAVING, REG_TOU_TS1, REG_TOU_TS2,
}
local owner = nil

local function read_holding(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "holding")
    if ok and complete(regs, count) then return regs end
    return nil
end

-- False when a setting did not answer: FTW takes nothing it cannot give back.
-- EMS_EXTERNAL is FTW's own, left by an earlier run, so what surrounds it is
-- not the owner's.
local function remember_owner()
    if owner then return true end
    local values = {}
    for _, block in ipairs(OWNER_BLOCKS) do
        local regs = read_holding(block[1], block[2])
        if not regs then return false end
        for i = 1, block[2] do values[block[1] + i - 1] = regs[i] end
    end
    if values[REG_EMS_MODE] ~= EMS_EXTERNAL then owner = values end
    return true
end

-- The owner's own current limit protects the battery, so FTW stays within it.
local function owner_limit_a(reg)
    if owner then return owner[reg] end
    return CHARGE_CURRENT_DEFAULT_A
end

local function read_battery_voltage()
    local ok, regs = pcall(host.modbus_read, REG_BATTERY_VOLTAGE, 1, "holding")
    if not (ok and regs) then return nil end
    return regs[1] * (is_hv and 0.1 or 0.01)
end

-- Full init profile (13 writes). Reapplied whenever we re-enter forced
-- mode after a cleanup/default-mode revert so the inverter has a known
-- baseline for charge-current limits, peak-shaving and TOU boundaries.
local function initialize_control()
    -- HV and LV scale the power registers by ten. Until register 0 has
    -- answered (or been given up), a write could be ten times too large.
    if not scale_known() then
        host.log("warn", "Deye: control waits for the device type")
        control_initialized = false
        return false
    end
    if not remember_owner() then
        host.log("warn", "Deye: control waits until the owner's settings have been read")
        return false
    end
    local max_sell = scale_power(rated_power_w)
    local ok = write_sequence({
        { REG_SPECIAL_FUNC,       11816 },
        { REG_MAX_CHARGE_A,       owner_limit_a(REG_MAX_CHARGE_A) },
        { REG_MAX_DISCHARGE_A,    owner_limit_a(REG_MAX_DISCHARGE_A) },
        { REG_CHARGE_CURRENT,     grid_charge_current_a },
        { REG_GEN_CHARGE_ENABLE,  1 },
        { REG_GRID_CHARGE_ENABLE, 1 },
        { REG_EMS_MODE,           EMS_EXTERNAL },
        { REG_LIMIT_CONTROL,      2 },
        { REG_MAX_SELL_POWER,     max_sell },
        { REG_PV_SELL_ENABLE,     1 },
        { REG_PEAK_SHAVING,       255 },
        { REG_TOU_TS1,            0 },
        { REG_TOU_TS2,            2355 },
    })
    control_initialized = ok
    if ok then
        host.log("info", string.format(
            "Deye: control initialized (%s, rated=%dW, max_sell_reg=%d)",
            is_hv and "HV" or "LV", rated_power_w, max_sell))
    else
        host.log("error", "Deye: control init failed")
    end
    return ok
end

local function ensure_initialized()
    return control_initialized or initialize_control()
end

-- Site convention: power_w > 0 = charge, < 0 = discharge, 0 = stop both.
-- Charging path converts watts to amps using the live battery voltage —
-- the Deye charge register is current, not power.
local function set_battery_power(power_w)
    if not ensure_initialized() then return false end

    if power_w > 0 then
        local voltage = read_battery_voltage()
        if not voltage or voltage <= 0.1 then
            host.log("error", string.format(
                "Deye: charge rejected, invalid battery voltage %s",
                tostring(voltage)))
            return false
        end
        local current = math.floor(power_w / voltage + 0.5)
        if current < 1 then current = 1 end
        current = clamp_u16(current)
        if owner and current > owner[REG_MAX_CHARGE_A] then
            current = owner[REG_MAX_CHARGE_A]
        end

        host.log("debug", string.format("Deye: charge %dW @ %.2fV → %dA",
            power_w, voltage, current))

        return write_sequence({
            { REG_SOC_TARGET,    soc_max },
            { REG_MAX_CHARGE_A,  current },
            { REG_CHARGE_ENABLE, 3 },  -- 3 = grid + PV
        })
    end

    if power_w < 0 then
        local power_val = scale_power(power_w)
        host.log("debug", string.format("Deye: discharge %dW → reg=%d",
            math.abs(power_w), power_val))
        return write_sequence({
            { REG_DISCHARGE_POWER, power_val },
            { REG_SOC_TARGET,      soc_min },
            { REG_LIMIT_CONTROL,   0 },  -- enable discharge
        })
    end

    -- Zero setpoint: hold forced mode but drive both directions to 0 so
    -- the inverter idles without leaving external-EMS control.
    host.log("debug", "Deye: setpoint 0W (hold)")
    return write_sequence({
        { REG_MAX_CHARGE_A,    0 },
        { REG_DISCHARGE_POWER, 0 },
    })
end

local function enable_curtailment(power_w)
    if not ensure_initialized() then return false end
    if power_w < 0 then power_w = 0 end
    local limit = scale_power(power_w)
    host.log("debug", string.format("Deye: curtail → %dW (reg=%d)",
        power_w, limit))
    return write_sequence({
        { REG_PV_SELL_ENABLE, 1 },
        { REG_MAX_SELL_POWER, limit },
    })
end

local function disable_curtailment()
    if not ensure_initialized() then return false end
    local limit = scale_power(rated_power_w)
    host.log("debug", string.format("Deye: curtail disabled → %dW", rated_power_w))
    return write_sequence({
        { REG_PV_SELL_ENABLE, 1 },
        { REG_MAX_SELL_POWER, limit },
    })
end

-- Give the inverter back as it was. When FTW took over in an earlier run the
-- owner's settings are not known: then load first, no grid charging, and the
-- current limits FTW starts from, so that a 0 A hold does not stay. An
-- inverter FTW does not hold is left as it is: Core asks for this at every
-- start.
local function hand_back()
    if single_phase() then return true end
    if owner then
        for _, reg in ipairs(OWNER_WRITES) do
            if not write_reg(reg, owner[reg]) then return false end
        end
        owner = nil
        control_initialized = false
        return true
    end
    local mode = read_holding(REG_EMS_MODE, 1)
    if mode and mode[1] ~= EMS_EXTERNAL then return true end
    local ok = write_sequence({
        { REG_LIMIT_CONTROL,      2 },
        { REG_EMS_MODE,           EMS_LOAD_FIRST },
        { REG_PV_SELL_ENABLE,     1 },
        { REG_PEAK_SHAVING,       1 },
        { REG_GRID_CHARGE_ENABLE, 0 },
        { REG_CHARGE_ENABLE,      0 },
        { REG_SOC_TARGET,         soc_min },
        { REG_MAX_CHARGE_A,       CHARGE_CURRENT_DEFAULT_A },
        { REG_MAX_DISCHARGE_A,    CHARGE_CURRENT_DEFAULT_A },
    })
    if ok then control_initialized = false end
    return ok
end

function driver_command(action, power_w, cmd)
    if single_phase() then return false end
    if action == "init" then
        return initialize_control()
    elseif action == "battery" then
        return set_battery_power(power_w or 0)
    elseif action == "curtail" then
        return enable_curtailment(power_w or 0)
    elseif action == "curtail_disable" then
        return disable_curtailment()
    elseif action == "deinit" then
        return hand_back()
    end
    host.log("debug", "Deye: unsupported action: " .. tostring(action))
    return false
end

-- Core lets go: the inverter runs itself again. False when a write failed, so
-- that Core tries again.
function driver_default_mode()
    host.log("info", "Deye: handing the inverter back")
    return hand_back()
end

function driver_cleanup()
    pcall(hand_back)
    owner = nil
    is_hv = false
    device_type = nil
    lv_assumed = false
    single_phase_logged = false
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
    battery_uses_bms = nil
    polls_until_mode_read = 0
    battery_mode_misses = 0
    sn_read = false
    control_initialized = false
    rated_power_w = 0
    rated_power_read = false
    grid_charge_current_a = 31
    soc_max = 100
    soc_min = 20
end
