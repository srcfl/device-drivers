-- fronius_smart_meter.lua
-- Fronius Smart Meter (three-phase energy meter) driver
-- Emits: Meter (read-only)
-- Protocol: Modbus TCP (SunSpec), ALL HOLDING registers, F32 BE throughout
-- Ported from sourceful-hugin/device-support/drivers/lua/fronius_smart_meter.lua
-- Port notes (v2.1 API drift vs hugin):
--   host.log(msg)           → host.log("info", msg)
--   host.decode_u32/i32     → _be variants
--   host.decode_f32         → inline IEEE-754 (two u16, big-endian words)

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "fronius_smart_meter",
  name         = "Fronius Smart Meter",
  manufacturer = "Fronius",
  version      = "2.2.0",
  protocols    = { "modbus" },
  measurement_version = 1,
  capabilities = { "meter" },
  read_only    = true,
  description  = "Fronius Smart Meter three-phase energy meter via Modbus TCP (SunSpec).",
  setup_hint   = "Switch on Modbus TCP in the inverter with data type float. The meter's Unit ID is 200, or 240 on an older inverter.",
  homepage     = "https://www.fronius.com",
  authors      = { "FTW contributors" },
  tested_models = { "Smart Meter 50kA-3", "Smart Meter 63A-3", "Smart Meter TS 65A-3" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 200,
  },
}
--
-- Register map (all HOLDING, all SunSpec F32 BE pairs — hi word first):
--   40069             — SunSpec model: 211, 212 or 213 is a meter in float form
--   40073/40075/40077 — per-phase current (A)
--   40081/40083/40085 — per-phase voltage (V)
--   40095             — grid frequency (Hz)
--   40097             — total AC power (W)  positive = importing from grid
--   40099/40101/40103 — per-phase power (W)
--   40129             — total export energy (Wh)  lifetime counter
--   40137             — total import energy (Wh)  lifetime counter
--
-- These are Modbus addresses, which count from 0. Fronius's own table counts
-- registers from 1 and lists total power as 40098. Up to 2.1.4 the driver used
-- those numbers as addresses, so every value was read one register too late.
--
-- The meter answers through the inverter, at its own Unit ID: 200 on a GEN24,
-- 240 on a Datamanager. Unit ID 1 is the inverter itself.
--
-- Sign convention (site/EMS):
--   meter.w  : positive = importing from grid, negative = exporting
-- Fronius Smart Meter already reports import-positive, no flip needed.
--
-- This driver complements drivers/fronius.lua (inverter). Mark the meter
-- entry in config.yaml as `is_site_meter: true` when it's the household
-- grid-connection meter.

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- Local decoder (replaces host.decode_f32 from hugin v1.x)
----------------------------------------------------------------------------

-- Decode IEEE 754 single-precision float from two u16 registers,
-- big-endian word order: hi = first register, lo = second.
-- Returns nil for NaN / ±Inf (SunSpec "not implemented" sentinel is
-- 0x7FC00000): the field is left out. Up to 2.1.3 they decoded as 0.
--
-- Works on the 16-bit halves (docs/WRITING-A-DRIVER.md, "Numbers"). Up to
-- 2.1.3 it built the 32-bit word and compared it with 0x80000000, which is
-- negative where Lua integers are 32 bits, so every float decoded wrong
-- there. FTW uses wider numbers and was not affected.
local function decode_f32_be(hi, lo)
    hi = hi % 0x10000
    lo = lo % 0x10000
    local sign = 1
    if hi >= 0x8000 then
        sign = -1
        hi = hi - 0x8000
    end
    local exp = math.floor(hi / 0x80)
    local frac = (hi % 0x80) * 0x10000 + lo
    if exp == 0xFF then
        return nil  -- NaN or Inf → not present
    end
    local value
    if exp == 0 then
        -- Subnormal (or zero)
        value = frac / 0x800000 * (2 ^ -126)
    else
        value = (1 + frac / 0x800000) * (2 ^ (exp - 127))
    end
    return sign * value
end

----------------------------------------------------------------------------
-- Bounded register probe
----------------------------------------------------------------------------

-- The host counts every failed host.modbus_read against the poll whether or
-- not Lua caught it, and a driver that keeps failing one read while it
-- reports is marked offline. So a register that misses three times is asked
-- again every five minutes rather than on every poll. Three, because one miss
-- can be a slow link. Five minutes, because Core keeps a poll fresh when the
-- meter refuses one read and others answer, and a register that answers
-- again is back within minutes instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is a meter that is off, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the meter up on the first poll it answers. Up to 2.1.3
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
                "Fronius Smart Meter: register %d answers again", addr))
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
                    "Fronius Smart Meter: register %d did not answer %d " ..
                    "times; asking again every %d minutes", addr,
                    GIVE_UP_AFTER, math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

-- Helper: read a contiguous F32 BE pair at `addr` and return the decoded
-- float. On Modbus error, a register not asked this poll, NaN or infinity,
-- returns nil so callers can omit the field or skip the emit rather than
-- publishing a fabricated 0 W.
local function read_f32(addr)
    local regs = probe_read(addr, 2, "holding")
    if regs then
        return decode_f32_be(regs[1], regs[2])
    end
    return nil
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Fronius")
    -- Smart Meter has no accessible serial block; set_sn is skipped.
    -- device_id falls back to mac:<arp> or ep:<endpoint>.
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

-- What answers at this address, by its SunSpec model. An inverter (101-103,
-- 111-113) or a meter in whole-number form (201-204) has other values at the
-- registers below, so nothing is sent. Anything else is read as before.
local model_checked = false
local wrong_model_logged = false

local function wrong_model()
    if model_checked then return false end
    local regs = probe_read(40069, 1, "holding")
    if not regs then return false end
    local why
    if regs[1] >= 101 and regs[1] <= 113 then
        why = "this Unit ID is the inverter; the meter's is 200, or 240 on an older inverter"
    elseif regs[1] >= 201 and regs[1] <= 204 then
        why = "the inverter sends whole numbers; set its Modbus data type to float"
    end
    if why == nil then
        model_checked = true
        return false
    end
    if not wrong_model_logged then
        wrong_model_logged = true
        host.log("warn", "Fronius Smart Meter: no reading, " .. why)
    end
    return true
end

local function poll_once()
    if wrong_model() then return 5000 end

    -- Total AC power (W) — Fronius: positive = import, matches site convention.
    -- Without it there is no trustworthy site-meter reading; do not emit a
    -- fabricated 0 W while the meter does not answer.
    local total_w = read_f32(40097)
    if total_w == nil then
        return 5000
    end

    -- Optional phase / energy fields: omit nil rather than coercing to 0.
    local l1_a = read_f32(40073)
    local l2_a = read_f32(40075)
    local l3_a = read_f32(40077)
    local l1_v = read_f32(40081)
    local l2_v = read_f32(40083)
    local l3_v = read_f32(40085)
    local hz = read_f32(40095)
    local l1_w = read_f32(40099)
    local l2_w = read_f32(40101)
    local l3_w = read_f32(40103)
    local export_wh = read_f32(40129)
    local import_wh = read_f32(40137)

    local meter = { w = total_w }
    if l1_w ~= nil then meter.l1_w = l1_w end
    if l2_w ~= nil then meter.l2_w = l2_w end
    if l3_w ~= nil then meter.l3_w = l3_w end
    if l1_v ~= nil then meter.l1_v = l1_v end
    if l2_v ~= nil then meter.l2_v = l2_v end
    if l3_v ~= nil then meter.l3_v = l3_v end
    if l1_a ~= nil then meter.l1_a = l1_a end
    if l2_a ~= nil then meter.l2_a = l2_a end
    if l3_a ~= nil then meter.l3_a = l3_a end
    if hz ~= nil then meter.hz = hz end
    if import_wh ~= nil then meter.import_wh = import_wh end
    if export_wh ~= nil then meter.export_wh = export_wh end

    host.emit("meter", meter)
    if l1_w ~= nil then host.emit_metric("meter_l1_w", l1_w) end
    if l2_w ~= nil then host.emit_metric("meter_l2_w", l2_w) end
    if l3_w ~= nil then host.emit_metric("meter_l3_w", l3_w) end
    if l1_v ~= nil then host.emit_metric("meter_l1_v", l1_v) end
    if l2_v ~= nil then host.emit_metric("meter_l2_v", l2_v) end
    if l3_v ~= nil then host.emit_metric("meter_l3_v", l3_v) end
    if l1_a ~= nil then host.emit_metric("meter_l1_a", l1_a) end
    if l2_a ~= nil then host.emit_metric("meter_l2_a", l2_a) end
    if l3_a ~= nil then host.emit_metric("meter_l3_a", l3_a) end
    if hz ~= nil then host.emit_metric("grid_hz", hz) end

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
-- Control (READ-ONLY — meter exposes no writable registers)
----------------------------------------------------------------------------

function driver_command(action, power_w, cmd)
    if action == "init" or action == "deinit" then
        return true
    end
    host.log("warn", "Fronius Smart Meter: read-only driver, ignoring action=" .. tostring(action))
    return false
end

function driver_default_mode()
    -- Read-only: nothing to revert.
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
