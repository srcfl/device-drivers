-- Pixii PowerShaper Driver
-- This repository is where the canonical driver lives; releases are cut from
-- here. The header used to point at an internal repository, which stopped
-- being true when the drivers moved out of FTW.
-- Emits: Battery, Meter
-- Protocol: Modbus TCP — SunSpec-compliant commercial battery storage
-- Register type: ALL HOLDING (FC 0x03)
-- Uses SunSpec scale factors (signed i16 exponents → value * 10^sf)
--
-- Read path ported from sourceful-hugin/device-support/drivers/lua/pixii.lua.
-- Control path (active power setpoint) implemented against the Pixii
-- PowerShaper Modbus Mapping doc 13300 rev 2.0 (page 15 note about
-- control modes "simple" / "use control power activate"):
--
--   39903  Handshake counter (uint16)  — must be ticked at least once
--                                         per 60 s or the system drops
--                                         to idle.
--   39905/06  Power regulation set-point (int32 W, generator frame)
--                                         — must be written atomically
--                                         as a two-register multi-write.
--
-- "Generator reference frame" inverts the EMS sign convention: positive
-- setpoint = discharge on the Pixii side, positive power_w = charge on
-- the EMS side. The driver negates at the setpoint boundary.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "pixii",
  name         = "Pixii PowerShaper",
  manufacturer = "Pixii",
  version      = "2.2.1",
  protocols    = { "modbus" },
  capabilities = { "battery", "meter" },
  description  = "Pixii PowerShaper commercial battery storage via Modbus TCP.",
  homepage     = "https://pixii.com",
  authors      = { "Tommy Lindgren", "Sourceful contributors" },
  tested_models = { "PowerShaper" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}
--
-- Sign convention (SITE = positive W flows INTO the site):
--   Battery w: positive = charging  (load), negative = discharging (source)
--   Meter   w: positive = importing,        negative = exporting
--
-- On this Pixii firmware the native meter already reports positive = import,
-- matching the site convention, so W and A are passed through unchanged.

PROTOCOL = "modbus"

-- Pixii control registers (doc 13300, section "Register addresses below 40000")
local REG_HEARTBEAT   = 39903  -- uint16, 0..100, must tick >= 1/min
local REG_SETPOINT_HI = 39905  -- int32 MSB (big-endian, paired with 39906)
local REG_SETPOINT_LO = 39906  -- int32 LSB

-- SunSpec model 802 battery status points. Pixii's SoC is already read
-- from this block at 40132, so these adjacent points are cheap diagnostics.
local REG_BATTERY_SOC = 40132
local REG_PIXII_RUNNING_SERVICE = 40108 -- StVnd: 116 is battery SoC calibration
local REG_BATTERY_CHARGE_STATUS = 40137 -- ChaSt: OFF/EMPTY/DISCHARGING/...
local REG_BATTERY_CONTROL_MODE = 40138 -- LocRemCtl: REMOTE/LOCAL
local REG_BATTERY_STATE = 40143 -- State: CONNECTED/STANDBY/FAULT/...
local REG_BATTERY_STATE_VENDOR = 40144 -- StateVnd: Pixii-specific
local REG_BATTERY_EVT1 = 40147 -- Evt1 bitfield32

local sn_read = false
local troubleshooting = false
local last_status_key = nil
local last_command_ems_w = nil
local last_command_pixii_w = nil
local last_command_ms = nil
local last_command_ok = nil

-- Handshake counter, bumped every poll so the Pixii never times out to idle.
-- Any change is sufficient; we just walk 0..99 and wrap.
local hb_tick = 0

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

-- SunSpec scale factor: value * 10^sf, where sf is a signed int16 exponent.
local function scale(v, sf)
    if sf == 0 then return v end
    return v * (10 ^ sf)
end

-- Registers this device has stopped answering.
--
-- The host counts every failed host.modbus_read against the poll whether or
-- not this driver caught the error — "driver_poll: N of M modbus reads
-- failed". So a register retried on every poll costs a failed poll on every
-- poll, and the stale-telemetry watchdog takes the driver offline. The site
-- then reports nothing at all, which is worse than reporting one field less.
-- PowerShaper firmware below CPU 2.0.23 answers Modbus exception 2 on 40288
-- (meter_energy_sf) while the rest of the device is up, which is how this
-- was found in the field.
--
-- Three misses while other registers answer, and that register is left
-- alone. A poll where every read fails is a different event: the device is
-- unreachable (still booting after a power cut, or the link is down). Those
-- misses leave the counts unchanged. Counting them retired the whole map in
-- about fifteen seconds — three polls at five seconds — and the driver then
-- stayed dark until a restart, because the device came up to a map that was
-- no longer being read. The next poll that gets any answer clears the
-- counts, so a slow boot comes back on its own.
--
-- A register that really is missing is probed again every five minutes, the
-- short end of a five-to-ten minute retry. That single miss is how a
-- firmware update is picked up; it replaces needing a restart, and it does
-- not hold every poll in a failed state.
--
-- This replaces a scale-factor-only cache that gave up after one failure.
-- Every read goes through here now: the scale factors were the fourteen
-- registers that fix covered, and the value reads below are the twenty-three
-- it left behind.
local GIVE_UP_AFTER = 3
local GIVE_UP_RETRY_MIN = 5
local GIVE_UP_RETRY_MS = GIVE_UP_RETRY_MIN * 60 * 1000
local read_failures = {}
local given_up_since = {}

-- Set for the body of driver_poll. Misses land in poll_failed and are
-- committed from finish_poll_reads, so a poll whose every read failed can
-- be dropped before it retires anything.
local polling = false
local poll_reads = 0
local poll_ok = 0
local poll_failed = {}
local poll_now = 0
local unreachable_streak = false

local function clock_ms()
    if polling then return poll_now end
    if type(host.millis) == "function" then return host.millis() end
    return 0
end

local function note_failure(addr)
    local failures = (read_failures[addr] or 0) + 1
    if failures > GIVE_UP_AFTER then failures = GIVE_UP_AFTER end
    read_failures[addr] = failures
    if failures < GIVE_UP_AFTER then return end
    local already = given_up_since[addr] ~= nil
    given_up_since[addr] = clock_ms()
    if not already then
        host.log("info", string.format(
            "Pixii: register %d did not answer %d times while the device " ..
            "was up; leaving it alone for %d minutes",
            addr, GIVE_UP_AFTER, GIVE_UP_RETRY_MIN))
    end
end

local function probe_read(addr, count, kind)
    local failures = read_failures[addr] or 0
    if failures >= GIVE_UP_AFTER then
        local since = given_up_since[addr]
        if since ~= nil and (clock_ms() - since) < GIVE_UP_RETRY_MS then
            return nil
        end
    end
    if polling then poll_reads = poll_reads + 1 end
    local ok, regs = pcall(host.modbus_read, addr, count, kind)
    if ok and regs and #regs >= count then
        if given_up_since[addr] ~= nil then
            host.log("info", string.format(
                "Pixii: register %d answered again", addr))
        end
        read_failures[addr] = nil
        given_up_since[addr] = nil
        if polling then
            poll_ok = poll_ok + 1
            poll_failed[addr] = nil
        end
        return regs
    end
    if polling then
        poll_failed[addr] = true
    else
        note_failure(addr)
    end
    return nil
end

local function begin_poll_reads()
    poll_reads = 0
    poll_ok = 0
    poll_failed = {}
    -- One sample for the whole poll. Sampling first keeps clock_ms() on
    -- this instant while polling is set.
    poll_now = 0
    if type(host.millis) == "function" then poll_now = host.millis() end
    polling = true
end

local function finish_poll_reads()
    if poll_reads > 0 and poll_ok == 0 then
        if not unreachable_streak then
            host.log("info",
                "Pixii: every register read failed; the device looks " ..
                "unreachable, so register failure counts are unchanged")
        end
        unreachable_streak = true
    elseif poll_ok > 0 then
        if unreachable_streak then
            host.log("info",
                "Pixii: the device answered after an unreachable stretch; " ..
                "register failure counts are cleared")
            read_failures = {}
            given_up_since = {}
            unreachable_streak = false
        end
        for addr, _ in pairs(poll_failed) do
            note_failure(addr)
        end
    end
    polling = false
end

-- Read a single i16-typed scale factor register. SF=0 (x1 scaling) is the
-- right fallback when the register is absent, and matches units where it
-- exists but reads zero. SunSpec marks an unimplemented scale factor 0x8000;
-- read as -32768 it would scale every value to zero.
local function read_sf(addr)
    local regs = probe_read(addr, 1, "holding")
    if regs and regs[1] ~= 0x8000 then return host.decode_i16(regs[1]) end
    return 0
end

-- Decode a SunSpec ASCII string from a block of u16 registers. Stops at
-- the first NUL byte and strips trailing whitespace.
local function decode_ascii(regs, count)
    local s = ""
    for i = 1, count do
        local hi = math.floor(regs[i] / 256)
        local lo = regs[i] % 256
        if hi == 0 and lo == 0 then break end
        if hi > 32 and hi < 127 then s = s .. string.char(hi) end
        if lo > 32 and lo < 127 then s = s .. string.char(lo) end
    end
    return s
end

local function config_bool(config, key)
    if config == nil then return false end
    local v = config[key]
    return v == true or v == 1 or v == "1" or v == "true" or v == "yes" or v == "on"
end

-- SunSpec enum16/uint16 uses 0xffff for an unsupported value.
local function read_status_u16(addr)
    local regs = probe_read(addr, 1, "holding")
    if regs and regs[1] ~= 0xffff then return regs[1] end
    return nil
end

local function read_u32_be(addr)
    local regs = probe_read(addr, 2, "holding")
    if regs and regs[2] ~= nil then
        return host.decode_u32_be(regs[1], regs[2])
    end
    return nil
end

local function read_i32_be(addr)
    local regs = probe_read(addr, 2, "holding")
    if regs and regs[2] ~= nil then
        return host.decode_i32_be(regs[1], regs[2])
    end
    return nil
end

local charge_status_labels = {
    [1] = "off",
    [2] = "empty",
    [3] = "discharging",
    [4] = "charging",
    [5] = "full",
    [6] = "holding",
    [7] = "testing",
}

local control_mode_labels = {
    [0] = "remote",
    [1] = "local",
}

local battery_state_labels = {
    [1] = "disconnected",
    [2] = "initializing",
    [3] = "connected",
    [4] = "standby",
    [5] = "soc_protection",
    [6] = "suspending",
    [99] = "fault",
}

local function label_for(labels, value)
    if value == nil then return "unknown" end
    return labels[value] or ("unknown_" .. tostring(value))
end

local last_charge_label = nil

local function read_battery_status()
    local charge_status = read_status_u16(REG_BATTERY_CHARGE_STATUS)
    local running_service = read_status_u16(REG_PIXII_RUNNING_SERVICE)
    -- Pixii PowerShaper Modbus Mapping, Table 23 (StVnd service types).
    -- https://www.pixii.com/wp-content/uploads/2026/06/U8022_06ENG_2v20_Configuration_Guide_Pixii_Powershaper_Modbus_Mapping.pdf#page=41
    local service_known = running_service ~= nil and running_service >= 101 and running_service <= 129
    local calibrating = charge_status == 7 or running_service == 116
    if running_service ~= nil then host.emit_metric("pixii_running_service_code", running_service) end
    local control_mode = read_status_u16(REG_BATTERY_CONTROL_MODE)
    local battery_state = read_status_u16(REG_BATTERY_STATE)
    local vendor_state = read_status_u16(REG_BATTERY_STATE_VENDOR)
    local event1 = read_u32_be(REG_BATTERY_EVT1)

    if charge_status ~= nil then host.emit_metric("battery_charge_status_code", charge_status) end
    if control_mode ~= nil then host.emit_metric("battery_control_mode_code", control_mode) end
    if battery_state ~= nil then host.emit_metric("battery_state_code", battery_state) end
    if vendor_state ~= nil then host.emit_metric("battery_vendor_state_code", vendor_state) end
    if event1 ~= nil then host.emit_metric("battery_event1_bits", event1) end

    local charge_label = label_for(charge_status_labels, charge_status)
    local charge_status_known = charge_status ~= nil and charge_status_labels[charge_status] ~= nil
    if not charge_status_known and not service_known and charge_label ~= last_charge_label then
        host.log("warn", "Pixii: charge status " .. charge_label
            .. "; calibration state is unknown; retaining any previous calibration state")
    end
    last_charge_label = charge_label
    local control_label = label_for(control_mode_labels, control_mode)
    local state_label = label_for(battery_state_labels, battery_state)
    local key = charge_label .. "/" .. control_label .. "/" .. state_label .. "/" .. tostring(vendor_state) .. "/" .. tostring(event1) .. "/" .. tostring(running_service)
    if key ~= last_status_key then
        host.log("info", "Pixii: status charge=" .. charge_label
            .. " control=" .. control_label
            .. " state=" .. state_label
            .. " vendor_state=" .. tostring(vendor_state)
            .. " event1=" .. tostring(event1))
        if calibrating then
            host.log("info", "Pixii: battery calibration detected; excluding from dispatch until calibration finishes")
        end
        last_status_key = key
    end

    -- StVnd can report calibration when the SunSpec charge status is
    -- unsupported. Keep the last verdict if both reads are unknown.
    if charge_status_known or service_known then
        if host.set_calibrating then
            host.set_calibrating(calibrating)
        else
            -- Older Core versions use the fault gate to suspend dispatch.
            host.set_device_fault(calibrating, calibrating and "Pixii battery is calibrating" or "")
        end
    end

    return {
        charge_status = charge_status,
        charge_status_label = charge_label,
        control_mode = control_mode,
        control_mode_label = control_label,
        battery_state = battery_state,
        battery_state_label = state_label,
        vendor_state = vendor_state,
        event1 = event1,
    }
end

local function emit_troubleshooting_metrics(setpoint_pixii_w)
    host.emit_metric("pixii_heartbeat_counter", hb_tick)
    if setpoint_pixii_w ~= nil then
        host.emit_metric("pixii_setpoint_native_w", setpoint_pixii_w)
        host.emit_metric("pixii_setpoint_ems_w", -setpoint_pixii_w)
    end
    if last_command_ems_w ~= nil then
        host.emit_metric("pixii_last_command_ems_w", last_command_ems_w)
        host.emit_metric("pixii_last_command_native_w", last_command_pixii_w)
        host.emit_metric("pixii_last_command_ok", last_command_ok or 0)
        if last_command_ms ~= nil then
            host.emit_metric("pixii_last_command_age_s", (host.millis() - last_command_ms) / 1000)
        end
    end
end

----------------------------------------------------------------------------
-- Charge ceiling
----------------------------------------------------------------------------
-- A Pixii can stop charging below 100 %. On one site the SoC register held
-- at 90 while charge orders went undelivered and the Pixii app showed 100 %
-- (srcfl/device-drivers#175). Pixii's Modbus mapping (U8022_06ENG rev 2.20)
-- gives the SoC register as "State of charge in %", so the SoC is reported
-- as read. On the same scale it names the upper limits:
--
--   40128  SoCMax     maximum state of charge            (SoC_SF, 40177)
--   40129  SoCMin     minimum state of charge            (SoC_SF, 40177)
--   40130  SoCRsvMax  maximum reserved state of charge   (SoC_SF, 40177)
--   40131  SoCRsvMin  minimum reserved state of charge   (SoC_SF, 40177)
--
-- Its remaining charging energy (39932) is SoH x (Max Reserved SoC - SoC) x
-- nominal energy, so charging ends at the reserved maximum. The lower of
-- SoCMax and SoCRsvMax goes to Core as max_soc_fract, the
-- @srcful/data-models name for a battery's own maximum SoC.
--
-- 39915-39917 are the gross SoC and its minimum and maximum safety limits,
-- in tenths of a percent. How gross relates to the SoC above is not
-- documented, so they go to history only, never into the ceiling. Nor is
-- it documented how the Pixii app turns a SoC into its 100 %, so no remap
-- is made. Every value goes to history, which shows a field check which
-- limit holds.
local REG_SOC_LIMITS = 40128 -- SoCMax, SoCMin, SoCRsvMax, SoCRsvMin
local REG_GROSS_SOC = 39915  -- gross SoC, min and max safety limits
local CEILING_METRICS = { "battery_soc_max_pct", "battery_soc_reserve_max_pct" }
-- Real ceilings sit around 80-100 %. A limit below this is taken as a
-- misread, not a ceiling: it would stop all charging. Core applies the same
-- bound.
local MIN_CEILING_PCT = 50
local last_ceiling_key = nil

local function soc_point_pct(raw, soc_sf)
    if raw == nil or raw == 0xffff then return nil end
    return scale(raw, soc_sf)
end

local function per_mille_pct(raw)
    if raw == nil or raw == 0xffff then return nil end
    return raw / 10
end

-- Returns the charge ceiling as a fraction, or nil when no limit was read.
-- A limit below MIN_CEILING_PCT, above 100 % or marked unsupported (0xffff)
-- is not one.
local function read_charge_ceiling(soc_sf)
    local limits = {}
    local regs = probe_read(REG_SOC_LIMITS, 4, "holding")
    if regs and regs[4] ~= nil then
        limits.battery_soc_max_pct = soc_point_pct(regs[1], soc_sf)
        limits.battery_soc_min_pct = soc_point_pct(regs[2], soc_sf)
        limits.battery_soc_reserve_max_pct = soc_point_pct(regs[3], soc_sf)
        limits.battery_soc_reserve_min_pct = soc_point_pct(regs[4], soc_sf)
    end
    local gross = probe_read(REG_GROSS_SOC, 3, "holding")
    if gross and gross[3] ~= nil then
        limits.battery_soc_gross_pct = per_mille_pct(gross[1])
        limits.battery_soc_safety_min_pct = per_mille_pct(gross[2])
        limits.battery_soc_safety_max_pct = per_mille_pct(gross[3])
    end
    for name, value in pairs(limits) do
        host.emit_metric(name, value)
    end

    local ceiling, source = nil, nil
    for _, name in ipairs(CEILING_METRICS) do
        local pct = limits[name]
        if pct ~= nil and pct >= MIN_CEILING_PCT and pct <= 100 and (ceiling == nil or pct < ceiling) then
            ceiling, source = pct, name
        end
    end
    local key = ceiling and (tostring(ceiling) .. "/" .. source) or "none"
    if key ~= last_ceiling_key then
        if ceiling ~= nil then
            host.log("info", "Pixii: charge ceiling " .. tostring(ceiling)
                .. " % from " .. source)
        elseif last_ceiling_key ~= nil then
            host.log("info", "Pixii: no charge ceiling read; Core uses its own")
        end
        last_ceiling_key = key
    end
    if ceiling == nil then return nil end
    return ceiling / 100
end

----------------------------------------------------------------------------
-- Fingerprint
----------------------------------------------------------------------------

-- driver_fingerprint() — passive probe for /api/drivers/fingerprint. Reads
-- ONLY the SunSpec common block; never writes (no heartbeat / setpoint).
-- Pixii exposes the common block on HOLDING registers (FC 0x03), unlike
-- SolarEdge which mirrors SunSpec onto input registers. Tri-state:
--   true  → SunSpec common block reports manufacturer "Pixii"
--   false → answered Modbus but it's a non-Pixii device
--   nil    → couldn't read (wrong unit id, not Modbus, timeout)
function driver_fingerprint()
    local sig = probe_read(40000, 2, "holding")
    if sig == nil or sig[2] == nil then
        return nil
    end
    -- SunSpec identifier "SunS" = 0x5375, 0x6E53.
    if sig[1] ~= 0x5375 or sig[2] ~= 0x6E53 then
        return false
    end
    local mfg_regs = probe_read(40004, 16, "holding")
    if mfg_regs == nil then
        return nil
    end
    local mfg = decode_ascii(mfg_regs, 16)
    if mfg:sub(1, 5) ~= "Pixii" then
        return false -- SunSpec, but a different vendor
    end
    local serial = ""
    local sn_regs = probe_read(40052, 16, "holding")
    if sn_regs ~= nil then
        serial = decode_ascii(sn_regs, 16)
    end
    return true, { make = "Pixii", serial = serial, confidence = 0.95 }
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Pixii")
    troubleshooting = config_bool(config, "_troubleshooting_mode")
        or config_bool(config, "troubleshooting_mode")
        or config_bool(config, "troubleshooting")
        or config_bool(config, "debug")
    if troubleshooting then
        host.log("info", "Pixii: troubleshooting mode enabled")
    end

    -- Verify SunSpec signature at 40000 ("SunS") as a sanity check.
    local sig = probe_read(40000, 2, "holding")
    if sig then
        local want = "SunS"
        local got = decode_ascii(sig, 2)
        if got ~= want then
            host.log("warn", "Pixii: unexpected SunSpec header '" .. got .. "' at 40000")
        end
    end
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

function driver_poll()
    -- Keep the handshake counter moving so the Pixii never times out
    -- to idle. Pixii only requires that the value changes; 0..99 wrap.
    hb_tick = (hb_tick + 1) % 100
    local sent, hb_err = pcall(host.modbus_write, REG_HEARTBEAT, hb_tick)
    if not sent or (hb_err ~= nil and hb_err ~= "") then
        host.log("warn", "Pixii: heartbeat write failed: " .. tostring(hb_err))
    end

    begin_poll_reads()

    -- Read serial number once from SunSpec Common Model (offset 52 from
    -- the common block → absolute 40052, 16 regs ASCII).
    if not sn_read then
        local sn_regs = probe_read(40052, 16, "holding")
        if sn_regs then
            local sn = decode_ascii(sn_regs, 16)
            if string.len(sn) > 0 then
                host.set_sn(sn)
                sn_read = true
            end
        end
    end

    -- ---- Scale Factors (all i16 exponents) ----
    local ac_w_sf        = read_sf(40084)
    local hz_sf          = read_sf(40086)
    local temp_sf        = read_sf(40106)
    local soc_sf         = read_sf(40177)
    local bat_v_sf       = read_sf(40180)
    local bat_a_sf       = read_sf(40182)
    local bat_w_sf       = read_sf(40184)
    local meter_a_sf     = read_sf(40240)
    local meter_v_sf     = read_sf(40249)
    local meter_hz_sf    = read_sf(40251)
    local meter_w_sf     = read_sf(40256)
    local meter_va_sf    = read_sf(40261) -- SunSpec model 213 offset 27
    local meter_var_sf   = read_sf(40266) -- SunSpec model 213 offset 32
    local meter_energy_sf = read_sf(40288)

    -- ---- Battery Values ----

    -- AC power (inverter): 40083, I16  (diagnostic only; bat_w below is DC)
    local acw_regs = probe_read(40083, 1, "holding")
    local ac_w
    if acw_regs then
        ac_w = scale(host.decode_i16(acw_regs[1]), ac_w_sf)
    end

    -- Inverter frequency: 40085, U16
    local hz_regs = probe_read(40085, 1, "holding")
    local inv_hz
    if hz_regs then
        inv_hz = scale(hz_regs[1], hz_sf)
    end

    -- Inverter temperature: 40102, I16 (°C)
    local temp_regs = probe_read(40102, 1, "holding")
    local temp_c
    if temp_regs then
        temp_c = scale(host.decode_i16(temp_regs[1]), temp_sf)
    end

    -- Battery SoC: 40132, U16 (percent → fraction 0..1).
    -- If Pixii returns a sentinel or otherwise impossible value, omit SoC
    -- from the emit rather than invalidating the whole battery reading.
    local soc_regs = probe_read(REG_BATTERY_SOC, 1, "holding")
    local bat_soc = nil
    local bat_soc_pct = nil
    if soc_regs and soc_regs[1] ~= nil then
        bat_soc_pct = scale(soc_regs[1], soc_sf)
        local candidate = bat_soc_pct / 100
        if candidate >= 0 and candidate <= 1 then
            bat_soc = candidate
        else
            host.log("warn", "Pixii: ignoring invalid battery SoC percent=" .. tostring(bat_soc_pct)
                .. " raw=" .. tostring(soc_regs[1]) .. " sf=" .. tostring(soc_sf))
        end
    elseif troubleshooting then
        host.log("warn", "Pixii: SoC read failed")
    end
    if bat_soc_pct ~= nil then
        host.emit_metric("battery_soc_pct_raw", bat_soc_pct)
        host.emit_metric("battery_soc_valid", bat_soc ~= nil and 1 or 0)
    end

    -- Battery voltage: 40155, I16
    local bv_regs = probe_read(40155, 1, "holding")
    local bat_v
    if bv_regs then
        bat_v = scale(host.decode_i16(bv_regs[1]), bat_v_sf)
    end

    -- Battery current: 40165, I16
    local ba_regs = probe_read(40165, 1, "holding")
    local bat_a
    if ba_regs then
        bat_a = scale(host.decode_i16(ba_regs[1]), bat_a_sf)
    end

    -- Battery DC power: 40168, I16  (SunSpec: positive = charge, so site-conv)
    local bw_regs = probe_read(40168, 1, "holding")
    local bat_w
    if bw_regs then
        bat_w = scale(host.decode_i16(bw_regs[1]), bat_w_sf)
    end

    -- Cabinet charge/discharge energy: 39958-39961, two I32 BE pairs, kWh
    local cab_regs = probe_read(39958, 4, "holding")
    local bat_charge_wh, bat_discharge_wh
    if cab_regs then
        bat_charge_wh    = host.decode_i32_be(cab_regs[1], cab_regs[2]) * 1000
        bat_discharge_wh = host.decode_i32_be(cab_regs[3], cab_regs[4]) * 1000
    end

    local status = read_battery_status()
    -- Read on every poll: a successful write does not prove the setpoint
    -- stayed in place. Failure omits the value; it must not invent zero.
    local setpoint_pixii_w = read_i32_be(REG_SETPOINT_HI)
    if troubleshooting then
        emit_troubleshooting_metrics(setpoint_pixii_w)
    end

    local battery = {
        w                    = bat_w,
        setpoint_w           = setpoint_pixii_w and -setpoint_pixii_w,
        -- The measured AC register already uses site signs on Pixii hardware:
        -- charge positive, discharge negative. Do not invert it like the setpoint.
        control_power_w      = acw_regs and ac_w,
        control_power_available = acw_regs ~= nil,
        v                    = bat_v,
        a                    = bat_a,
        temp_c               = temp_c,
        charge_wh            = bat_charge_wh,
        discharge_wh         = bat_discharge_wh,
        charge_status        = status.charge_status_label,
        control_mode         = status.control_mode_label,
        battery_state        = status.battery_state_label,
        battery_vendor_state = status.vendor_state,
        battery_event1       = status.event1,
    }
    if bat_soc ~= nil then battery.soc = bat_soc end
    local soc_ceiling = read_charge_ceiling(soc_sf)
    if soc_ceiling ~= nil then battery.max_soc_fract = soc_ceiling end
    host.emit("battery", battery)
    -- Diagnostics: long-format TS DB
    if bat_v ~= nil then host.emit_metric("battery_dc_v",      bat_v) end
    if bat_a ~= nil then host.emit_metric("battery_dc_a",      bat_a) end
    if ac_w ~= nil then host.emit_metric("battery_ac_w",      ac_w) end
    if temp_c ~= nil then host.emit_metric("inverter_temp_c",   temp_c) end
    if inv_hz ~= nil then host.emit_metric("inverter_hz",       inv_hz) end

    -- ---- Meter Values ----

    -- Per-phase current: 40237-40239, I16 each. Pixii's amperage
    -- registers are magnitude-only (the firmware reports the absolute
    -- value regardless of direction), so we derive the SIGN from the
    -- signed per-phase power read in the same atomic poll below
    -- (l1_w / l2_w / l3_w decode immediately after this block from
    -- contiguous registers — same Modbus snapshot, same instant).
    -- Final emit is `sign(l*_w) * |l*_a|`, giving the UI the
    -- direction it needs without the Pixii's own missing sign bit.
    --
    -- Fuse safety: dispatch.go:1561 takes math.Abs() before clamping,
    -- so signed amps here do NOT weaken the per-phase fuse guard —
    -- the guard fires on magnitude regardless of direction, exactly
    -- as before.
    local la_regs = probe_read(40237, 3, "holding")
    local l1_a_mag, l2_a_mag, l3_a_mag
    if la_regs then
        l1_a_mag = math.abs(scale(host.decode_i16(la_regs[1]), meter_a_sf))
        l2_a_mag = math.abs(scale(host.decode_i16(la_regs[2]), meter_a_sf))
        l3_a_mag = math.abs(scale(host.decode_i16(la_regs[3]), meter_a_sf))
    end

    -- Per-phase voltage: 40242-40244, I16 each
    local lv_regs = probe_read(40242, 3, "holding")
    local l1_v, l2_v, l3_v
    if lv_regs then
        l1_v = scale(host.decode_i16(lv_regs[1]), meter_v_sf)
        l2_v = scale(host.decode_i16(lv_regs[2]), meter_v_sf)
        l3_v = scale(host.decode_i16(lv_regs[3]), meter_v_sf)
    end

    -- Meter frequency: 40250, U16
    local mhz_regs = probe_read(40250, 1, "holding")
    local meter_hz
    if mhz_regs then
        meter_hz = scale(mhz_regs[1], meter_hz_sf)
    end

    -- Total meter power: 40252, I16
    local mw_regs = probe_read(40252, 1, "holding")
    local meter_w
    if mw_regs then
        meter_w = scale(host.decode_i16(mw_regs[1]), meter_w_sf)
    end

    -- Per-phase meter power: 40253-40255, I16 each
    local lpw_regs = probe_read(40253, 3, "holding")
    local l1_w, l2_w, l3_w
    if lpw_regs then
        l1_w = scale(host.decode_i16(lpw_regs[1]), meter_w_sf)
        l2_w = scale(host.decode_i16(lpw_regs[2]), meter_w_sf)
        l3_w = scale(host.decode_i16(lpw_regs[3]), meter_w_sf)
    end

    -- Reactive-power diagnostics: total VA and total VAR (model 213
    -- offsets 23 + 28 → 40257 / 40262, both I16). Per-phase variants
    -- (offsets 24-26 / 29-31) are the SunSpec "not implemented" sentinel
    -- 0x8000 on Pixii — confirmed live 2026-05-06 — so we don't bother
    -- reading them. Total registers usually ARE populated.
    --
    -- Sentinel-aware: SunSpec uses 0x8000 (= -32768 i16) for "register
    -- not implemented". Filter before emit so the TS DB doesn't get
    -- polluted with constant `-32768 × 10^sf` rows that look like real
    -- measurements.
    local function i16_present(reg)
        return reg ~= 0x8000
    end
    local va_regs = probe_read(40257, 1, "holding")
    local meter_va, meter_va_ok = 0, false
    if va_regs and i16_present(va_regs[1]) then
        meter_va = scale(host.decode_i16(va_regs[1]), meter_va_sf)
        meter_va_ok = true
    end
    local var_regs = probe_read(40262, 1, "holding")
    local meter_var, meter_var_ok = 0, false
    if var_regs and i16_present(var_regs[1]) then
        meter_var = scale(host.decode_i16(var_regs[1]), meter_var_sf)
        meter_var_ok = true
    end

    -- Compose signed per-phase current = sign(power) × |amperage|.
    -- A small dead-band around 0 W avoids flipping the sign when a
    -- near-zero phase reads as +0.4 W vs -0.4 W between polls. With
    -- |W| < 1, treat the phase as zero-amp regardless of magnitude
    -- (consumer current at <1 W on 230 V is 4 mA — below register
    -- resolution anyway).
    local function signed_a(mag, w)
        if mag == nil or w == nil then return nil end
        if math.abs(w) < 1 then return 0 end
        if w < 0 then return -mag end
        return mag
    end
    local l1_a = signed_a(l1_a_mag, l1_w)
    local l2_a = signed_a(l2_a_mag, l2_w)
    local l3_a = signed_a(l3_a_mag, l3_w)

    -- Export energy: 40272-40275, U32 BE (two regs consumed for the value)
    local exp_regs = probe_read(40272, 4, "holding")
    local export_wh
    if exp_regs then
        export_wh = scale(host.decode_u32_be(exp_regs[1], exp_regs[2]), meter_energy_sf)
    end

    -- Import energy: 40280-40283, U32 BE
    local imp_regs = probe_read(40280, 4, "holding")
    local import_wh
    if imp_regs then
        import_wh = scale(host.decode_u32_be(imp_regs[1], imp_regs[2]), meter_energy_sf)
    end

    -- Native Pixii meter already uses site convention (+import / -export),
    -- so values are passed through without a sign flip.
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
        hz        = meter_hz,
        import_wh = import_wh,
        export_wh = export_wh,
    })
    if l1_w ~= nil then host.emit_metric("meter_l1_w", l1_w) end
    if l2_w ~= nil then host.emit_metric("meter_l2_w", l2_w) end
    if l3_w ~= nil then host.emit_metric("meter_l3_w", l3_w) end
    if l1_v ~= nil then host.emit_metric("meter_l1_v", l1_v) end
    if l2_v ~= nil then host.emit_metric("meter_l2_v", l2_v) end
    if l3_v ~= nil then host.emit_metric("meter_l3_v", l3_v) end
    if l1_a ~= nil then host.emit_metric("meter_l1_a", l1_a) end
    if l2_a ~= nil then host.emit_metric("meter_l2_a", l2_a) end
    if l3_a ~= nil then host.emit_metric("meter_l3_a", l3_a) end
    if meter_va_ok  then host.emit_metric("meter_va",  meter_va)  end
    if meter_var_ok then host.emit_metric("meter_var", meter_var) end
    if meter_hz ~= nil then host.emit_metric("grid_hz",    meter_hz) end

    finish_poll_reads()
    return 5000
end

----------------------------------------------------------------------------
-- Control: active power setpoint (demand response)
----------------------------------------------------------------------------
-- EMS convention on the FTW side: power_w > 0 = charge, < 0 = discharge.
-- Pixii 39905/06 uses generator reference frame (positive = discharge),
-- so the sign is flipped at the setpoint boundary. The two registers
-- MUST be written atomically as a single write-multiple (FC 0x10) so
-- the Pixii doesn't see a half-updated int32 — doc 13300 page 15 is
-- explicit about this.

-- Encode a signed int32 watt value into two big-endian u16 registers.
-- Lua numbers are 64-bit doubles so the two's-complement math stays
-- exact for any realistic setpoint (< ~2^53).
local function encode_i32_be(value)
    local raw = math.floor(value + 0.5)
    if raw < 0 then raw = raw + 0x100000000 end
    local hi = math.floor(raw / 0x10000) % 0x10000
    local lo = raw % 0x10000
    return hi, lo
end

local function write_setpoint_w(pixii_w)
    local hi, lo = encode_i32_be(pixii_w)
    host.log("info", "Pixii: modbus_write_multi addr=" .. REG_SETPOINT_HI
        .. " hi=" .. tostring(hi) .. " lo=" .. tostring(lo)
        .. " (pixii_w=" .. tostring(pixii_w) .. ")")
    local err = host.modbus_write_multi(REG_SETPOINT_HI, { hi, lo })
    if err ~= nil and err ~= "" then
        host.log("warn", "Pixii: setpoint write failed: " .. tostring(err))
        return false
    end
    -- Bump the heartbeat on every command too — the dispatch tick is
    -- often faster than the poll tick, and we don't want the Pixii to
    -- edge into idle right after we told it to move.
    hb_tick = (hb_tick + 1) % 100
    local hb_err = host.modbus_write(REG_HEARTBEAT, hb_tick)
    if hb_err ~= nil and hb_err ~= "" then
        host.log("warn", "Pixii: heartbeat write failed: " .. tostring(hb_err))
    end
    if troubleshooting then
        local actual_pixii_w = read_i32_be(REG_SETPOINT_HI)
        if actual_pixii_w ~= nil then
            host.emit_metric("pixii_setpoint_native_w", actual_pixii_w)
            host.emit_metric("pixii_setpoint_ems_w", -actual_pixii_w)
            host.log("info", "Pixii: setpoint readback pixii_w=" .. tostring(actual_pixii_w)
                .. " ems_w=" .. tostring(-actual_pixii_w))
        else
            host.log("warn", "Pixii: setpoint readback failed")
        end
    end
    return true
end

local function set_battery_power(power_w)
    -- Flip EMS → generator frame.
    local pixii_w = -power_w
    host.log("info", "Pixii: setpoint ems_w=" .. tostring(power_w)
        .. " pixii_w=" .. tostring(pixii_w))
    last_command_ems_w = power_w
    last_command_pixii_w = pixii_w
    last_command_ms = host.millis()
    local ok = write_setpoint_w(pixii_w)
    last_command_ok = ok and 1 or 0
    return ok
end

function driver_command(action, power_w, cmd)
    if action == "init" then
        return true
    elseif action == "battery" then
        return set_battery_power(power_w or 0)
    elseif action == "curtail_disable" or action == "deinit" then
        return set_battery_power(0)
    end
    host.log("debug", "Pixii: unsupported action=" .. tostring(action))
    return false
end

-- Watchdog fallback: site-meter stale or driver-host decided to bail.
-- Return the Pixii to idle (setpoint 0). The PI loop will re-assert
-- its desired setpoint on the next cycle once telemetry recovers.
function driver_default_mode()
    host.log("info", "Pixii: watchdog → setpoint 0")
    set_battery_power(0)
end

function driver_cleanup()
    set_battery_power(0)
end
