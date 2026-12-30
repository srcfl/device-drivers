-- SMA non-hybrid PV inverter driver
-- Emits: PV (+ Meter when an SMA Energy Meter / Sunny Home Manager is paired)
-- Controls: PV curtailment via Modbus active-power setpoint
-- Protocol: Modbus TCP (input regs for telemetry, holding reg 40915 for control)
--
-- Scope: commercial string PV inverters that don't have an integrated battery.
-- Use drivers/sma.lua for Sunny Boy Storage and other hybrid units. Verified
-- against Sunny Tripower STP 50-40 (CORE1) and STP 50-41 (CORE2 / "X-class")
-- on the same address space — fleet-uniform register map.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "sma_pv",
  name         = "SMA PV inverter (non-hybrid)",
  manufacturer = "SMA",
  version      = "1.2.2",
  protocols    = { "modbus" },
  unit_ids     = { 1, 3 },
  capabilities = { "pv", "meter", "pv_curtail" },
  description  = "SMA Sunny Tripower commercial string inverters (STP 50-40 / 50-41 / X-class) via Modbus TCP, with active-power curtailment over Modbus holding register 40915.",
  setup_hint   = "Log in as Installer and set Device Parameters > External Communication > Modbus > TCP Server > Activated to Yes.",
  homepage     = "https://www.sma.de",
  authors      = { "FTW contributors" },
  tested_models = { "Sunny Tripower STP 50-40 (CORE1)", "Sunny Tripower STP 50-41 (CORE2)" },
  verification_status = "tested",
  verification_notes = "Telemetry + curtailment verified live on 3× STP 50-40 and 1× STP 50-41. Curtailment settles within ≈2 s; steady-state tracking error ≤0.6% of setpoint.",
  connection_defaults = {
    port    = 502,
    unit_id = 3, -- SMA Sunny Tripower defaults to unit_id 3, not 1
  },
}

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- Helpers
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
    return v ~= 4294967295        -- 0xFFFFFFFF = U32 NaN
end
local function i32_valid(v)
    return v ~= -2147483648       -- 0x80000000 (as signed) = I32 NaN
end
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
                "SMA_PV: register %d answers again", addr))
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
                    "SMA_PV: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

----------------------------------------------------------------------------
-- Control surface
----------------------------------------------------------------------------

-- Active-power curtailment register. Holding reg, U32 BE, watts. Same address
-- and semantics on CORE1 and CORE2 firmware: write a watt cap to curtail,
-- write the inverter's nameplate W to release. The inverter must have been
-- commissioned with "External setpoint of active power via communication"
-- enabled (one-time installer step in the WebUI / Sunny Portal). On a
-- non-configured inverter the write is accepted silently and ignored, which
-- is the safe failure mode.
local REG_W_SETPOINT = 40915

----------------------------------------------------------------------------
-- Per-driver state
----------------------------------------------------------------------------
--   sn_read        — true once the SunSpec serial has been latched
--   release_probed — true once release_w has been sampled
--   release_w      — value to write to REG_W_SETPOINT when releasing a
--                    curtailment. Sampled from the inverter's current
--                    setpoint in the first poll where PV power answered
--                    (i.e. its natural ceiling).
--   curtail_active — true from the first try at a curtailment until a
--                    release holds. Used by the watchdog path to know
--                    whether to issue a release.
--
-- Whether a meter is paired and which lifetime register the firmware has
-- are decided on every poll from what the inverter answers. Up to 1.1.2 both
-- were settled once, on the first poll: an inverter that did not answer
-- then had no meter and the fallback lifetime register for the whole run.
local sn_read = false
local release_probed = false
local release_w = 50000
local curtail_active = false
-- When the inverter last refused a release in driver_default_mode, so that it
-- is tried again at most once a minute.
local RELEASE_RETRY_MS = 60000
local release_try_ms = nil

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

-- Sample the curtailment release ceiling once. Whatever 40915 reads right
-- now is the inverter's natural cap — and that's what we restore on
-- curtail_disable. A plain pcall: it runs once per restart, from the first
-- poll where PV power answered.
local function probe_release()
    release_probed = true
    local ok, sp_regs = pcall(host.modbus_read, REG_W_SETPOINT, 2, "holding")
    if ok and sp_regs and sp_regs[2] ~= nil then
        local v = host.decode_u32_be(sp_regs[1], sp_regs[2])
        if u32_valid(v) and v >= 1000 then release_w = v end
    end
    host.log("info", string.format("SMA_PV release ceiling: %d W", release_w))
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

----------------------------------------------------------------------------
-- Discovery (driver_fingerprint, read-only)
----------------------------------------------------------------------------
-- SMA's own registers name the device: 30051 its class, 30053 its type and
-- 30057 its serial number, all U32 on the inverter's Unit ID (3 unless
-- somebody changed it). A PV
-- inverter is class 8001. A hybrid, 8009, and a battery inverter, 8007, are
-- sma's.
--
-- true: this driver's. false: an SMA for another driver. nil: not known to be
-- an SMA. These reads do not go through probe_read, which counts misses for
-- driver_poll.
local FINGERPRINT_CLASSES = { [8001] = true }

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
-- PV and meter go out only when their power answered.
local function poll_once()
    ------------------------------------------------------------------ PV --

    -- PV power: 30775-30776, I32 BE, watts
    local pv_w = read_i32(30775)

    if not release_probed and pv_w ~= nil then probe_release() end

    -- MPPT1 current / voltage: 30769-30770 × 0.001 A, 30771-30772 × 0.01 V
    local mppt1_a = times(read_i32(30769), 0.001)
    local mppt1_v = times(read_i32(30771), 0.01)

    -- MPPT2 current / voltage: 30957-30958 × 0.001 A, 30959-30960 × 0.01 V
    local mppt2_a = times(read_i32(30957), 0.001)
    local mppt2_v = times(read_i32(30959), 0.01)

    -- PV lifetime generation: U64 at 30513, or U32 at 30529 on the rare
    -- older firmware that answers NaN at 30513 or refuses it (exception
    -- 0x02). A refused 30513 is given up after three misses and asked again
    -- every five minutes, like any register.
    local pv_gen_wh = nil
    local gen_regs = probe_read(30513, 4, "input")
    if gen_regs and u64_valid(gen_regs[1], gen_regs[2], gen_regs[3], gen_regs[4]) then
        pv_gen_wh = decode_u64_be(gen_regs[1], gen_regs[2], gen_regs[3], gen_regs[4])
    elseif gen_regs or (read_failures[30513] or 0) >= GIVE_UP_AFTER then
        pv_gen_wh = read_u32(30529)
    end

    -- Inverter heatsink temp: 30953-30954, I32 BE × 0.1 C. Left out when the
    -- read fails or answers NaN.
    local itemp_regs = probe_read(30953, 2, "input")
    local inv_temp = nil
    if itemp_regs then
        local v = host.decode_i32_be(itemp_regs[1], itemp_regs[2])
        if i32_valid(v) then inv_temp = v * 0.1 end
    end

    -- Rated power: 31085-31086, U32 BE, watts.  Note: CORE2 firmware can
    -- report 0 here — release_w from probe_release is more reliable.
    local rated_w = read_u32(31085)

    -- Current event number (manufacturer). Useful diagnostic — non-zero
    -- values indicate the inverter has an active event/warning. The actual
    -- event description isn't exposed over Modbus on STP X / CORE2.
    local event_no = read_u32(30247)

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
    metric("sma_event_no",    event_no)
    host.emit_metric("curtail_cap_w", release_w)

    --------------------------------------------------------------- Meter --
    -- Sends nothing on an inverter with no meter beside it.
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
-- Control — PV curtailment
--
-- Behaviour:
--   "curtail" power_w=N  → clamp output to N watts (0 ≤ N ≤ release_w)
--   "curtail_disable"    → restore the natural ceiling (release_w)
--   "init"               → no-op handshake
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

-- Write a U32 big-endian watt value to the SMA active-power setpoint
-- register. Returns nil on success, error string on failure (matches
-- host capability error convention).
local function write_w_setpoint(watts)
    local w = math.floor(math.max(0, watts))
    local hi = math.floor(w / 65536) % 65536
    local lo = w % 65536
    return host.modbus_write_multi(REG_W_SETPOINT, { hi, lo })
end

function driver_command(action, power_w, cmd)
    release_try_ms = nil
    if action == "init" then
        return true
    elseif action == "curtail" then
        local target = math.abs(power_w or 0)
        if target > release_w then target = release_w end
        -- Marked before the write: a write that failed may still have landed.
        curtail_active = true
        local err = write_w_setpoint(target)
        if err then
            host.log("warn", "SMA_PV curtail failed: " .. tostring(err))
            return false
        end
        host.log("info", string.format("SMA_PV curtail → %d W (cap=%d W)", target, release_w))
        return true
    elseif action == "curtail_disable" or action == "deinit" then
        local err = write_w_setpoint(release_w)
        if err then
            host.log("warn", "SMA_PV curtail_disable failed: " .. tostring(err))
            return false
        end
        curtail_active = false
        host.log("info", string.format("SMA_PV curtail released → %d W", release_w))
        return true
    end
    host.log("warn", "SMA_PV: unknown action: " .. tostring(action))
    return false
end

-- Watchdog / fallback path. If we'd issued a curtailment and then lost the
-- planner, the inverter would sit at the last setpoint indefinitely. Release
-- it so the inverter returns to autonomous full-power output.
--
-- Core reads true (or nothing) as "stood down" and stops retrying, so a failed
-- release is false. One the inverter refused is tried again at most once a
-- minute; one lost on the link goes out again on the next call.
function driver_default_mode()
    if not curtail_active then return true end
    local now = host.millis()
    if release_try_ms and now - release_try_ms < RELEASE_RETRY_MS then return false end
    local err = write_w_setpoint(release_w)
    if err then
        host.log("warn", "SMA_PV default_mode release failed: " .. tostring(err))
        if device_refused(err) then release_try_ms = now end
        return false
    end
    curtail_active = false
    release_try_ms = nil
    host.log("info", "SMA_PV watchdog: released curtailment")
    return true
end

function driver_cleanup()
    -- Don't leave a curtailment sticking after a driver hot-reload or shutdown.
    if curtail_active then write_w_setpoint(release_w) end
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
