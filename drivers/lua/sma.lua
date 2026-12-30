-- SMA Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP (all registers are INPUT, SunSpec, Big-Endian)
-- Tested: SMA Sunny Tripower, Sunny Boy Storage
--
-- Ported from sourceful-hugin/device-support/drivers/lua/sma.lua to the
-- FTW v2.1 Lua host idiom. READ-ONLY driver — SMA control is
-- not wired up here.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "sma",
  name         = "SMA hybrid inverter",
  manufacturer = "SMA",
  version      = "2.3.1",
  protocols    = { "modbus" },
  unit_ids     = { 1, 3 },
  capabilities = { "meter", "pv", "battery" },
  read_only    = true,
  description  = "SMA Sunny Tripower / Sunny Boy Storage via Modbus TCP (SunSpec).",
  setup_hint   = "Log in as Installer and set Device Parameters > External Communication > Modbus > TCP Server > Activated to Yes.",
  homepage     = "https://www.sma.de",
  authors      = { "FTW contributors" },
  tested_models = { "Sunny Tripower", "Sunny Boy Storage" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 3, -- SMA inverters answer on Unit ID 3, not 1
  },
}

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- Local helpers
----------------------------------------------------------------------------

-- Combine four big-endian uint16 registers into a non-negative 64-bit
-- counter. Lua 5.1 numbers are IEEE-754 doubles, so values up to 2^53
-- are exact — energy counters in Wh fit comfortably.
local function decode_u64_be(h1, h2, h3, h4)
    h1 = h1 % 65536
    h2 = h2 % 65536
    h3 = h3 % 65536
    h4 = h4 % 65536
    return ((h1 * 65536 + h2) * 65536 + h3) * 65536 + h4
end

-- SunSpec "not implemented" sentinel values. SMA registers that are not
-- populated return these magic numbers, which read as 0.
local function u32_valid(v)
    -- 0xFFFFFFFF = U32 NaN
    return v ~= 4294967295
end
local function i32_valid(v)
    -- 0x80000000 (as signed -2147483648) = I32 NaN
    return v ~= -2147483648
end
-- 0xFFFFFFFFFFFFFFFF = U64 NaN. All four words 0xFFFF means sentinel.
local function u64_valid(h1, h2, h3, h4)
    return not (h1 == 65535 and h2 == 65535 and h3 == 65535 and h4 == 65535)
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
                "SMA: register %d answers again", addr))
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
                    "SMA: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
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
-- SMA's TEMP format is one decimal place in the unit the device is set to:
-- °C, °F or K (SMA Modbus TI for Sunny Boy / Sunny Tripower, version 1.4,
-- data formats). The driver reads it as °C, the factory setting in Europe.
-- A unit set to K lands outside the window and is dropped; one set to °F
-- does not, and would read high.
--
-- Compared in the register's own tenths so -40.0 and 100.0 stay in on any
-- float width.
local function temp_c_from_tenths(tenths)
    if tenths < -400 or tenths > 1000 then return nil end
    return tenths * 0.1
end

-- SMA documents no live charge or discharge limit for these devices.
-- 40189/40191 "Maximum charge/discharge power of the battery (W)" are
-- read-only, but they sit in the device-parameter block beside the nominal
-- capacity and the maximum apparent power, and SMA does not say they follow
-- the BMS. 40081/40083 and 40793-40799 are settings (read-write). 30997/30999
-- "Lowest/Highest measured battery temperature" belong to the battery
-- statistics block, so they are a record, not the cells now. None is read.

local sn_read = false

-- The I32 / U32 at regs[i], regs[i + 1]. SMA's NaN still reads as 0, as
-- before; a read that failed never gets here and leaves the field nil.
local function i32_at(regs, i)
    local v = host.decode_i32_be(regs[i], regs[i + 1])
    if i32_valid(v) then return v end
    return 0
end
local function u32_at(regs, i)
    local v = host.decode_u32_be(regs[i], regs[i + 1])
    if u32_valid(v) then return v end
    return 0
end

local function read_i32(addr)
    local regs = probe_read(addr, 2, "input")
    return regs and i32_at(regs, 1) or nil
end
local function read_u32(addr)
    local regs = probe_read(addr, 2, "input")
    return regs and u32_at(regs, 1) or nil
end
local function read_u64(addr)
    local regs = probe_read(addr, 4, "input")
    if regs == nil then return nil end
    if not u64_valid(regs[1], regs[2], regs[3], regs[4]) then return 0 end
    return decode_u64_be(regs[1], regs[2], regs[3], regs[4])
end

local function times(v, factor)
    if v == nil then return nil end
    return v * factor
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

-- Power at the grid connection, + = import, and whether the phases come with
-- it. 30885-30886 (I32 BE, watts) holds it where an SMA Energy Meter reports
-- to the inverter. The Sunny Tripower Smart Energy and the Sunny Boy "-41"
-- leave that register, and the phases after it, at 0xFFFFFFFF although they
-- have a meter, and give what the home buys (30865-30866) and sells
-- (30867-30868) instead: read on four inverters on 16 December 2026. With no
-- meter those are NaN too, and nothing is reported.
local function read_grid_w()
    local regs = probe_read(30885, 2, "input")
    if regs == nil then return nil end
    local w = host.decode_i32_be(regs[1], regs[2])
    if i32_valid(w) and not (regs[1] == 65535 and regs[2] == 65535) then
        return w, true
    end
    regs = probe_read(30865, 4, "input")
    if regs == nil or regs[4] == nil then return nil end
    local bought = host.decode_i32_be(regs[1], regs[2])
    local sold = host.decode_i32_be(regs[3], regs[4])
    if not i32_valid(bought) or not i32_valid(sold) or bought < 0 or sold < 0 then
        return nil
    end
    return bought - sold, false
end

-- Meter (SMA Energy Meter / Sunny Home Manager). Sent only with a grid power;
-- any other field that did not answer is left out.
local function poll_meter()
    local meter_w, with_phases = read_grid_w()
    if meter_w == nil then return end

    if not with_phases then
        host.emit("meter", {
            w         = meter_w,
            import_wh = read_u32(30581),
            export_wh = read_u32(30583),
        })
        return
    end

    -- Per-phase meter power: 30887-30892, I32 BE pairs, watts (signed)
    local l1_w, l2_w, l3_w = nil, nil, nil
    local mpw_regs = probe_read(30887, 6, "input")
    if mpw_regs then
        l1_w, l2_w, l3_w = i32_at(mpw_regs, 1), i32_at(mpw_regs, 3), i32_at(mpw_regs, 5)
    end

    -- Grid frequency: 30901-30902, U32 BE × 0.01 Hz
    local hz = times(read_u32(30901), 0.01)

    -- Per-phase voltage: 30903-30908, U32 BE × 0.01 V pairs
    local l1_v, l2_v, l3_v = nil, nil, nil
    local lv_regs = probe_read(30903, 6, "input")
    if lv_regs then
        l1_v = u32_at(lv_regs, 1) * 0.01
        l2_v = u32_at(lv_regs, 3) * 0.01
        l3_v = u32_at(lv_regs, 5) * 0.01
    end

    -- Per-phase current: 30909-30914, U32 BE × 0.001 A pairs
    local l1_a, l2_a, l3_a = nil, nil, nil
    local la_regs = probe_read(30909, 6, "input")
    if la_regs then
        l1_a = u32_at(la_regs, 1) * 0.001
        l2_a = u32_at(la_regs, 3) * 0.001
        l3_a = u32_at(la_regs, 5) * 0.001
    end

    -- Import / export energy: 30581-30582 / 30583-30584, U32 BE, Wh
    local import_wh = read_u32(30581)
    local export_wh = read_u32(30583)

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
end

-- SunSpec common model serial number: 30057-30058 (U32 BE). Best-effort;
-- older SMA firmware can report 0 here — we fall back to make:endpoint
-- identity in that case.
local function read_serial()
    local sn_regs = probe_read(30057, 2, "input")
    if sn_regs then
        local sn = host.decode_u32_be(sn_regs[1], sn_regs[2])
        if u32_valid(sn) and sn > 0 then
            host.set_sn(tostring(sn))
            sn_read = true
        end
    end
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

----------------------------------------------------------------------------
-- Discovery (driver_fingerprint, read-only)
----------------------------------------------------------------------------
-- SMA's own registers name the device: 30051 its class, 30053 its type and
-- 30057 its serial number, all U32 on the inverter's Unit ID (3 unless
-- somebody changed it). A hybrid
-- inverter (Sunny Tripower Smart Energy) is class 8009 and a battery inverter
-- (Sunny Boy Storage) 8007. A PV inverter, 8001, is sma_pv's.
--
-- true: this driver's. false: an SMA for another driver. nil: not known to be
-- an SMA. These reads do not go through probe_read, which counts misses for
-- driver_poll.
local FINGERPRINT_CLASSES = { [8007] = true, [8009] = true }

local function fingerprint_words(addr)
    local ok, regs = pcall(host.modbus_read, addr, 2, "input")
    if not ok or not complete(regs, 2) then return nil end
    local hi, lo = regs[1], regs[2]
    -- SMA's "no value" is 0xFFFFFFFF, or 0x00FFFFFD on a Unit ID that is not
    -- the inverter's own.
    if hi == 0xFFFF and lo == 0xFFFF or hi == 0x00FF and lo == 0xFFFD
        or hi == 0 and lo == 0 then
        return nil
    end
    return hi, lo
end

function driver_fingerprint()
    local over, class = fingerprint_words(30051)
    if over ~= 0 or class < 8000 or class > 8999 then return nil end
    local hi, lo = fingerprint_words(30057)
    if hi == nil then return nil end
    if not FINGERPRINT_CLASSES[class] then return false end
    return true, {
        make = "SMA",
        serial = tostring(host.decode_u32_be(hi, lo)),
        confidence = 0.95,
    }
end

function driver_init(config)
    host.set_make("SMA")
    read_serial()
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power answered.
local function poll_once()
    ------------------------------------------------------------------ PV --

    -- PV power: 30775-30776, I32 BE, watts
    local pv_w = read_i32(30775)

    -- MPPT1 current / voltage: 30769-30770 × 0.001 A, 30771-30772 × 0.01 V
    local mppt1_a = times(read_i32(30769), 0.001)
    local mppt1_v = times(read_i32(30771), 0.01)

    -- MPPT2 current / voltage: 30957-30958 × 0.001 A, 30959-30960 × 0.01 V
    local mppt2_a = times(read_i32(30957), 0.001)
    local mppt2_v = times(read_i32(30959), 0.01)

    -- PV lifetime generation: 30513-30516, U64 BE, Wh
    local pv_gen_wh = read_u64(30513)

    -- Inverter internal temperature: 30953-30954, S32, TEMP (× 0.1).
    -- Left out when the read fails or answers NaN.
    local itemp_regs = probe_read(30953, 2, "input")
    local inv_temp = nil
    if itemp_regs then
        local v = host.decode_i32_be(itemp_regs[1], itemp_regs[2])
        if i32_valid(v) then inv_temp = temp_c_from_tenths(v) end
    end

    -- Rated power: 31085-31086, U32 BE, watts
    local rated_w = read_u32(31085)

    if pv_w ~= nil then
        host.emit("pv", {
            w           = -pv_w,  -- site convention: generation is negative
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            lifetime_wh = pv_gen_wh,
            temp_c      = inv_temp,
            rated_w     = rated_w,
        })
    end
    metric("pv_mppt1_v",      mppt1_v)
    metric("pv_mppt1_a",      mppt1_a)
    metric("pv_mppt2_v",      mppt2_v)
    metric("pv_mppt2_a",      mppt2_a)
    metric("inverter_temp_c", inv_temp)

    ------------------------------------------------------------- Battery --

    -- Battery current: 30843-30844, I32 BE × 0.001 A (+ = charging)
    local bat_a = times(read_i32(30843), 0.001)

    -- Battery SoC: 30845-30846, U32 BE, percent → fraction
    local soc_pct = read_u32(30845)
    local bat_soc = soc_pct and soc_pct / 100 or nil

    -- Battery temperature: 30849-30850, S32, TEMP (× 0.1). Left out when the
    -- read fails or answers NaN: 0 °C looks like a cold battery.
    local btemp_regs = probe_read(30849, 2, "input")
    local bat_temp = nil
    if btemp_regs then
        local v = host.decode_i32_be(btemp_regs[1], btemp_regs[2])
        if i32_valid(v) then bat_temp = temp_c_from_tenths(v) end
    end

    -- Battery voltage: 30851-30852, U32 BE × 0.01 V
    local bat_v = times(read_u32(30851), 0.01)

    -- Battery power: V*A. Site convention matches native here because
    -- SMA reports signed current (+ = charging = into battery). Without
    -- both there is no battery power, and no battery reading.
    local bat_w = nil
    if bat_v ~= nil and bat_a ~= nil then bat_w = bat_v * bat_a end

    -- Battery charge / discharge energy: 31397-31400 / 31401-31404, U64 BE, Wh
    local bat_charge_wh    = read_u64(31397)
    local bat_discharge_wh = read_u64(31401)

    if bat_w ~= nil then
        host.emit("battery", {
            w            = bat_w,
            v            = bat_v,
            a            = bat_a,
            soc          = bat_soc,
            temp_c       = bat_temp,
            charge_wh    = bat_charge_wh,
            discharge_wh = bat_discharge_wh,
        })
    end
    metric("battery_dc_v",   bat_v)
    metric("battery_dc_a",   bat_a)
    metric("battery_temp_c", bat_temp)

    --------------------------------------------------------------- Meter --

    poll_meter()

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
-- Control (read-only — SMA control is not implemented)
----------------------------------------------------------------------------

function driver_command(action, power_w, cmd)
    if action == "init" then
        return true
    end
    host.log("warn", "SMA: control not implemented (action=" .. tostring(action) .. ")")
    return false
end

function driver_default_mode()
    -- Read-only driver: nothing to revert.
end

function driver_cleanup()
    -- Read-only driver: nothing to revert on the device.
    sn_read = false
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
