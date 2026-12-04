-- Kostal Plenticore / Piko IQ hybrid inverter driver (SunSpec)
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP, port 1502 (Kostal default), holding registers (FC 0x03)
-- Reference: Kostal SunSpec map. SunSpec is big-endian for u32 values.
-- READ-ONLY: no battery / curtail control.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "kostal",
  name         = "Kostal Plenticore",
  manufacturer = "Kostal",
  version      = "2.2.2",
  protocols    = { "modbus" },
  capabilities = { "meter", "pv", "battery" },
  read_only    = true,
  description  = "Kostal Plenticore Plus and Piko IQ via Modbus TCP (SunSpec plus Kostal custom map).",
  setup_hint   = "In the inverter web server, turn on Settings > Modbus/SunSpec (TCP) > Activate Modbus; Kostal uses port 1502.",
  homepage     = "https://www.kostal-solar-electric.com",
  authors      = { "FTW contributors" },
  tested_models = { "Plenticore Plus", "Piko IQ" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- SunSpec helpers (inline — the FTW host has no host.scale / host.decode_f32)
----------------------------------------------------------------------------

-- Apply a SunSpec signed scale factor: result = value * 10^sf.
-- sf is a small int16 (typical range -4..+4). Negative sf divides.
local function apply_sf(v, sf)
    if sf >= 0 then return v * (10 ^ sf) end
    return v / (10 ^ -sf)
end

-- Registers this device has stopped answering.
--
-- The host counts every failed host.modbus_read against the poll whether or
-- not this driver caught the error — "driver_poll: N of M modbus reads
-- failed". So a register retried on every poll costs a failed read on every
-- poll. Three tries absorb a transient blip; after that a register is asked
-- again every five minutes rather than never. Core keeps a poll fresh when
-- the inverter refuses one read and others answer, so one refused read in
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
                "Kostal: register %d answers again", addr))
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
                    "Kostal: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

-- Read a single holding register as signed i16 (e.g. scale factors).
-- Returns the decoded value, or nil if the read fails.
local function read_i16(addr)
    local regs = probe_read(addr, 1, "holding")
    if regs then
        return host.decode_i16(regs[1])
    end
    return nil
end

-- Read a single holding register as unsigned u16.
local function read_u16(addr)
    local regs = probe_read(addr, 1, "holding")
    if regs then
        return regs[1]
    end
    return nil
end

-- Read a u32 big-endian pair (SunSpec standard word order).
local function read_u32_be(addr)
    local regs = probe_read(addr, 2, "holding")
    if regs then
        return host.decode_u32_be(regs[1], regs[2])
    end
    return nil
end

-- A value times its scale factor, or nil when either did not answer or the
-- factor is -32768, SunSpec's "not implemented".
local function scaled(raw, sf)
    if raw == nil or sf == nil or sf == -32768 then return nil end
    return apply_sf(raw, sf)
end

local function negate(v)
    if v == nil then return nil end
    return -v
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

----------------------------------------------------------------------------
-- What the battery can do now
--
-- From KOSTAL's own register table, "PIKO IQ/PLENTICORE KOSTAL Interface
-- description MODBUS (TCP) & SunSpec with control information", revision
-- 2.10 (12.11.2026). These are KOSTAL's registers, not SunSpec ones, and the
-- addresses are the ones sent on the wire.
--
--   0x05   (5)     MODBUS Byte Order, U16: 0 = little-endian (CDAB, the
--                  default), 1 = big-endian (ABCD). It decides how the two
--                  words of every Float below are ordered.
--   0x24C  (588)   Battery type, U16 (U32 from firmware 3.07.03):
--                  0 = "No battery (PV-Functionality)".
--   0xD6   (214)   Battery temperature, Float, °C, read-only.
--   0x434  (1076)  Maximum charge power limit (read-out from battery),
--                  Float, W, read-only.
--   0x436  (1078)  Maximum discharge power limit (read-out from battery),
--                  Float, W, read-only.
--
-- 0x434/0x436 are the only limits KOSTAL marks as read from the battery.
-- 0x40E/0x410 and 0x500/0x502 next to them are limits an external EMS
-- writes, so they are not what the battery can do. KOSTAL does not say how
-- often 0x434/0x436 refresh or what sign they carry; a negative value falls
-- outside 0..100 kW and is left out. KOSTAL documents no cell temperatures
-- and no grid import/export headroom.
--
-- Unverified on hardware: that register 5 gives the word order of every
-- Float read here. KOSTAL says the setting matters for Float registers, but
-- no site has confirmed it. A wrong order does not fail loudly. 21.5 °C in
-- swapped words decodes as a tiny number near 0, which passes the range
-- check, so a wrong order gives plausible but wrong values.
--
-- The word order and the battery type are learned once and held for the
-- run. Changing the byte-order setting or fitting a battery on the inverter
-- needs a driver restart before the driver sees it.
----------------------------------------------------------------------------

local REG_BYTE_ORDER     = 5
local REG_BATTERY_TYPE   = 588
local REG_BATTERY_TEMP   = 214
local REG_BATTERY_LIMITS = 1076

-- nil until register 5 has answered; then true for CDAB, false for ABCD.
local float_low_word_first = nil
-- nil until register 588 has answered.
local battery_present = nil

-- IEEE-754 float32 from two 16-bit words, high word first, or nil for NaN
-- and infinity. Works on the halves so a 32-bit Lua build cannot flip the
-- sign (docs/WRITING-A-DRIVER.md, "Numbers").
local function f32_from_words(hi, lo)
    hi = hi % 0x10000
    lo = lo % 0x10000
    local sign = 1
    if hi >= 0x8000 then sign = -1; hi = hi - 0x8000 end
    local exponent = math.floor(hi / 128)
    local mantissa = (hi % 128) * 65536 + lo
    if exponent == 0xFF then return nil end
    if exponent == 0 then return sign * mantissa * 2 ^ -149 end
    return sign * (1 + mantissa / 0x800000) * 2 ^ (exponent - 127)
end

-- The Float at regs[i], regs[i + 1] in the order register 5 reported.
local function kostal_float(regs, i)
    if float_low_word_first == nil or not regs then return nil end
    local first, second = regs[i], regs[i + 1]
    if first == nil or second == nil then return nil end
    if float_low_word_first then return f32_from_words(second, first) end
    return f32_from_words(first, second)
end

-- A value outside these bounds is a sentinel or a decoding slip, not a
-- reading, so it is left out rather than sent.
local function plausible_temp_c(v)
    if v == nil or v ~= v or v < -40 or v > 100 then return nil end
    return v
end

local function plausible_power_w(v)
    if v == nil or v ~= v or v < 0 or v > 100000 then return nil end
    return v
end

-- Learn the word order and whether a battery is fitted. Both are settings,
-- so each is read until it answers once (paced by probe_read) and kept
-- for the run; a change on the inverter takes effect after a driver
-- restart, which reads them again.
local function learn_battery_setup()
    if float_low_word_first == nil then
        local regs = probe_read(REG_BYTE_ORDER, 1, "holding")
        if regs then
            if regs[1] == 0 then float_low_word_first = true
            elseif regs[1] == 1 then float_low_word_first = false end
        end
    end
    if battery_present == nil then
        -- One word only. Older firmware has a U16 here. On 3.07.03 and later
        -- it is a U32: with the default CDAB order the first word is the low
        -- one, which holds every type code but M-TEC's. With ABCD it is the
        -- high word, 0 for those types, so the battery reads as absent and
        -- its fields are left out rather than guessed.
        local regs = probe_read(REG_BATTERY_TYPE, 1, "holding")
        if regs then battery_present = (regs[1] ~= 0) end
    end
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

local sn_read = false

function driver_init(config)
    host.set_make("Kostal")
    host.log("info", "Kostal: initialised, SunSpec Modbus TCP (holding registers)")
end

local function read_serial()
    -- SunSpec Common Model 1: SN at regs 40052-40067, 16 regs = 32 chars
    -- ASCII. NOTE: 40004-40019 is Md (manufacturer), 40020-40035 is Opt
    -- (model string) — NOT serial number.
    local sn_regs = probe_read(40052, 16, "holding")
    if not sn_regs then return end
    local sn = ""
    for i = 1, 16 do
        local hi = math.floor(sn_regs[i] / 256)
        local lo = sn_regs[i] % 256
        if hi > 32 and hi < 127 then sn = sn .. string.char(hi) end
        if lo > 32 and lo < 127 then sn = sn .. string.char(lo) end
    end
    if string.len(sn) > 0 then
        host.set_sn(sn)
        sn_read = true
    end
end

-- A field whose register or scale factor did not answer is left out, never
-- sent as zero. PV, battery and meter go out only when their power answered.
local function poll_once()
    -- -----------------------------------------------------------------
    -- Scale factors (SunSpec inverter model 103)
    -- -----------------------------------------------------------------
    local ac_power_sf = read_i16(40084)  -- AC power SF
    local hz_sf       = read_i16(40086)  -- Hz SF
    local energy_sf   = read_i16(40095)  -- Lifetime energy SF
    local temp_sf     = read_i16(40106)  -- Heatsink temp SF

    -- MPPT scale factors (SunSpec model 160, base 40253)
    local mppt_a_sf   = read_i16(40255)  -- DCA_SF (+2 from base)
    local mppt_v_sf   = read_i16(40256)  -- DCV_SF (+3 from base)

    -- -----------------------------------------------------------------
    -- PV (SunSpec inverter model 103)
    -- -----------------------------------------------------------------
    local ac_w        = scaled(read_i16(40083), ac_power_sf)
    local hz          = scaled(read_u16(40085), hz_sf)
    local lifetime_wh = scaled(read_u32_be(40093), energy_sf)

    -- Inverter temperature: value and scale factor both have to answer, and
    -- -32768 (0x8000) is SunSpec's "not implemented". Left out otherwise:
    -- 0 °C is a reading, not a placeholder.
    local temp_raw = read_i16(40103)
    local temp_c   = nil
    if temp_raw ~= -32768 then
        temp_c = plausible_temp_c(scaled(temp_raw, temp_sf))
    end

    -- MPPT1: module 1 current @ 40260, voltage @ 40261
    local mppt1_a = scaled(read_u16(40260), mppt_a_sf)
    local mppt1_v = scaled(read_u16(40261), mppt_v_sf)

    -- MPPT2: module 2 current @ 40280, voltage @ 40281
    local mppt2_a = scaled(read_u16(40280), mppt_a_sf)
    local mppt2_v = scaled(read_u16(40281), mppt_v_sf)

    -- PV emit: w is always negative (generation leaves the array)
    if ac_w ~= nil then
        host.emit("pv", {
            w           = -ac_w,
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            lifetime_wh = lifetime_wh,
            temp_c      = temp_c,
        })
    end
    metric("pv_mppt1_v",      mppt1_v)
    metric("pv_mppt1_a",      mppt1_a)
    metric("pv_mppt2_v",      mppt2_v)
    metric("pv_mppt2_a",      mppt2_a)
    metric("inverter_temp_c", temp_c)
    metric("grid_hz",         hz)

    -- -----------------------------------------------------------------
    -- Battery (SunSpec storage model 124 — Kostal custom offsets)
    -- -----------------------------------------------------------------
    -- SoC @ 40137, %; battery power @ 40138, i16 W (+ = charge, - = discharge)
    local bat_soc_raw = read_u16(40137)
    local bat_soc     = bat_soc_raw and bat_soc_raw / 100.0 or nil

    -- Kostal reports battery power with EMS-compatible sign already:
    -- positive = charging, negative = discharging.
    local bat_w = read_i16(40138)

    -- What the battery can do now; see the register list near the top.
    -- Each field is left out when its read fails, when the word order is
    -- not yet known, or when no battery is fitted.
    learn_battery_setup()
    local bat_temp, avail_charge_w, avail_discharge_w = nil, nil, nil
    if battery_present and float_low_word_first ~= nil then
        bat_temp = plausible_temp_c(kostal_float(
            probe_read(REG_BATTERY_TEMP, 2, "holding"), 1))
        local lim_regs = probe_read(REG_BATTERY_LIMITS, 4, "holding")
        avail_charge_w    = plausible_power_w(kostal_float(lim_regs, 1))
        avail_discharge_w = plausible_power_w(kostal_float(lim_regs, 3))
    end

    if bat_w ~= nil then
        host.emit("battery", {
            w                     = bat_w,
            soc                   = bat_soc,
            temperature_C         = bat_temp,
            available_charge_W    = avail_charge_w,
            available_discharge_W = avail_discharge_w,
        })
    end
    metric("battery_temp_c",                bat_temp)
    metric("battery_available_charge_w",    avail_charge_w)
    metric("battery_available_discharge_w", avail_discharge_w)

    -- -----------------------------------------------------------------
    -- Meter (SunSpec meter model 203 — Kostal custom offsets)
    -- -----------------------------------------------------------------
    local meter_w_sf      = read_i16(40210)  -- total W SF (also phase W SF)
    local meter_a_sf      = read_i16(40194)  -- per-phase A SF
    local meter_v_sf      = read_i16(40203)  -- per-phase V SF
    local meter_energy_sf = read_i16(40242)  -- meter energy SF

    -- Total grid power: 40100, I16 (Kostal reports meter W at inverter 40100)
    -- SunSpec convention at this map negates vs site convention (+ = export).
    -- Flip to site convention: + = import, - = export.
    local meter_w = negate(scaled(read_i16(40100), meter_w_sf))

    -- Per-phase current: 40191-40193, I16
    local l1_a, l2_a, l3_a = nil, nil, nil
    local la_regs = probe_read(40191, 3, "holding")
    if la_regs then
        l1_a = negate(scaled(host.decode_i16(la_regs[1]), meter_a_sf))
        l2_a = negate(scaled(host.decode_i16(la_regs[2]), meter_a_sf))
        l3_a = negate(scaled(host.decode_i16(la_regs[3]), meter_a_sf))
    end

    -- Per-phase voltage: 40196-40198, I16
    local l1_v, l2_v, l3_v = nil, nil, nil
    local lv_regs = probe_read(40196, 3, "holding")
    if lv_regs then
        l1_v = scaled(host.decode_i16(lv_regs[1]), meter_v_sf)
        l2_v = scaled(host.decode_i16(lv_regs[2]), meter_v_sf)
        l3_v = scaled(host.decode_i16(lv_regs[3]), meter_v_sf)
    end

    -- Per-phase power: 40207-40209, I16
    local l1_w, l2_w, l3_w = nil, nil, nil
    local lw_regs = probe_read(40207, 3, "holding")
    if lw_regs then
        l1_w = negate(scaled(host.decode_i16(lw_regs[1]), meter_w_sf))
        l2_w = negate(scaled(host.decode_i16(lw_regs[2]), meter_w_sf))
        l3_w = negate(scaled(host.decode_i16(lw_regs[3]), meter_w_sf))
    end

    -- Energy counters: 40226-40227 export, 40234-40235 import, U32 BE
    local export_wh = scaled(read_u32_be(40226), meter_energy_sf)
    local import_wh = scaled(read_u32_be(40234), meter_energy_sf)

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

    -- The serial last, and only once the inverter has answered this poll:
    -- a read that times out makes the host skip the rest of the poll.
    if not sn_read and poll_answered then read_serial() end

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
-- Control (READ-ONLY for this driver — Kostal write map is tier-locked)
----------------------------------------------------------------------------

function driver_command(action, power_w, cmd)
    -- Read-only driver: accept "init" (EMS handshake) and ignore the rest.
    if action == "init" then
        return true
    end
    return false
end

function driver_default_mode()
    -- Read-only driver — device stays in its own autonomous mode.
end

function driver_cleanup()
    float_low_word_first = nil
    battery_present = nil
    sn_read = false
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
