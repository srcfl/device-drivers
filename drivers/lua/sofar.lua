-- Sofar Solar HYD Series Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP, ALL HOLDING registers (FC 0x03), Big-Endian word order
--
-- Ported from sourceful-hugin/device-support/drivers/lua/sofar.lua
-- for FTW Lua host v2.1.
--
-- Register map derived from the wills106/homeassistant-solax-modbus
-- community project. Hex register addresses converted to decimal here.
--
-- Sign convention (site convention — positive W = INTO the site):
--   pv.w:       always negative (generation)
--   battery.w:  positive = charging, negative = discharging
--   meter.w:    positive = import from grid, negative = export
--
-- Sofar reports:
--   battery power (reg 1542) signed, positive = charge (matches site)
--   meter power   (reg 530)  signed, positive = import (matches site)
--   PV power      (reg 1414) unsigned magnitude (driver negates for site)
--
-- Read-only driver: no control surface implemented.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "sofar",
  name         = "Sofar hybrid inverter",
  manufacturer = "Sofar Solar",
  version      = "2.2.1",
  protocols    = { "modbus" },
  capabilities = { "meter", "pv", "battery" },
  read_only    = true,
  description  = "Sofar Solar HYD-ES / HYD-EP hybrid inverters via Modbus TCP.",
  homepage     = "https://www.sofarsolar.com",
  authors      = { "FTW contributors" },
  tested_models = { "HYD-ES", "HYD-EP" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- Absent-register guard
----------------------------------------------------------------------------
-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it. So a register this driver can live without must not be
-- read on every poll once the device has made clear it will not answer --
-- otherwise the poll keeps failing, the stale-telemetry watchdog marks the
-- device offline, and the site reports nothing at all instead of one field
-- less.
--
-- Three strikes rather than one: a single miss is more often a slow link
-- than a missing register. After that a register is asked again every five
-- minutes rather than never. Core keeps a poll fresh when the inverter
-- refuses one read and others answer, so one refused read in sixty polls is
-- cheap, and a register that answers again is back within minutes instead
-- of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is an inverter asleep, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the inverter up on the first poll it answers. Up to 2.2.0
-- such a start used up every try and the driver sent nothing until restart.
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
    if type(regs) ~= "table" then return false end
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
                "Sofar: register %d answers again", addr))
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
                    "Sofar: register %d did not answer %d times; asking " ..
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
-- SofarSolar's Modbus Communication Protocol (V1.2, 2 December 2020):
--   0x0607 (1543)  Temperature_Env_Bat1   I16, 1 C, "battery ambient
--                                         temperature, string 1"
--   0x041A (1050)  Temperature_HeatSink1  I16, 1 C
-- The map has no live BMS charge or discharge limit. 0x104B/0x104C
-- (BatConfig current limits) are settings the installer writes, not what
-- the BMS allows now, and the 0x9000 pack block needs a write to select a
-- pack. So this driver reports no available_* figures.
----------------------------------------------------------------------------

-- A temperature outside -40..100 C is a sentinel or a misread, so it is
-- dropped, never clamped.
local function plausible_temp(c)
    if c == nil or c ~= c then return nil end
    if c < -40 or c > 100 then return nil end
    return c
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Sofar")
    host.log("info", "Sofar HYD: driver_init")
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power answered.
local function poll_once()
    -- ---- PV ----

    -- PV1 V/A: 1412-1413 (0x0584-0x0585). U16 × 0.1 V, U16 × 0.01 A.
    local pv1_regs = probe_read(1412, 2, "holding")
    local mppt1_v, mppt1_a
    if pv1_regs then
        mppt1_v = pv1_regs[1] * 0.1
        mppt1_a = pv1_regs[2] * 0.01
    end

    -- PV total power: 1414 (0x0586). U16, 10 W resolution.
    local pvw_regs = probe_read(1414, 1, "holding")
    local pv_w
    if pvw_regs then
        pv_w = pvw_regs[1] * 10
    end

    -- PV2 V/A: 1415-1416 (0x0587-0x0588). U16 × 0.1 V, U16 × 0.01 A.
    local pv2_regs = probe_read(1415, 2, "holding")
    local mppt2_v, mppt2_a
    if pv2_regs then
        mppt2_v = pv2_regs[1] * 0.1
        mppt2_a = pv2_regs[2] * 0.01
    end

    -- Grid frequency: 524 (0x020C). U16 × 0.01 Hz.
    local hz_regs = probe_read(524, 1, "holding")
    local hz
    if hz_regs then
        hz = hz_regs[1] * 0.01
    end

    -- PV lifetime yield: 1668-1669 (0x0684-0x0685). U32 BE × 0.1 kWh.
    local pvgen_regs = probe_read(1668, 2, "holding")
    local pv_gen_wh
    if pvgen_regs then
        pv_gen_wh = host.decode_u32_be(pvgen_regs[1], pvgen_regs[2]) * 0.1 * 1000
    end

    -- Emit PV telemetry (site convention: generation is negative).
    if pv_w ~= nil then
        host.emit("pv", {
            w           = -pv_w,
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            lifetime_wh = pv_gen_wh,
        })
    end
    metric("pv_mppt1_v", mppt1_v)
    metric("pv_mppt1_a", mppt1_a)
    metric("pv_mppt2_v", mppt2_v)
    metric("pv_mppt2_a", mppt2_a)
    metric("grid_hz",    hz)

    -- ---- Battery ----

    -- Battery voltage: 1540 (0x0604). U16 × 0.1 V.
    local bv_regs = probe_read(1540, 1, "holding")
    local bat_v
    if bv_regs then
        bat_v = bv_regs[1] * 0.1
    end

    -- Battery current: 1541 (0x0605). I16 × 0.01 A.
    local ba_regs = probe_read(1541, 1, "holding")
    local bat_a
    if ba_regs then
        bat_a = host.decode_i16(ba_regs[1]) * 0.01
    end

    -- Battery power: 1542 (0x0606). I16, 10 W resolution.
    -- Sofar sign: positive = charge, negative = discharge (matches site convention).
    local bw_regs = probe_read(1542, 1, "holding")
    local bat_w
    if bw_regs then
        bat_w = host.decode_i16(bw_regs[1]) * 10
    end

    -- Battery temperature: 1543 (0x0607). I16, °C. Only with a battery
    -- voltage in this poll: a hybrid without a pack answers 0, and 0 C
    -- reads as a cold battery.
    local btemp_regs = probe_read(1543, 1, "holding")
    local bat_temp
    if btemp_regs and bat_v ~= nil and bat_v > 0 then
        bat_temp = plausible_temp(host.decode_i16(btemp_regs[1]))
    end

    -- Battery SoC: 1544 (0x0608). U16 percent → 0..1 fraction.
    local bsoc_regs = probe_read(1544, 1, "holding")
    local bat_soc
    if bsoc_regs then
        bat_soc = bsoc_regs[1] / 100
    end

    if bat_w ~= nil then
        host.emit("battery", {
            w      = bat_w,
            v      = bat_v,
            a      = bat_a,
            soc    = bat_soc,
            temp_c = bat_temp,
        })
    end
    metric("battery_dc_v",   bat_v)
    metric("battery_dc_a",   bat_a)
    if bat_temp ~= nil then
        host.emit_metric("battery_temp_c", bat_temp)
    end

    -- Inverter heat sink temperature: 1050 (0x041A). I16, °C.
    local itemp_regs = probe_read(1050, 1, "holding")
    if itemp_regs then
        local inv_temp = plausible_temp(host.decode_i16(itemp_regs[1]))
        if inv_temp ~= nil then
            host.emit_metric("inverter_temp_c", inv_temp)
        end
    end

    -- ---- Meter ----

    -- Grid total power: 530 (0x0212). I16, 10 W resolution.
    -- Sofar sign: positive = import (matches site convention).
    local mw_regs = probe_read(530, 1, "holding")
    local meter_w
    if mw_regs then
        meter_w = host.decode_i16(mw_regs[1]) * 10
    end

    -- Per-phase V/A interleaved: 518-523 (0x0206-0x020B).
    --   518 L1_v, 519 L1_a, 520 L2_v, 521 L2_a, 522 L3_v, 523 L3_a
    --   voltages U16 × 0.1 V, currents U16 × 0.01 A.
    local phase_regs = probe_read(518, 6, "holding")
    local l1_v, l1_a, l2_v, l2_a, l3_v, l3_a
    if phase_regs then
        l1_v = phase_regs[1] * 0.1
        l1_a = phase_regs[2] * 0.01
        l2_v = phase_regs[3] * 0.1
        l2_a = phase_regs[4] * 0.01
        l3_v = phase_regs[5] * 0.1
        l3_a = phase_regs[6] * 0.01
    end

    -- Import energy: 1672-1673 (0x0688-0x0689). U32 BE × 0.1 kWh.
    local imp_regs = probe_read(1672, 2, "holding")
    local import_wh
    if imp_regs then
        import_wh = host.decode_u32_be(imp_regs[1], imp_regs[2]) * 0.1 * 1000
    end

    -- Export energy: 1674-1675 (0x068A-0x068B). U32 BE × 0.1 kWh.
    local exp_regs = probe_read(1674, 2, "holding")
    local export_wh
    if exp_regs then
        export_wh = host.decode_u32_be(exp_regs[1], exp_regs[2]) * 0.1 * 1000
    end

    if meter_w ~= nil then
        host.emit("meter", {
            w         = meter_w,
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
    metric("meter_l1_v", l1_v)
    metric("meter_l2_v", l2_v)
    metric("meter_l3_v", l3_v)
    metric("meter_l1_a", l1_a)
    metric("meter_l2_a", l2_a)
    metric("meter_l3_a", l3_a)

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
-- Control (not yet implemented — read-only driver)
----------------------------------------------------------------------------

function driver_command(action, power_w, cmd)
    host.log("warn", "Sofar: control not implemented, ignoring action=" .. tostring(action))
    return false
end

function driver_default_mode()
    -- No control surface → nothing to revert. The device already runs
    -- autonomously in its configured mode.
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
