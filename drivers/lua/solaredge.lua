-- solaredge.lua
-- SolarEdge inverter + meter driver (SunSpec over Modbus TCP).
-- Emits: PV, Meter. READ-ONLY. Tested on HD-Wave and StorEdge.
--
-- Ported from sourceful-hugin/device-support/drivers/lua/solaredge.lua.
-- Differences vs hugin source:
--   * Uses FTW v2.1 host idiom (host.log(level,msg), decode_u32_be,
--     host.emit_metric).
--   * SunSpec scale factor + pow10 applied inline in Lua (host.scale is
--     not available in v2.1).
--   * Adds SunSpec common-block SN read (register 40052, 16 regs ASCII)
--     so device identity resolves to make:serial.
--   * Diagnostics (MPPT, heatsink, grid Hz, per-phase) routed through
--     host.emit_metric into the long-format TS DB.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "solaredge",
  name         = "SolarEdge inverter + meter",
  manufacturer = "SolarEdge",
  version      = "2.3.0",
  protocols    = { "modbus" },
  ports        = { 502, 1502 },
  capabilities = { "meter", "pv", "pv-curtail" },
  description  = "SolarEdge HD-Wave / StorEdge via Modbus TCP (SunSpec) with PV active-power-limit curtail.",
  homepage     = "https://www.solaredge.com",
  authors      = { "FTW contributors" },
  tested_models = { "HD-Wave", "StorEdge" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Curtail path (F000/F001 registers) not yet verified against live hardware on a FTW site. The meter's total power (register 40206) and its sign have not been compared with a real meter.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}
--
-- PV curtail (action="curtail" / "curtail_disable")
--
-- Uses SolarEdge's proprietary "Advanced Power Control" registers
-- (Application Note: Power Reduction Interface):
--   0xF000 (61440)  Advanced Power Control enable: 0 = off, 1 = on
--   0xF001 (61441)  Active Power Limit:           u16, percent 0..100
-- Writes go to FC 0x06 (single-register holding write) via
-- host.modbus_write. SetApp setting "Limit Control Mode = Export
-- Control / Production" must be enabled on the inverter — without it,
-- writes succeed but the inverter ignores the limit.
--
-- power_w → percent conversion uses `nominal_w` from the YAML driver
-- config block (the inverter's rated active power output in W). If
-- nominal_w isn't set, curtail logs a warning and returns false so the
-- operator notices the missing config rather than silently producing
-- bogus limits.
--
-- Failsafe: F000/F001 do NOT auto-revert on SolarEdge. The driver
-- writes F000=0 on `curtail_disable`, `deinit`, and `driver_cleanup`.
-- If the daemon dies unexpectedly while curtailed, the inverter stays
-- capped until SetApp manually clears it.
--
-- SunSpec register map (FC 0x04 / "input" on SolarEdge; they intentionally
-- mirror the SunSpec common + inverter + meter blocks there):
--
--   Common block (device identity):
--     40052-40067  SN (16 regs, ASCII, null-padded)
--
--   Inverter model (101/102/103):
--     40083        AC power (I16)        * 10^ac_power_sf
--     40084        AC power SF (I16)
--     40085        Frequency (U16)       * 10^hz_sf
--     40086        Frequency SF (I16)
--     40093-40094  Lifetime Wh (U32 BE)  * 10^energy_sf
--     40095        Energy SF (I16 via i16 decode; datasheet calls it U16)
--     40100-40101  DC power and its SF: the inverter's, not the meter's
--     40103        Heat-sink °C (I16)    * 10^temp_sf
--     40106        Temp SF (I16)
--     40123        MPPT current SF (I16)
--     40124        MPPT voltage SF (I16)
--     40140-40141  MPPT1 A/V (U16 each)
--     40160-40161  MPPT2 A/V (U16 each)
--
--   Meter model (201-204, one layout; 201 is single phase, 203 is 3-phase
--   wye). Its block starts at 40188 with the model number, and the driver
--   reads a meter only when a meter's number is there. An inverter without a
--   meter, or with another block at that address, sends no meter: the
--   addresses below would then hold something else. Offsets from 40188 are
--   those pixii.lua reads from 40234 (total W +18, phase W +19, W SF +22).
--     40188        Model number (U16)
--     40191-40193  Per-phase A (I16)     * 10^meter_a_sf
--     40194        Meter A SF (I16)
--     40196-40198  Per-phase V (I16)     * 10^meter_v_sf
--     40203        Meter V SF (I16)
--     40206        Total W (I16)         * 10^meter_w_sf
--     40207-40209  Per-phase W (I16)     * 10^meter_w_sf
--     40210        Meter W SF (I16)
--     40226-40227  Export Wh (U32 BE)    * 10^meter_energy_sf
--     40234-40235  Import Wh (U32 BE)    * 10^meter_energy_sf
--     40242        Meter energy SF (I16)
--
-- Sign translation to site convention (positive = into site):
--   AC power out of the inverter = generation → PV w = -ac_w.
--   SolarEdge meter reports with utility-meter convention inverted
--   (+ = export in their datasheet), so we negate W and A to match
--   site convention (+ = import).

PROTOCOL = "modbus"

-- Cached per-device metadata. Scale factors are factory-set constants
-- (SunSpec guarantees they never change during a session), so we read
-- them once and cache. That cuts 11 Modbus round trips per poll. A factor
-- stays nil until it answers and is asked on each poll until then; a value
-- whose factor is nil is left out. Up to 2.1.1 a factor that did not answer
-- read as 0 and was accepted after five polls, so an inverter silent at
-- start-up had its values sent unscaled for the whole run.
local sn_read = false
local sf_cache = {}
-- True once 40188 has held a meter's model number.
local has_meter = false

-- Curtail state. nominal_w comes from the YAML driver config block.
-- curtail_active is true from the first try at a cap until a release holds.
local nominal_w = 0
local curtail_active = false
-- When the inverter last answered a release in driver_default_mode, so that
-- it is written at most once a minute.
local RELEASE_RETRY_MS = 60000
local release_try_ms = nil
-- Whether the last write failed on the link rather than at the inverter.
local link_failed = false

-- SolarEdge "Advanced Power Control" register addresses (proprietary).
local REG_APC_ENABLE = 61440  -- 0xF000  u16  0 = disabled, 1 = enabled
local REG_APC_LIMIT  = 61441  -- 0xF001  u16  percent 0..100

----------------------------------------------------------------------------
-- SunSpec helpers
----------------------------------------------------------------------------

-- Raw integer power of ten — avoids math.pow (Lua 5.1 still has it, but
-- 5.3+ removed it and we prefer portable code). Scale factors are small
-- integers, typically -3..+3, so a fixed table is fastest and clearest.
local POW10 = {
    [-6] = 1e-6, [-5] = 1e-5, [-4] = 1e-4, [-3] = 1e-3,
    [-2] = 1e-2, [-1] = 1e-1, [0] = 1,
    [1] = 10, [2] = 100, [3] = 1000, [4] = 10000, [5] = 100000, [6] = 1e6,
}

-- Apply a SunSpec scale factor inline:  value * 10^sf.
-- value may be any lua number (already decoded i16/u16/u32/i32). nil when
-- either is missing, but 0 is 0 on any scale.
local function scale(value, sf)
    if value == nil or value == 0 then return value end
    if sf == nil then return nil end
    return value * POW10[sf]
end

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
-- Poll-path reads only. driver_fingerprint has its own unbounded reads on
-- purpose (see the note there), and the curtail path writes rather than reads,
-- so nothing here can veto a command.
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
                "SolarEdge: register %d answers again", addr))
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
                    "SolarEdge: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

-- Read a single register and return it as an i16 (signed) scale factor, or
-- nil when the read fails.
-- A register that holds no scale factor counts as missing, so its values are
-- left out. SunSpec writes 0x8000 for "none", and with a meter's common block
-- at 40121 the MPPT factors' addresses hold the meter maker's name.
local function read_sf(addr)
    local regs = probe_read(addr, 1, "input")
    local sf = regs and host.decode_i16(regs[1])
    return POW10[sf] and sf or nil
end

-- Every SunSpec scale factor we need, in read order. A factor is kept once
-- read, so the meter's wait until the meter is known to be there.
local INVERTER_FACTORS = {
    { "ac_power",     40084 },
    { "hz",           40086 },
    { "energy",       40095 },
    { "temp",         40106 },
    { "mppt_a",       40123 },
    { "mppt_v",       40124 },
}
local METER_FACTORS = {
    { "meter_w",      40210 },
    { "meter_a",      40194 },
    { "meter_v",      40203 },
    { "meter_energy", 40242 },
}

-- Read each factor not yet known into sf_cache.
local function load_scale_factors(factors)
    for _, f in ipairs(factors) do
        if sf_cache[f[1]] == nil then sf_cache[f[1]] = read_sf(f[2]) end
    end
end

-- Decode a null-/space-padded ASCII string from a run of registers
-- (SunSpec common-block strings — high byte first inside each reg).
local function decode_ascii(regs, n)
    local s = ""
    for i = 1, n do
        local r = regs[i] or 0
        local hi = math.floor(r / 256)
        local lo = r % 256
        if hi > 32 and hi < 127 then s = s .. string.char(hi) end
        if lo > 32 and lo < 127 then s = s .. string.char(lo) end
    end
    return s
end

----------------------------------------------------------------------------
-- Fingerprint
----------------------------------------------------------------------------

-- driver_fingerprint() — passive probe used by /api/drivers/fingerprint to
-- auto-detect what's listening on a Modbus endpoint. NEVER writes to the
-- device (no curtail-register access here). Tri-state:
--   true  → SunSpec common block reports manufacturer "SolarEdge"
--   false → responded, but it's a non-SolarEdge device (no SunSpec marker,
--           or a SunSpec marker from another vendor)
--   nil    → couldn't read (wrong unit id, not Modbus, timeout) → inconclusive
--
-- These reads deliberately do NOT go through probe_read. Nothing here runs
-- from driver_poll, so a failure costs no failed poll; and this is the probe
-- that decides whether the device is a SolarEdge at all. Bounding it would let
-- three transient timeouts make the device permanently undetectable.
local function fingerprint_read(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "input")
    if ok and complete(regs, count) then return regs end
    return nil
end

-- A SunSpec device starts with "SunS" at 40000 and its common block: the
-- block's id and length at 40002, the maker at 40004, the serial number at
-- 40052. One read takes all of it, as SolarEdge's own tools read it.
local SUNSPEC_AT = 40000
local SUNSPEC_COMMON_REGS = 69

-- from_common picks count registers at addr out of that one read.
local function from_common(common, addr, count)
    local out = {}
    for i = 1, count do out[i] = common[addr - SUNSPEC_AT + i] end
    return out
end

-- SunSpec lays a device's models end to end. Each starts with its id and its
-- length, and the next starts where it ends: the common block first, at
-- 40002, and 0xFFFF after the last. What sits before the grid meter differs
-- between inverters, so the chain is followed to it, not counted on.
--
-- id and length are the common block's own, already read. Returns the address
-- of the first meter model in the form the solaredge driver reads (201-204,
-- integers with scale factors), false when the chain ends without one, and
-- nil when a read failed before either was known.
local SUNSPEC_FIRST_MODEL = 40002
local SUNSPEC_END = 0xFFFF
local SUNSPEC_MODELS_AT_MOST = 16

local function sunspec_meter_model(read, id, length)
    local addr = SUNSPEC_FIRST_MODEL
    for _ = 1, SUNSPEC_MODELS_AT_MOST do
        if id == SUNSPEC_END or id == 0 or length == 0 then return false end
        if id >= 201 and id <= 204 then return addr end
        addr = addr + 2 + length
        if addr > 65534 then return false end
        local head = read(addr, 2)
        if head == nil then return nil end
        id, length = head[1], head[2]
    end
    return false
end

-- driver_poll reads the grid meter at fixed addresses: the first meter of an
-- inverter whose own model is followed by the meter's common block (40121)
-- and then the meter's model, here.
local METER_MODEL_ADDR = 40188

function driver_fingerprint()
    local common = fingerprint_read(SUNSPEC_AT, SUNSPEC_COMMON_REGS)
    if common == nil then
        return nil
    end
    -- SunSpec identifier "SunS" lives at 40000-40001 (0x5375, 0x6E53).
    if common[1] ~= 0x5375 or common[2] ~= 0x6E53 then
        return false -- answered Modbus but not a SunSpec device
    end
    local mfg = decode_ascii(from_common(common, 40004, 16), 16)
    if mfg:sub(1, 9) ~= "SolarEdge" then
        return false -- SunSpec, but a different vendor (Fronius, SMA, …)
    end
    local serial = decode_ascii(from_common(common, 40052, 16), 16)
    -- The grid meter decides between this driver and solaredge_pv. Without
    -- one there is nothing here that solaredge_pv does not read, and that
    -- driver should be the one offered. A meter anywhere but where
    -- driver_poll reads it would be read wrong, so this driver stands back.
    -- A chain that could not be read leaves it as sure as before.
    local confidence = 0.97
    local meter = sunspec_meter_model(fingerprint_read, common[3], common[4])
    if meter == false then
        confidence = 0.8
    elseif meter ~= nil and meter ~= METER_MODEL_ADDR then
        return false
    end
    return true, { make = "SolarEdge", serial = serial, confidence = confidence }
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("SolarEdge")
    if type(config) == "table" then
        local n = tonumber(config.nominal_w)
        if n and n > 0 then
            nominal_w = n
            host.log("info", "SolarEdge: nominal_w = " .. tostring(nominal_w) .. " W (curtail enabled)")
        end
    end
    if nominal_w <= 0 then
        host.log("info", "SolarEdge: nominal_w not set in config — curtail action will be unavailable")
    end
end

-- Serial number (SunSpec common block, one-shot).
local function read_serial()
    local sn_regs = probe_read(40052, 16, "input")
    if sn_regs then
        local sn = decode_ascii(sn_regs, 16)
        if #sn > 0 then
            host.set_sn(sn)
            sn_read = true
        end
    end
end

local function negate(v)
    if v == nil then return nil end
    return -v
end

-- SunSpec leaves what is not measured as 0x8000 in a signed register, and as
-- all ones in an unsigned one or an energy counter. A single-phase meter does
-- so for L2 and L3, and FTW guards the fuse by these phase currents.
local function measured_i16(raw, sf)
    if raw == 0x8000 then return nil end
    return scale(host.decode_i16(raw), sf)
end

local function measured_u16(raw, sf)
    if raw == 0xFFFF then return nil end
    return scale(raw, sf)
end

local function measured_u32(hi, lo, sf)
    if hi == 0xFFFF and lo == 0xFFFF then return nil end
    return scale(host.decode_u32_be(hi, lo), sf)
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

-- Asked on each poll until it answers with a meter, so one fitted later is
-- found without a restart.
local function find_meter()
    if has_meter then return true end
    local regs = probe_read(40188, 1, "input")
    has_meter = regs ~= nil and regs[1] >= 201 and regs[1] <= 204
    return has_meter
end

-- A field whose register or scale factor did not answer is left out, never
-- sent as zero or unscaled. PV and meter go out only when their power did.
local function poll_inverter()
    load_scale_factors(INVERTER_FACTORS)
    local sf = sf_cache

    -- ---- Inverter AC ----

    -- AC power: 40083, I16
    local acw_regs = probe_read(40083, 1, "input")
    local ac_w = acw_regs and measured_i16(acw_regs[1], sf.ac_power) or nil

    -- Frequency: 40085, U16
    local hz_regs = probe_read(40085, 1, "input")
    local hz = hz_regs and measured_u16(hz_regs[1], sf.hz) or nil

    -- Lifetime energy: 40093-40094, U32 BE (Wh once scaled)
    local le_regs = probe_read(40093, 2, "input")
    local lifetime_wh = le_regs
        and measured_u32(le_regs[1], le_regs[2], sf.energy) or nil

    -- Heat-sink temperature: 40103, I16
    local temp_regs = probe_read(40103, 1, "input")
    local temp_c = temp_regs and measured_i16(temp_regs[1], sf.temp) or nil

    -- MPPT1 A/V: 40140-40141, U16 each
    local m1_regs = probe_read(40140, 2, "input")
    local mppt1_a, mppt1_v = nil, nil
    if m1_regs then
        mppt1_a = measured_u16(m1_regs[1], sf.mppt_a)
        mppt1_v = measured_u16(m1_regs[2], sf.mppt_v)
    end

    -- MPPT2 A/V: 40160-40161, U16 each
    local m2_regs = probe_read(40160, 2, "input")
    local mppt2_a, mppt2_v = nil, nil
    if m2_regs then
        mppt2_a = measured_u16(m2_regs[1], sf.mppt_a)
        mppt2_v = measured_u16(m2_regs[2], sf.mppt_v)
    end

    -- Emit PV (site convention: generation is negative W)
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
    return hz
end

local function poll_meter(hz)
    if not find_meter() then return end
    load_scale_factors(METER_FACTORS)
    local sf = sf_cache

    -- Total W: 40206, I16
    local mw_regs = probe_read(40206, 1, "input")
    local meter_w = mw_regs and measured_i16(mw_regs[1], sf.meter_w) or nil

    -- Per-phase current: 40191-40193, I16 each
    local la_regs = probe_read(40191, 3, "input")
    local l1_a, l2_a, l3_a = nil, nil, nil
    if la_regs then
        l1_a = measured_i16(la_regs[1], sf.meter_a)
        l2_a = measured_i16(la_regs[2], sf.meter_a)
        l3_a = measured_i16(la_regs[3], sf.meter_a)
    end

    -- Per-phase voltage: 40196-40198, I16 each
    local lv_regs = probe_read(40196, 3, "input")
    local l1_v, l2_v, l3_v = nil, nil, nil
    if lv_regs then
        l1_v = measured_i16(lv_regs[1], sf.meter_v)
        l2_v = measured_i16(lv_regs[2], sf.meter_v)
        l3_v = measured_i16(lv_regs[3], sf.meter_v)
    end

    -- Per-phase power: 40207-40209, I16 each
    local lw_regs = probe_read(40207, 3, "input")
    local l1_w, l2_w, l3_w = nil, nil, nil
    if lw_regs then
        l1_w = measured_i16(lw_regs[1], sf.meter_w)
        l2_w = measured_i16(lw_regs[2], sf.meter_w)
        l3_w = measured_i16(lw_regs[3], sf.meter_w)
    end

    -- Export / import energy: 40226-40227 / 40234-40235, U32 BE
    local exp_regs = probe_read(40226, 2, "input")
    local export_wh = exp_regs
        and measured_u32(exp_regs[1], exp_regs[2], sf.meter_energy) or nil
    local imp_regs = probe_read(40234, 2, "input")
    local import_wh = imp_regs
        and measured_u32(imp_regs[1], imp_regs[2], sf.meter_energy) or nil

    -- SolarEdge meter reports with sign inverted vs site convention.
    -- Site: + = into site (import). SolarEdge: + = out (export).
    -- So negate W and A to flip to site convention. V and Hz are unsigned.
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
    end
    metric("meter_l1_w", negate(l1_w))
    metric("meter_l2_w", negate(l2_w))
    metric("meter_l3_w", negate(l3_w))
    metric("meter_l1_v", l1_v)
    metric("meter_l2_v", l2_v)
    metric("meter_l3_v", l3_v)
    metric("meter_l1_a", negate(l1_a))
    metric("meter_l2_a", negate(l2_a))
    metric("meter_l3_a", negate(l3_a))
end

function driver_poll()
    -- Reads made by a command since the last poll do not count.
    poll_answered, poll_missed = false, {}
    poll_meter(poll_inverter())
    -- The serial last, and only once the inverter has answered this poll:
    -- a read that times out makes the host skip the rest of the poll.
    if not sn_read and poll_answered then read_serial() end
    settle_poll()
    return 5000
end

----------------------------------------------------------------------------
-- Control (PV curtail only — meter + PV emission is read-only)
----------------------------------------------------------------------------

-- Whether a failed write is the device's own answer: a Modbus exception other
-- than busy (0x06) or a gateway that could not reach it (0x0A, 0x0B). Anything
-- else, such as a timeout or a refused connection, says only that the link is
-- down, and nothing about what the device holds.
local LINK_EXCEPTION_CODES = { [0x06] = true, [0x0A] = true, [0x0B] = true }

local function device_refused(why)
    local text = string.lower(tostring(why))
    if string.find(text, "gateway", 1, true) or string.find(text, "busy", 1, true) then
        return false
    end
    local code = string.match(text, "exception.-code=0x(%x+)")
    if code then return not LINK_EXCEPTION_CODES[tonumber(code, 16)] end
    return string.find(text, "modbus exception", 1, true) ~= nil
        or string.find(text, "illegal", 1, true) ~= nil
end

-- Atomic write of both F000 (enable) and F001 (limit) — single FC 0x10
-- (Write Multiple Holding Registers) transaction so the inverter never
-- sees a half-applied state (e.g. enable=1 still paired with the
-- previous tick's old limit, briefly capping at a stale value).
-- REG_APC_ENABLE is at 61440, REG_APC_LIMIT at 61441 → adjacent, so
-- one multi-register write covers both.
local function write_apc(enable, limit_pct)
    local err = host.modbus_write_multi(REG_APC_ENABLE, { enable, limit_pct })
    if err ~= nil and err ~= "" then
        link_failed = not device_refused(err)
        return false, tostring(err)
    end
    link_failed = false
    return true, nil
end

-- Apply a curtail limit in watts. Returns true on success, false on
-- any error (no nominal_w configured, modbus write failure).
local function apply_curtail(power_w)
    if nominal_w <= 0 then
        host.log("warn",
            "SolarEdge: curtail requested but nominal_w not configured; ignoring")
        return false
    end
    if power_w == nil or power_w < 0 then power_w = 0 end
    local pct = math.floor((power_w / nominal_w) * 100 + 0.5)
    if pct < 0   then pct = 0   end
    if pct > 100 then pct = 100 end

    -- Marked before the write: a write that failed may still have landed.
    curtail_active = true
    local ok, err = write_apc(1, pct)
    if not ok then
        host.log("warn", "SolarEdge: write APC enable+limit failed: " .. err)
        return false
    end
    host.log("info",
        "SolarEdge: curtail " .. tostring(pct) .. "% (" .. tostring(power_w) ..
        " W of " .. tostring(nominal_w) .. " W nominal)")
    return true
end

-- Release the curtail cap. Atomically writes F000=0 and F001=100 so
-- both enable-bit-honoring and limit-value-honoring firmwares see a
-- coherent "no cap" state in a single transaction. We need both
-- writes: some HD-Wave / StorEdge firmwares ignore F000 and follow
-- F001 directly (stuck-at-3% bug if F001 isn't reset), others honor
-- F000 alone (cap held at F001's value while enabled).
local function release_curtail()
    local ok, err = write_apc(0, 100)
    if not ok then
        host.log("warn", "SolarEdge: release APC enable+limit failed: " .. err)
        return false
    end
    if curtail_active then
        host.log("info", "SolarEdge: curtail released (APC_LIMIT=100, APC_ENABLE=0)")
    end
    curtail_active = false
    return true
end

function driver_command(action, power_w, cmd)
    release_try_ms = nil
    if action == "curtail" then
        return apply_curtail(power_w)
    elseif action == "curtail_disable" or action == "deinit" then
        return release_curtail()
    end
    host.log("debug", "SolarEdge: ignoring unsupported action=" .. tostring(action))
    return false
end

function driver_default_mode()
    -- Release any cap, so the panels produce normally. Core also runs this at
    -- every start, when an FTW that stopped mid-curtail may have left one.
    -- Core reads true (or nothing) as "stood down" and stops retrying, so a
    -- refused release is false once FTW has tried to set a cap in this run.
    -- Before that a refusal reports held: the inverter may not have the APC
    -- registers. A release lost on the link is always false and goes out again
    -- on the next call, because a cap may still be there.
    local now = host.millis()
    if release_try_ms and now - release_try_ms < RELEASE_RETRY_MS then
        return not curtail_active
    end
    if not release_curtail() and link_failed then return false end
    release_try_ms = now
    return not curtail_active
end

function driver_cleanup()
    -- Best-effort: leave the inverter at full production when the
    -- driver is unloaded or the process shuts down cleanly. If this
    -- write fails (e.g. modbus connection already torn down), the
    -- operator must clear the cap manually via SetApp.
    release_curtail()
    sn_read = false
    sf_cache = {}
    has_meter = false
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
