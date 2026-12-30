-- Solis S6 Hybrid 50~125 kW — AC-PORT control variant w/ slew capability.
-- Version: 0.2.3
-- 0.2.2 → 0.2.3: two fixes. (1) self-heal now compares the AC grid-port
--                readback (ac_w, reg 34765) — not the DC battery
--                readback (bat_w, reg 34755) — against the AC-committed
--                setpoint, guarded on ac_w ~= nil; on a hybrid inverter
--                DC ≠ AC by house load + losses so the old bat_w
--                comparison spuriously tripped self-heal. (2)
--                deinit_safe_revert resets slew_last_write_ms = now_ms()
--                instead of the undeclared global slew_last_write_poll.
--
-- Forked from `50-125k-svk-slew@0.1.7`. The ONLY architectural change
-- is that this driver writes to the Solis **AC Grid Port** registers
-- (44280 BIT00-03 = 2, 44284-85 power value, +export/-import) instead
-- of the **Battery Port** (44280 = 4, 44282-83, +charge/-discharge).
--
-- ── WHY AN AC-PORT CONTROL DRIVER ────────────────────────────────────
-- For SvK FCR-D the scorer evaluates **grid-facing** active power
-- (Acuvim total system power, what the public grid actually sees).
-- Battery-port control commands battery DC power; that converts to
-- AC through the hybrid inverter MINUS the house load on the same AC
-- bus. House load drift during a 40-s deactivation window biases
-- §3.1.2 Req 4 (deactivation energy ≤ 2.5 s × ΔP_ss,theo) — a 200 W
-- step in the kitchen during ramp 6 falsely registers as 8 kWs of
-- excess inverter delivery against a 25 kWs cap.
--
-- Commanding the AC port directly closes the loop where the metric
-- measures it: the inverter compensates internally for house load so
-- the grid sees exactly the commanded power. The same scorer + same
-- Acuvim reading then evaluates a clean signal.
--
-- ── SIGN CONVENTION (carefully) ──────────────────────────────────────
-- Sourceful (controller side, unchanged across drivers):
--   +W = charge battery (= import from grid)
--   -W = discharge battery (= export to grid)
-- Solis Battery reg 44282-83: same convention as Sourceful — no flip.
-- Solis AC reg 44284-85: **OPPOSITE** sign — +W = export, -W = import.
-- This driver negates `value` inside `write_ac_s32` at the bus
-- boundary so the controller, the slew block, and the arbitrator
-- handle the same sp_w semantics no matter which port is active.
--
-- ── WHY THIS DRIVER EXISTS ───────────────────────────────────────────
-- Testprogram FFR v1.6 §1.4 Tabell 3 (sid 4) caps the deactivation
-- rate for **kort uthållighet** bids at **20 % of contracted cap per
-- second** (= full → 0 over ≥ 5 s minimum). Solis Remote Mode V1 has
-- NO inbuilt slew rate — when the test runner sends `battery 0` after
-- an FFR activation, the inverter snaps the AC output 10 kW → 0 in
-- ~13 ms, giving |dP/dt| ≈ 800 %/s. That's a 40× spec violation, and
-- it failed every kort-uthållighet test on the Blixt L1 test site 2026-06-05.
--
-- This driver enforces the spec at the **driver level** so the test
-- runner doesn't have to know about it — the lua decides when to
-- write a stepped intermediate setpoint vs. pass through immediately.
--
-- ── SLEW SEMANTICS ───────────────────────────────────────────────────
-- The driver tracks `slew_target_w` (what the controller asked for)
-- and `slew_committed_w` (what we last wrote to Solis). On each
-- `driver_command("battery", w)`:
--
--   1. If |w| ≥ |committed_w| → ACTIVATION (or hold / direction-up
--      in magnitude). Write immediately. FFR / FCR-D need fast
--      activation; spec gives ≥ 700 ms even at C-tier — no slew here.
--
--   2. If |w| < |committed_w| → DEACTIVATION. Register the new
--      target but DO NOT write yet. `driver_poll()` (which runs
--      every ~100 ms on this lean driver) is responsible for stepping
--      `committed_w` toward `target_w` at the configured slew rate.
--      Each poll-step = (rate %/s × elapsed_seconds × cap_w).
--
-- The actual deact ramp the test scorer sees is the Solis battery
-- power readback — which honestly tracks the stepped setpoints we
-- write. At 20 %/s on a 10 kW cap that's a 5-second ramp, 50 steps
-- @ 10 Hz, each ~200 W lower than the previous.
--
-- **`init` and `deinit` BYPASS the slew entirely.** Safe-revert at
-- container-stop, operator-stop, or after a crash needs to take the
-- inverter to 0 W immediately regardless of slew config. The slew is
-- a control-policy enforcement, not a safety rail; safety paths must
-- not be slewed.
--
-- ── ADDRESSING / FUNCTION CODES (unchanged from base) ────────────────
--   33xxx / 34xxx / 25xxx telemetry → host.modbus_read(a,n,"input")  (FC04)
--   44xxx control                   → host.write(a, v)               (FC16, count=1 on Blixt L1)
--                                    → host.write_registers(a,{hi,lo}) (FC16)
--   RS485 9600 8N1, inter-frame ≥300 ms. Register numbers literal.
--
-- ── CONTROL PATH (VERBATIM from 50-125k-svk@0.2.2) ───────────────────
--   44280  Remote Active Power Control Port Selection. 0x0004 = arm
--          battery port. Re-asserted on every battery write (5 min
--          revert timeout otherwise).
--   44284-44285  Power Control AC Power Value, signed int32, 1 W.
--          Solis convention +export to grid / -import from grid;
--          driver flips sign at the wire boundary (write_ac_s32) so
--          the controller-side sp_w stays in Sourceful convention.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "50-125k-svk-ac-slew",
    name = "Solis S6 50-125 kW C&I hybrid (SvK, AC-stage slew-limited)",
    manufacturer = "Solis",
    version = "0.3.2",
    protocols = { "modbus" },
    capabilities = { "battery" },
    read_only = false,
    description = "Solis 50-125 kW three-phase C&I hybrid via Modbus RTU; SvK fast-frequency control on the AC power register with configurable deactivation slew.",
    authors = { "David and Blixt L1 contributors", "Sourceful contributors" },
    tested_models = { "S6-GC3P50K", "S6-GC3P100K", "S6-GC3P125K" },
    verification_status = "experimental",
    verification_notes = "Migrated from the Blixt L1 driver source; source has run on hardware under Blixt L1 but no HIL record exists in this repository yet.",
    connection_defaults = {
        unit_id = 1, baud_rate = 9600,
    },
}

PROTOCOL = "modbus"

local rated_w = 0
local control_initialized = false

local battery_rated_w     = 0
local battery_capacity_wh = 0
local soc_min_pct = 0
local soc_max_pct = 100
local battery_max_c_rate = 1.0

-- Slew configuration. Two layers:
--   • `ffr_slew_rate_pct_per_s_default` — set by device config in
--     `driver_init`. Spec-safe default for unknown context.
--   • `ffr_slew_rate_pct_per_s` — the LIVE rate. Defaults to the
--     config value; overridden at runtime by
--     `driver_command("set_slew_rate", pct_per_s)`. The runner uses
--     this hook to flip between SvK FFR §1.4 kort uthållighet
--     (20 %/s) and lang uthållighet ("stegvis deaktivering tillåten"
--     — effectively unbounded; we use 100 %/s = 1 s full→0 which is
--     fast enough to look like a snap on a 10 kW cap but still
--     bounded) per test entry.
-- Default is **no slew enforcement** — the driver behaves like the
-- non-slew sibling unless the caller explicitly constrains it via
-- `driver_command("set_slew_rate", pct)`. This keeps the driver
-- market-agnostic: SvK FFR §1.4 Tabell 3 needs a cap (operator
-- sends 15 %/s via slew_override.json from the runner for kort
-- uthållighet), while FCR-D/N, aFRR, mFRR and operator manual
-- setpoints need full direct droop tracking. 100000 = effectively
-- unbounded (a 10 kW cap would slew in 0.0001 s = one Modbus
-- write). When the runner clears slew_override the driver returns
-- to this safe default automatically.
local ffr_slew_rate_pct_per_s_default = 100000.0
local ffr_slew_rate_pct_per_s = 100000.0
-- 44280 value for battery-port remote control: BIT00-03 = 4
-- (battery), BIT04-07 = 0 (no PV shutdown), rest 0.
local ARM_AC_GRID = 0x0002

-- Slew state: target = what the controller asked for; committed =
-- what we last wrote to 44284; last_write_ms = host.now_ms() at that
-- write. Lets driver_poll step incrementally on each cycle, bounded
-- by REAL elapsed time, not the poll counter (the per-device poll
-- cadence varies with bus load — v0.1.1 used poll_count and saw
-- 139 %/s instead of 20 %/s because the actual cycle was ~14 ms not
-- the 100 ms estimate).
local slew_target_w = 0
local slew_committed_w = 0
-- Last valid SoC (1-100) + how long reads have been invalid — see
-- the hold logic in driver_poll.
local last_good_soc_pct = nil
local soc_invalid_polls = 0
-- Self-heal stability guard: committed at the previous poll.
local self_heal_prev_committed_w = 0
local slew_last_write_ms = 0

local last_commanded_w = 0
local self_heal_disagree_polls = 0
local SELF_HEAL_FLOOR_W      = 500
-- 4 polls (~0.6 s at the 150 ms cycle) — enough for the inverter's
-- own ~0.3 s step-follow latency so a fresh activation never trips.
local SELF_HEAL_RUN_REQUIRED = 4
local poll_count = 0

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

-- Set when a write failed on the link rather than at the device.
local link_failed = false

-- The two hosts report a failed write differently (spec/host-api.md):
-- Blixt L1 returns true or raises; FTW returns an error string and never
-- raises. Check both, so a refusal is seen on either host — and in the
-- test harness, which follows the FTW convention.
local function host_write_ok(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok and (res == nil or res == true) then return true end
    if not device_refused(res) then link_failed = true end
    return false
end

-- When driver_default_mode last tried a revert that the device refused, so
-- it tries again at most once a minute.
local REVERT_RETRY_MS = 60000
local revert_try_ms = nil

-- Poll reads with bounded retry. The host counts every failed read
-- against the poll and takes a driver that fails forever offline, so a
-- block the inverter never answers must not be re-read every poll for
-- the life of the session. After BUNDLE_MISSES_BEFORE_SKIP misses in a
-- row a block is left alone — but only for BUNDLE_RETRY_EVERY polls:
-- these blocks are what the control path measures against, and a bus
-- hiccup must not blind the driver for the rest of the session. A
-- skipped block comes straight back the moment it answers.
local BUNDLE_MISSES_BEFORE_SKIP = 3
local BUNDLE_RETRY_EVERY        = 12   -- ≈ 1 min at the 5 s poll
local bundle_misses = {}
local bundle_skips  = {}

local function bundle_read(addr, count, kind, label)
    local misses = bundle_misses[addr] or 0
    if misses >= BUNDLE_MISSES_BEFORE_SKIP then
        local skipped = (bundle_skips[addr] or 0) + 1
        if skipped < BUNDLE_RETRY_EVERY then
            bundle_skips[addr] = skipped
            return false, nil
        end
        bundle_skips[addr] = 0
    end
    local ok, regs = pcall(host.modbus_read, addr, count, kind)
    if ok and regs ~= nil then
        for i = 1, count do
            if regs[i] == nil then ok = false break end
        end
    end
    if ok and regs ~= nil then
        if misses >= BUNDLE_MISSES_BEFORE_SKIP then
            host.log("info", "poll: " .. label .. " block " .. addr .. " is answering again")
        end
        bundle_misses[addr] = 0
        return true, regs
    end
    misses = misses + 1
    bundle_misses[addr] = misses
    if misses == BUNDLE_MISSES_BEFORE_SKIP then
        host.log("warn", "poll: " .. label .. " block " .. addr .. " failed " .. misses
            .. " reads in a row; probing every " .. BUNDLE_RETRY_EVERY .. " polls")
    end
    return false, nil
end
local SLOW_STATUS_EVERY_POLLS = 12 -- driver_poll returns 5s ⇒ ~60s

-- ── What the battery can do now ──────────────────────────────────────
-- docs/WRITING-A-DRIVER.md, "What a battery can do now". 25004-25019
-- are read on the slow status poll, one 16-register read about every
-- 60 s, as before. A value is held until the next read, and a read
-- that fails clears it: it is never sent again after a failed read.
--
--   25004-25011  this unit: available charge / discharge / AC import /
--                AC export power, U32, 1 W
--   25012-25019  the same four for a parallel system
--
-- WHICH FIGURE: the parallel-system value first, then this unit's, as
-- in earlier versions. Blixt L1 feeds inverter available_import_W /
-- available_export_W into its arbitrator clamp. battery.W (34755) is
-- this unit's battery, so this unit's 25004-25011 would match it more
-- closely, but switching is a decision for the Solis site owners, not
-- part of a telemetry change. Both sets are logged at the first read.
--
-- LIVE OR NOT: the notes on hand do not say outright that these follow
-- the BMS. They are read-only (FC04) registers in the Remote Control
-- block, next to 25003, whose BIT01..09 flag a BMS, inverter or grid
-- limit. That reads as the inverter's own live figure, not a setting,
-- but it is unconfirmed. Source: the vendor documents the full
-- solis_50_125k driver cited, Solis RS485_MODBUS ESINV-33000ID Hybrid
-- (2021-12-28, under NDA) and the "50~125K FCR Application" sheet of
-- "Modbus Register usage scheme of Application Scenarios" (Ver
-- 20260304/20260310). Neither is public, so neither is in upstream_docs.
--
-- TEMPERATURES, read with the block above, on the same poll:
--   34350-34351  min / max cell temperature   S16, 0.1 °C (one 2-reg read)
--   33093        inverter module temperature  S16, 0.1 °C (one 1-reg read)
-- That is two small reads a minute more on the 9600-baud link. These
-- addresses come from the full solis_50_125k driver (Blixt gateway,
-- commit d95e07f), which cites the Solis documents named above. We
-- could not read those documents, and the addresses are not yet
-- verified on hardware. temperature_C is the middle of the coldest and
-- hottest cell, sent only when both answer and lie in -40..100 °C; the
-- inverter module gets -40..150 °C, since power electronics derate
-- above 100 °C. Held until the next read; a failed read leaves them out.
-- The two reads go through bundle_read, so a register this unit does
-- not have stops costing a failed read every minute.
--
-- 1000 kW bound: well above a 125 kW unit and its battery. A larger U32
-- is a not-present sentinel (0xFFFFFFFF) or a bad read, not a limit.
local MAX_LIMIT_W = 1000000
local limits_logged = false
local lim = {}   -- charge_w, discharge_w, import_w, export_w, temp_c

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------

local function s32_be(hi, lo)
    if hi == nil or lo == nil then return nil end
    local raw = hi * 65536 + lo
    if raw >= 2147483648 then raw = raw - 4294967296 end
    return raw
end

local function u32_be(hi, lo)
    if hi == nil or lo == nil then return nil end
    return hi * 65536 + lo
end

-- A number inside [lo, hi], else nil. Also drops NaN and infinities.
local function within(v, lo, hi)
    if type(v) ~= "number" or v ~= v or v < lo or v > hi then return nil end
    return v
end

-- Read 25004-25019 and the temperatures into `lim`. Every value comes
-- from this read or is nil: a read that failed, or a value out of range,
-- leaves it out. Metrics go to history on the poll the block was read.
local function s16(u)
    if u == nil then return nil end
    if u >= 0x8000 then return u - 0x10000 end
    return u
end

-- Cell and inverter temperatures into `lim` (see TEMPERATURES above).
local function read_temperatures()
    local ok_ct, ct = bundle_read(34350, 2, "input", "cell-temperature")
    local ok_it, it = bundle_read(33093, 1, "input", "inverter-temperature")
    local cell_min_c, cell_max_c, inverter_c = nil, nil, nil
    if ok_ct then
        local tmin, tmax = s16(ct[1]), s16(ct[2])
        cell_min_c = within(tmin and tmin / 10, -40, 100)
        cell_max_c = within(tmax and tmax / 10, -40, 100)
        if cell_min_c and cell_max_c and cell_min_c <= cell_max_c then
            lim.temp_c = (cell_min_c + cell_max_c) / 2
        end
    end
    if ok_it then
        local t = s16(it[1])
        inverter_c = within(t and t / 10, -40, 150)
    end
    if lim.temp_c then host.emit_metric("battery_temp_c", lim.temp_c, "°C") end
    if cell_min_c then host.emit_metric("battery_cell_temp_min_c", cell_min_c, "°C") end
    if cell_max_c then host.emit_metric("battery_cell_temp_max_c", cell_max_c, "°C") end
    if inverter_c then host.emit_metric("inverter_temp_c", inverter_c, "°C") end
end

local function read_battery_limits()
    lim = {}
    read_temperatures()
    local ok_av, av = pcall(host.modbus_read, 25004, 16, "input")
    if not (ok_av and av) then
        host.log("warn", "WARN: 25004-25019 available-power block unreadable")
        return
    end
    local function w(i) return within(u32_be(av[i], av[i + 1]), 0, MAX_LIMIT_W) end
    -- Parallel system first, then this unit (see WHICH FIGURE above).
    lim.charge_w    = w(9)  or w(1)
    lim.discharge_w = w(11) or w(3)
    lim.import_w    = w(13) or w(5)
    lim.export_w    = w(15) or w(7)
    if not limits_logged then
        limits_logged = true
        host.log("info", string.format(
            "available power (25004-25019), this unit: charge=%s discharge=%s " ..
            "import=%s export=%s W; parallel system: charge=%s discharge=%s " ..
            "import=%s export=%s W",
            tostring(u32_be(av[1], av[2])), tostring(u32_be(av[3], av[4])),
            tostring(u32_be(av[5], av[6])), tostring(u32_be(av[7], av[8])),
            tostring(u32_be(av[9], av[10])), tostring(u32_be(av[11], av[12])),
            tostring(u32_be(av[13], av[14])), tostring(u32_be(av[15], av[16]))))
    end
    if lim.charge_w then
        host.emit_metric("battery_available_charge_w", lim.charge_w, "W")
    end
    if lim.discharge_w then
        host.emit_metric("battery_available_discharge_w", lim.discharge_w, "W")
    end
end

local function write_seq(label, writes)
    host.log("info", "[" .. label .. "] writing " .. #writes .. " registers")
    for _, w in ipairs(writes) do
        local addr, val = w[1], w[2]
        local u = val
        if u < 0 then u = u + 0x10000 end
        u = u % 0x10000
        local ok = host_write_ok(host.write, addr, u)
        if not ok then
            host.log("error", "[" .. label .. "] FAIL reg " .. addr .. " = " .. val)
            return false
        end
        host.log("info", "[" .. label .. "] reg " .. addr .. " = " .. val)
        -- Inter-frame gap. Modbus RTU spec is 3.5 char times
        -- (~3.6 ms @ 9600 baud); the legacy 50 ms here was carry-over
        -- from the original Solis driver and added ~80 ms to every
        -- setpoint dispatch — fatal for FFR §4.2.2 ramp ±50 mHz
        -- (≙ ±250 ms @ 0.2 Hz/s). 10 ms is well above the spec
        -- minimum and proven safe on the Blixt L1 test bench.
        host.sleep(10)
    end
    host.log("info", "[" .. label .. "] OK")
    return true
end

-- Write a signed 32-bit power value to the Solis AC Grid Port
-- power register (44284-85). Sign convention crosses here:
--   * Sourceful (controller-side): +W = charge battery / import from
--     grid, -W = discharge battery / export to grid. This matches the
--     Sourceful battery sign convention, so the upstream arbitrator
--     and slew logic produces the SAME sp_w regardless of whether
--     the active driver controls battery (44282) or AC grid (44284).
--   * Solis AC reg 44284-85: +W = export to grid, -W = import from
--     grid. The sign is flipped relative to Sourceful's convention.
-- We negate `value` at the bus boundary so the controller and the
-- battery-port slew driver share the same internal sign semantics —
-- only the wire-format byte differs between drivers.
local function write_ac_s32(label, base_addr, value)
    local wire = -value  -- Sourceful → Solis AC sign flip
    if wire < 0 then wire = wire + 4294967296 end
    wire = wire % 4294967296
    local hi = math.floor(wire / 65536)
    local lo = wire % 65536
    local ok = host_write_ok(host.write_registers, base_addr, { hi, lo })
    if ok then
        host.log("info", string.format(
            "[%s] FC16 reg %d..%d = %d (Sourceful) → %d (Solis AC wire, hi=%d lo=%d)",
            label, base_addr, base_addr + 1, value, -value, hi, lo))
        host.sleep(10)  -- inter-frame gap; see write_seq for rationale.
        return true
    end
    host.log("warn", "[" .. label .. "] FC16 failed, falling back to 2× FC06")
    return write_seq(label, { { base_addr, hi }, { base_addr + 1, lo } })
end

local function setpoint_cap_w()
    if battery_rated_w > 0 then return battery_rated_w end
    if battery_capacity_wh > 0 then
        return math.floor(battery_capacity_wh * battery_max_c_rate)
    end
    return 0
end

local function read_rated_w()
    local ok, regs = pcall(host.modbus_read, 33067, 1, "input")
    if not ok or not regs or not regs[1] then return 0 end
    return regs[1] * 10
end

-- Per-step budget = rate × cap × elapsed_since_last_commit.
--
-- `elapsed_ms` is clamped at MAX_BUDGET_ELAPSED_MS = 1000 ms (= SvK
-- FFR 1.6 §1.4 Tabell 3 measurement window). This is the only knob
-- that matters: the maximum single-step jump is rate × cap × 1 s,
-- which IS the configured rate measured over the SvK window. So the
-- 1-s sliding metric (`_ffr_deact_rate_max_pct_per_s`) can never read
-- a peak above the configured rate, regardless of poll-cycle jitter
-- or driver_poll stalls.
--
-- This replaces an earlier hard-coded MAX_FINAL_STEP_FRAC_OF_CAP =
-- 1.5 % cap that ran independently of `ffr_slew_rate_pct_per_s` —
-- which silently overrode the no-slew default (100 000 %/s) and
-- forced every FCR-D / FCR-N deactivation through a ~2.5 kW/s tail,
-- failing FCR-D 8.0 §3.1.2 Req 4 (deact energy ≤ 2.5 s × ΔP_ss_theo).
-- See the Blixt L1 test-site capture of 2026-06-09
-- `sourceful_solis_fcrd_..._20260609T061544Z`.
local MAX_BUDGET_ELAPSED_MS = 1000

-- Returns math.huge when cap is unknown (no slew enforcement —
-- fail-open so a meterless rig isn't jammed by the slew block).
local function slew_step_budget_w(elapsed_ms)
    local cap = setpoint_cap_w()
    if cap <= 0 then return math.huge end
    if elapsed_ms < 0 then elapsed_ms = 0 end
    if elapsed_ms > MAX_BUDGET_ELAPSED_MS then
        elapsed_ms = MAX_BUDGET_ELAPSED_MS
    end
    local elapsed_s = elapsed_ms / 1000.0
    return cap * (ffr_slew_rate_pct_per_s / 100.0) * elapsed_s
end

-- Safe wall-clock read. host.now_ms is provided by recent l1 hosts.
-- If absent (older host), returns 0 — caller falls back to a fixed
-- single-step write per cycle (which is still bounded but coarser).
local function now_ms()
    if type(host.now_ms) == "function" then
        local ok, v = pcall(host.now_ms)
        if ok and type(v) == "number" then return v end
    end
    return 0
end

-- Step `committed_w` toward `target_w` by at most `max_step_w`.
-- Returns the next committed value. When the elapsed budget covers
-- the full remaining delta, jump straight to target — `max_step_w`
-- is already bounded by rate × cap × 1 s (the SvK measurement
-- window), so a snap inside that bound is below the configured rate
-- by construction.
local function slew_next_w(committed_w, target_w, max_step_w)
    local delta = target_w - committed_w
    if math.abs(delta) <= max_step_w then return target_w end
    if delta > 0 then return math.floor(committed_w + max_step_w + 0.5) end
    return math.floor(committed_w - max_step_w + 0.5)
end

-- ---------------------------------------------------------------------
-- driver_init — READ-ONLY identification + capture config.
-- ---------------------------------------------------------------------
function driver_init(config)
    host.set_make("Solis")

    config = config or {}
    if type(config.battery_rated_w) == "number" and config.battery_rated_w > 0 then
        battery_rated_w = math.floor(config.battery_rated_w)
        host.log("info", "config: battery_rated_w = " .. battery_rated_w .. " W")
    end
    if type(config.battery_capacity_wh) == "number" and config.battery_capacity_wh > 0 then
        battery_capacity_wh = math.floor(config.battery_capacity_wh)
        host.log("info", "config: battery_capacity_wh = " .. battery_capacity_wh .. " Wh")
    end
    if type(config.battery_soc_min_pct) == "number" then
        soc_min_pct = math.floor(config.battery_soc_min_pct)
    end
    if type(config.battery_soc_max_pct) == "number" then
        soc_max_pct = math.floor(config.battery_soc_max_pct)
    end
    if type(config.battery_max_c_rate) == "number" and config.battery_max_c_rate > 0 then
        battery_max_c_rate = config.battery_max_c_rate
    end
    if type(config.ffr_slew_rate_pct_per_s) == "number"
       and config.ffr_slew_rate_pct_per_s > 0 then
        ffr_slew_rate_pct_per_s_default = config.ffr_slew_rate_pct_per_s
        ffr_slew_rate_pct_per_s         = config.ffr_slew_rate_pct_per_s
        host.log("info", "config: ffr_slew_rate_pct_per_s = " ..
                         string.format("%.2f", ffr_slew_rate_pct_per_s) .. " %/s (default)")
    end
    if battery_capacity_wh > 0 then
        host.log("info", "config: SoC band = " .. soc_min_pct .. "%-" .. soc_max_pct .. "%")
    end

    -- SN: reg 33004-33019, 16 regs, 32-byte ASCII direct. Retry 3×.
    local sn = nil
    for attempt = 1, 3 do
        local ok_sn, sn_regs = pcall(host.modbus_read, 33004, 16, "input")
        if ok_sn and sn_regs then
            sn = host.decode_string(sn_regs, 1, 16)
            if sn and #sn > 0 then break end
        end
        host.log("warn", "SN read attempt " .. attempt .. " failed, retrying...")
        host.sleep(500)
        sn = nil
    end
    if not sn or #sn == 0 then
        host.log("error", "INIT FAIL: cannot read serial number after 3 attempts")
        return false
    end
    host.set_sn(sn)
    host.log("info", "SN: " .. sn)

    local ok_m, mr = pcall(host.modbus_read, 33000, 4, "input")
    if ok_m and mr then
        host.set_model(string.format("S6-3PH-HV(0x%04X)", mr[1] or 0))
        host.log("info", string.format("model=0x%04X dsp=0x%04X hmi=0x%04X proto=0x%04X",
            mr[1] or 0, mr[2] or 0, mr[3] or 0, mr[4] or 0))
    else
        host.set_model("S6-3PH-HV")
    end

    local ok_pv, pvr = pcall(host.modbus_read, 34799, 1, "input")
    if ok_pv and pvr and pvr[1] then
        local v = pvr[1]
        local major = math.floor(v / 256)
        host.log("info", string.format("Remote Control Protocol Version = 0x%04X (V%d)",
            v, major))
        if major ~= 1 then
            host.log("warn", "WARN: protocol major != 1 — V1 control path may not apply")
        end
    else
        host.log("warn", "WARN: reg 34799 (protocol version) unreadable")
    end

    rated_w = read_rated_w()
    host.set_rated_w(math.floor(rated_w))
    host.log("info", "rated=" .. rated_w .. "W (reg 33067 apparent ×10)")

    host.set_warmup_s(2)
    return true
end

-- ---------------------------------------------------------------------
-- Control init — arm battery Remote Mode (44280 = 0x0004).
-- BYPASSES slew: init MUST take inverter to 0 W immediately.
-- ---------------------------------------------------------------------
local function arm_remote_mode()
    if rated_w == 0 then rated_w = read_rated_w() end

    local ok = write_seq("init", { { 44280, ARM_AC_GRID } })
    if ok then
        ok = write_ac_s32("init", 44284, 0)
    end

    control_initialized = ok
    if ok then
        last_commanded_w = 0
        slew_target_w = 0
        slew_committed_w = 0
        slew_last_write_ms = now_ms()
        self_heal_disagree_polls = 0
        host.log("info", "Sleeping 1000ms for Remote Mode to settle")
        host.sleep(1000)
        local ok_rs, rs = pcall(host.modbus_read, 25003, 1, "input")
        if ok_rs and rs and rs[1] then
            local ready = (math.floor(rs[1] / 1) % 2) == 1
            host.log("info", string.format("post-arm 25003=0x%04X ready=%s",
                rs[1], tostring(ready)))
        end
    end
    return ok
end

-- ---------------------------------------------------------------------
-- driver_poll — FAST telemetry + deferred slew step.
-- ---------------------------------------------------------------------
function driver_poll()
    poll_count = poll_count + 1
    local ok_b, bb = bundle_read(34755, 2, "input", "battery-power")
    local ok_a, aa = bundle_read(34765, 2, "input", "ac-power")
    local ok_s, s1 = bundle_read(33139, 1, "input", "soc")

    -- nil, not 0, when the read failed: a fabricated 0 W reads as "idle"
    -- to every consumer (the same trap the SoC hold below exists for).
    local bat_w = nil
    if ok_b and bb then
        bat_w = s32_be(bb[1], bb[2])
    end
    local ac_w = nil
    if ok_a and aa and aa[1] and aa[2] then
        ac_w = s32_be(aa[1], aa[2])
    end

    local soc1 = ok_s and s1 and s1[1] or nil
    local soc_pct = (soc1 ~= nil and soc1 >= 1 and soc1 <= 100) and soc1 or nil
    -- Hold the last GOOD SoC through invalid reads (Modbus miss, or
    -- the register reading 0 during load transients). Emitting 0 on a
    -- bad read told every consumer "battery empty": on 2026-06-11 the
    -- SvK runner's SoC guard aborted the Req 12 endurance suite at a
    -- claimed 0 % while the real SoC was ~60 %, skipping 18 tests.
    if soc_pct ~= nil then
        last_good_soc_pct = soc_pct
    elseif last_good_soc_pct ~= nil then
        soc_pct = last_good_soc_pct
        soc_invalid_polls = soc_invalid_polls + 1
        if soc_invalid_polls % 100 == 1 then
            host.log("warn", string.format(
                "WARN: SoC read invalid for %d polls — holding last good %d%%",
                soc_invalid_polls, soc_pct))
        end
    end
    if soc_pct ~= nil and soc_pct == last_good_soc_pct then
        soc_invalid_polls = (soc1 ~= nil and soc1 >= 1 and soc1 <= 100)
            and 0 or soc_invalid_polls
    end
    -- nil, not 0 %, before the first good reading: 0 % reads as an
    -- empty battery.
    local bat_soc = soc_pct and (soc_pct / 100)

    if poll_count == 1 or (poll_count % SLOW_STATUS_EVERY_POLLS) == 0 then
        read_battery_limits()
    end

    -- ── Slew step ──────────────────────────────────────────────────
    -- If `committed_w` hasn't reached `target_w` yet (a pending
    -- deactivation, registered by driver_command but not yet fully
    -- written down), step it now. One step per poll cycle, bounded
    -- by `slew_step_budget_w(elapsed_ms)`. Real wall-clock time —
    -- poll cadence varies with bus load, so poll_count is unreliable
    -- for rate enforcement.
    if control_initialized and slew_committed_w ~= slew_target_w then
        local now = now_ms()
        local elapsed_ms = (now > 0 and slew_last_write_ms > 0)
            and (now - slew_last_write_ms) or 0
        local max_step = slew_step_budget_w(elapsed_ms)
        local next_w = slew_next_w(slew_committed_w, slew_target_w, max_step)
        if next_w ~= slew_committed_w then
            host.log("info", string.format(
                "slew: %dW → %dW (target=%dW, step≤%dW, elapsed=%dms)",
                slew_committed_w, next_w, slew_target_w,
                math.floor(max_step + 0.5), elapsed_ms))
            if write_seq("slew", { { 44280, ARM_AC_GRID } }) then
                if write_ac_s32("slew", 44284, next_w) then
                    slew_committed_w = next_w
                    slew_last_write_ms = now > 0 and now or slew_last_write_ms
                    last_commanded_w = next_w
                end
            end
        end
    end

    -- ── Self-heal latch (generalised) ──────────────────────────────
    -- Original form only covered "commanded 0 but battery still
    -- running". The Req 12 endurance test exposed the inverse:
    -- Solis Remote Mode silently REVERTS after ~5 min without a
    -- register write, dropping a commanded ±10 kW hold to 0 W
    -- (2026-06-11, 15-min ramp-3 hold released at t≈392 s = hold
    -- start + 300 s). Now ANY sustained disagreement between the
    -- measured power and a STABLE committed setpoint re-arms Remote
    -- Mode and rewrites the setpoint. Guarded on committed being
    -- unchanged between polls so an in-flight slew/ramp (where
    -- disagreement is expected) never trips it.
    -- AC-PORT variant: self-heal must compare the **AC grid-port**
    -- readback (ac_w, reg 34765) against committed_w — NOT the DC
    -- battery readback (bat_w, reg 34755). On a hybrid inverter the DC
    -- battery power differs from AC grid power by house load + losses,
    -- so comparing bat_w would spuriously fire self-heal on every
    -- faithfully-held AC setpoint. write_ac_s32 negates value at the
    -- wire (Sourceful +import → Solis AC -import), so a held AC
    -- setpoint reads back as ac_w ≈ -slew_committed_w. Skip the check
    -- when ac_w is nil (AC readback unavailable this poll).
    if control_initialized and ac_w ~= nil then
        local err_w = math.abs(ac_w - (-slew_committed_w))
        local tol_w = math.max(SELF_HEAL_FLOOR_W,
                               math.abs(slew_committed_w) * 0.15)
        if err_w > tol_w
           and slew_committed_w == self_heal_prev_committed_w
           and slew_committed_w == slew_target_w then
            self_heal_disagree_polls = self_heal_disagree_polls + 1
            if self_heal_disagree_polls >= SELF_HEAL_RUN_REQUIRED then
                host.log("warn", string.format(
                    "self-heal: committed=%dW but ac_w=%dW for %d polls — re-arm + rewrite",
                    slew_committed_w, ac_w, self_heal_disagree_polls))
                if write_seq("self-heal", { { 44280, ARM_AC_GRID } }) then
                    write_ac_s32("self-heal", 44284, slew_committed_w)
                    slew_last_write_ms = now_ms()
                end
                self_heal_disagree_polls = 0
            end
        else
            self_heal_disagree_polls = 0
        end
        self_heal_prev_committed_w = slew_committed_w
    end

    -- Left out without a SoC reading or a configured capacity: 0 Wh would
    -- say the battery is full (or empty) when the driver does not know.
    local chg_eh_wh, dis_eh_wh = nil, nil
    if battery_capacity_wh > 0 and soc_pct then
        local span = soc_max_pct - soc_min_pct
        if span > 0 then
            local hi = math.min(soc_pct, soc_max_pct)
            local lo = math.max(soc_pct, soc_min_pct)
            chg_eh_wh = math.max(0, math.floor(battery_capacity_wh * (soc_max_pct - hi) / 100))
            dis_eh_wh = math.max(0, math.floor(battery_capacity_wh * (lo - soc_min_pct) / 100))
        end
    end

    -- Nothing answered ⇒ nothing to report. The slew/self-heal above
    -- keeps running; telemetry stays silent until the bus is back.
    if not ((ok_b and bb) or (ok_a and aa) or (ok_s and s1)) then
        return 5000
    end

    host.emit("battery", {
        W                      = bat_w,
        SoC_nom_fract          = bat_soc,
        available_charge_Wh    = chg_eh_wh,
        available_discharge_Wh = dis_eh_wh,
        available_charge_W     = lim.charge_w,
        available_discharge_W  = lim.discharge_w,
        temperature_C          = lim.temp_c,
    })
    if ac_w ~= nil then
        host.emit("inverter", {
            W = ac_w,
            available_import_W = lim.import_w,
            available_export_W = lim.export_w,
        })
    end

    return 5000
end

-- ---------------------------------------------------------------------
-- Control — battery power setpoint via V1.
-- Slew on deactivation; immediate on activation. init/deinit bypass.
-- ---------------------------------------------------------------------
local function deinit_safe_revert()
    host.log("info", "CMD: deinit → safe revert (slew BYPASSED)")
    control_initialized = false
    last_commanded_w = 0
    slew_target_w = 0
    slew_committed_w = 0
    slew_last_write_ms = now_ms()
    self_heal_disagree_polls = 0
    local ok1 = write_ac_s32("deinit", 44284, 0)
    local ok3 = write_seq("deinit", { { 44280, 0 } })
    return ok1 and ok3
end

function driver_command(action, power_w, ctx)
    revert_try_ms = nil
    host.log("info", "CMD: action=" .. tostring(action) .. " power_w=" .. tostring(power_w or 0))

    if action == "init" then
        return arm_remote_mode()
    end

    if action == "deinit" then
        return deinit_safe_revert()
    end

    if action == "set_slew_rate" then
        -- Runtime slew-rate override. `power_w` is reused as the
        -- numeric carrier (driver_command signature has no extra
        -- scalar slot). Test runner sends this before each FFR test:
        --   kort uthållighet (§1.4 Tabell 3 max 20 %/s) → 20
        --   lang uthållighet (§1.4 "stegvis deaktivering tillåten")
        --     → e.g. 100 (effectively unbounded for a 10 kW cap)
        -- Reset to config default when 0 / negative is sent.
        local pct = power_w or 0
        if pct <= 0 then
            ffr_slew_rate_pct_per_s = ffr_slew_rate_pct_per_s_default
            host.log("info", string.format(
                "set_slew_rate: reset to default %.2f %%/s",
                ffr_slew_rate_pct_per_s))
        else
            ffr_slew_rate_pct_per_s = pct
            host.log("info", string.format(
                "set_slew_rate: %.2f %%/s (was default %.2f %%/s)",
                ffr_slew_rate_pct_per_s, ffr_slew_rate_pct_per_s_default))
        end
        return true
    end

    if action == "battery" then
        if not control_initialized then
            host.log("info", "CMD: auto-arming Remote Mode (first battery call)")
            if not arm_remote_mode() then
                host.log("error", "CMD FAIL: Remote Mode arm failed")
                return false
            end
        end

        local target_w = power_w or 0
        local cap = setpoint_cap_w()
        if cap > 0 then
            if target_w >  cap then target_w =  cap end
            if target_w < -cap then target_w = -cap end
        end

        slew_target_w = target_w

        local mag_target    = math.abs(target_w)
        local mag_committed = math.abs(slew_committed_w)

        if mag_target >= mag_committed then
            -- Activation, hold, or direction-up-in-magnitude: pass
            -- through. FFR §1.2 Tabell 2 caps full activation at
            -- 0.70 s (C-tier) — slew would break that. Note: this
            -- ALSO covers sign changes where the new magnitude grows
            -- (e.g. committed=-3 kW → target=+5 kW), which is the
            -- right semantic — the operator wants new power flowing.
            local dir = (target_w > 0 and "charge")
                or (target_w < 0 and "discharge") or "stop"
            host.log("info", string.format(
                "CMD: %s %dW (activation/hold, slew bypassed) → 44284-85=%d",
                dir, target_w, target_w))
            if not write_seq("battery", { { 44280, ARM_AC_GRID } }) then
                host.log("error", "CMD FAIL: could not re-assert arm 44280")
                return false
            end
            local ok = write_ac_s32("battery", 44284, target_w)
            if ok then
                slew_committed_w = target_w
                slew_last_write_ms = now_ms()
                last_commanded_w = target_w
                self_heal_disagree_polls = 0
            end
            return ok
        else
            -- Deactivation: register the target, let driver_poll
            -- step `committed_w` toward it at the configured rate.
            -- Return true so the controller sees the command as
            -- accepted — the slew is a control policy, not a fault.
            --
            -- Do NOT touch `slew_last_write_ms` here. The budget
            -- clock measures time since the last BUS WRITE; an
            -- earlier version reset it on every deact command, which
            -- starved the slew entirely under a continuously-falling
            -- setpoint (arbitrator dispatches every ~16 ms mid-flank
            -- → elapsed pinned ≈0 → budget ≈0 → no writes, then one
            -- cliff-snap when the flank levels off — observed live
            -- 2026-06-10 on the battery-port twin). Post-activation
            -- budget accumulation is already bounded by
            -- MAX_BUDGET_ELAPSED_MS (1 s = SvK measurement window).
            host.log("info", string.format(
                "CMD: deactivate registered, target=%dW (committed=%dW, " ..
                "slew %.1f%%/s, ~%.1fs to reach target)",
                target_w, slew_committed_w, ffr_slew_rate_pct_per_s,
                math.abs(target_w - slew_committed_w) /
                math.max(1, cap * ffr_slew_rate_pct_per_s / 100.0)))
            return true
        end
    end

    host.log("error", "CMD FAIL: unknown action '" .. tostring(action) .. "'")
    return false
end

-- driver_default_mode is the one control path a host may call on a
-- timer (watchdog, lease expiry, shutdown) rather than on a command. FTW
-- Core blocks every command after a refused revert until a later call
-- here holds, so a failed one is false. One the device refused is tried
-- again at most once a minute; one lost on the link goes out again on the
-- next call, so the revert lands as soon as the device answers. The 44280
-- arm also reverts on its own 5-minute vendor timeout.
function driver_default_mode()
    local now = host.now_ms()
    if revert_try_ms and now - revert_try_ms < REVERT_RETRY_MS then return false end
    host.log("info", "CMD: default_mode → safe revert (slew BYPASSED)")
    link_failed = false
    local ok = deinit_safe_revert()
    revert_try_ms = not ok and not link_failed and now or nil
    return ok
end

function driver_cleanup()
end
