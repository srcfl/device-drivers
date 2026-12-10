-- Fox ESS inverters on the H3-Smart register map: the 1K5-HI series
-- (three-phase hybrid, model strings like "1K5-HI-10-V1") and the
-- H3-Smart family they share the map with.
-- Emits: PV, Battery, Meter
-- Register type: HOLDING (FC 0x03), 32-bit values high word first
-- Port: 502, Modbus unit 247
--
-- Register map from the nathanmarlor/foxess_modbus community project
-- (Inv.H3_SMART profile), validated against a 1K5-HI-10-V1 on real
-- hardware: PV string power agrees with V*A within 0.5%, and
-- load + battery + pv balances against the grid CT within inverter
-- losses.
--
-- This device answers unknown registers with silence, not a Modbus
-- exception, so a wrong address costs a full read timeout. Every
-- address below was seen answering on hardware. The BMS block
-- (37609..37620) only answers single-register reads; SoC and battery
-- temperature are read one register at a time for that reason.
--
-- The distinct H1/H3 (11000-range) register map lives in the separate
-- `foxess` driver.
--
-- CONTROL DRIVER: battery dispatch and PV curtailment through the
-- vendor remote-control block. Ships through the signed channel with
-- control intact (the catalog marks it control: true); it began as a
-- local operator override and was hardware-validated in that role
-- before publishing.
--
-- ============================ SEMANTICS ============================
-- The setpoint at 46003/46004 is the INVERTER'S AC ACTIVE POWER,
-- export-positive. It is not battery power and not a grid-meter
-- target. The inverter reaches the number by any means available --
-- running PV, curtailing PV, charging, or discharging -- bounded by
-- what the battery accepts at that moment.
--
-- Hardware evidence behind this model (1K5-HI-10-V1, 2026-08-03/05),
-- each once misdiagnosed before the model fell out:
--   * write -5000 ("charge 5 kW" naively): imported 4.5 kW from the
--     grid for 12 h against an idle plan -- import runs until the
--     battery's charge ceiling, and imported power DISPLACES PV
--     before adding to it;
--   * write +500 with a full battery in full sun ("discharge 500"
--     naively): the inverter CURTAILED PV 3191 W -> 600 W instead of
--     discharging -- the operator saw the array throttle, which the
--     meter data alone could not reveal;
--   * bare `vendor = -target` appeared to work for discharge on
--     2026-08-03 only because PV was ~0 that evening; the naive form
--     is correct exactly when PV is zero.
-- The same semantics are confirmed independently by the
-- nathanmarlor/foxess_modbus remote-control implementation, whose
-- comments describe the import-displaces-PV behaviour verbatim.
--
-- ========================== TRANSLATION ============================
-- DISCHARGE (battery_target < 0), hardware-validated 2026-08-05
-- (commanded -1000 in full sun: battery -1080, PV uncurtailed):
--     vendor = pv_now + |battery_target|
-- PV passes through at max; the battery fills the difference. The
-- ~8% overshoot is DC->AC conversion loss (the AC side is what we
-- set); the host's closed loop absorbs it.
--
-- CHARGE (battery_target > 0) is NOT a formula but a guarded one:
-- imported power displaces PV first, and a naive setpoint spirals
-- (curtailed PV -> lower reading -> deeper import). Guards, in order:
--   1. BMS ceiling: read Pwr_limit_Bat_up (46018/46019) fresh at the
--      command and on every refresh; effective charge is capped at
--      that limit minus a 200 W margin. The margin is the reference
--      implementation's finding: command right at the limit and the
--      inverter clips PV while the battery takes ~50 W less than it
--      could -- the gap is what lets PV fill in. Below a 250 W floor
--      the charge is accepted as PENDING, day or night: command a
--      gentle CHARGE_PROBE_W charge (night: AC = -probe; daylight:
--      AC = pv - probe), keep the session alive, re-read the limit
--      every poll, apply the true setpoint the moment it rises, give
--      up after a 3 min patience window (a genuine full / cold /
--      fault hold; native self-use then serves better than a fight).
--      Why a probe instead of refusing or waiting: the limit register
--      follows power FLOW, not capability. A pack that has sat idle
--      dozes off and reports no headroom until current actually
--      moves. Refusing re-releases the session so nothing ever asks
--      (the loop behind grid charging never working at night,
--      2026-08-18/19: 5 h of refusals at 10% SoC, 20 C pack), a
--      night-only fix left the identical loop in daylight with the
--      battery idle at the SoC floor (2026-08-19/20, SoC 11-14%,
--      sun up), and a polite held-at-zero session proved insufficient
--      on hardware (metric: 12+ min of flat-0 limit across held
--      sessions). The unguarded v0.2.0 charged 4.5 kW from this
--      exact idle state just by asking -- asking is the wake-up call.
--      The reference avoids the entire class by never gating on a
--      first read; the probe keeps its spirit and our ceiling guard.
--   2. Daylight split (PV string VOLTAGE >= 70 V -- voltage says the
--      panels are awake even when power is ~0 at dawn; power says
--      nothing at night):
--        daylight: vendor = pv_now - p_eff   (import only appears
--                  implicitly when p_eff exceeds live PV)
--        night:    vendor = -p_eff           (pure import; nothing
--                  to displace -- the reference does exactly this)
--   3. Import/export crossing pause: when the computed setpoint
--      changes sign between refreshes, write one cycle of 0 W first.
--      Reference finding: crossing in one step can oscillate.
--   4. Bounded worst case, documented deliberately: if the inverter
--      chooses to curtail PV rather than charge (seen only with a
--      full battery so far), the fresh-PV recomputation converges to
--      import-only charging capped by guard 1 -- wasteful of PV but
--      bounded; it cannot run away. If testing shows curtailment at
--      healthy SoC too, the next step is the reference's P-loop on
--      import power with battery-uptake feedback, not a bigger cap.
--
-- Divergence from the reference, on purpose: it swaps the fallback
-- work mode per direction (FEED_IN_FIRST for discharge, BACK_UP for
-- charge) to bias the inverter's behaviour if remote control drops.
-- This driver keeps SELF_USE as the only fallback: it is the mode the
-- operator runs, it never imports to the battery and never exports
-- the battery, and a dead-man fallback should be boring.
--
-- ============================ SAFETY ===============================
-- Two dead-man's switches: the vendor-side timeout (46002, refreshed
-- every poll; must be >= 60 s -- the master samples this block slowly
-- and a 15 s session expires unseen) and a driver-side 60 s command
-- lease. driver_default_mode releases remote control explicitly.
-- Charge is refused at SoC >= 99%: the inverter ignores its own Max
-- SoC under remote control (reference finding, and this battery
-- reached 100% under FTW charge on 2026-08-05).
--
-- While remote control is on, the battery must not be asked to
-- discharge more than |target| plus a small tolerance. The AC
-- setpoint is the inverter's active power, and this pack fills any
-- shortfall from the battery: a PV reference of 882 W with the array
-- still at ~80 W made the battery do -2518 W against a -1755 W target
-- (1K5-HI-10-V1, 2026-12-03 14:33, low sun). So the PV term written
-- under remote control is the measured PV, not a probe above it.
-- Hold at zero still releases to self-use when the pack cannot take
-- surplus. A discharge does too, but only after it has been at least
-- 200 W inside house load for 3 polls, and it stays released until
-- the discharge has been at least 200 W outside house load for 12
-- polls (about a minute). A discharge larger than 500 W that is
-- already that far inside house load releases on the next poll.
-- Near a full pack (SoC >= 96%), targets inside ±500 W are one mode.
-- The driver keeps that mode for 120 s, so a core target flipping
-- between 0 and +300–450 W, or a house load swinging 1.2–2.1 kW,
-- does not toggle remote control, hold and release. On startup the
-- driver writes remote control off before it reads, so a setpoint
-- left by the previous process cannot discharge the battery. pv_ref
-- is refreshed only from a measurement that is not sitting on the
-- cap while the pack is near full, and otherwise decays. An explicit
-- curtail cap is still applied on top.
--
-- ========================= PV CURTAILMENT ==========================
-- `curtail` / `curtail_disable` ride the same remote-control block:
-- this hardware has one validated lever, the AC setpoint, so a
-- curtail cap is a CEILING on the inverter's AC output. Physics of a
-- hybrid: PV beyond the cap charges the battery first (up to the live
-- BMS limit) and genuine PV curtailment begins only past that --
-- hardware-proven 2026-08-05, when a full battery plus an AC setpoint
-- below production curtailed the array 3191 W -> 600 W. That ordering
-- is what the host's negative-export guard wants: export never
-- exceeds cap minus house load, and energy is stored, not thrown
-- away, whenever the battery has room. Consequences, documented
-- rather than hidden:
--   * a cap ABOVE current PV holds the battery at zero (the hold
--     formula is the ceiling's floor) where native self-use would
--     have charged -- the planner only sends binding caps and the
--     manual hold is bounded at 30 min, so this is accepted;
--   * at night there is no PV to cap and an AC=0 hold would block
--     self-use discharge, so a curtail-only session stands down while
--     the cap stays armed; it re-engages at first daylight;
--   * a battery command and a cap compose as min(): the battery may
--     charge above its commanded target while the cap binds (the
--     inverter balances into it), bounded by the BMS ceiling.
--
DRIVER = {
  id = "foxess_h3_smart",
  name = "FoxESS H3-Smart / 1K5",
  manufacturer = "Fox ESS",
  version = "0.12.4",
  host_api_min = 1,
  host_api_max = 2,
  protocols = { "modbus" },
  capabilities = { "pv", "battery", "meter", "pv-curtail" },
  description = "Fox ESS H3-Smart register map: 1K5-HI series and H3-Smart three-phase hybrids. Modbus-TCP port 502, unit 247. Battery dispatch and PV curtailment via the vendor remote-control block.",
  authors = { "Sourceful Labs AB" },
  tested_models = { "1K5-HI-10-V1" },
  verification_status = "production",
  verified_by = { "Leitet@1K5-HI-10-V1:4d" },
  verified_at = "2026-08-06",
  verification_notes = "Verified on 1K5-HI-10-V1 hardware over multi-day operation: telemetry (PV per-string, battery, per-phase grid CT, energy counters), battery dispatch in charge, discharge and hold, and PV curtailment. A grid cut on 2026-12-03 confirmed Status 3 bit 0 as off-grid, and that 39067 = 0x0980 during that island is not a device fault. H3-Smart family shares the register map but has not been tested on H3-Smart hardware.",
  read_only = false,
}

PROTOCOL = "modbus"

-- Blixt L1 loads a target-specific artifact from this same source and
-- validates these promises at load time (tools/driver_package.py
-- requires the table for the blixt-l1 target). `live` mirrors exactly
-- what driver_poll emits; SoC, temperature and the energy counters are
-- omitted from an emit when their block has given up, same as every
-- other field here.
-- Model regs 30000..30015, serial regs 30016..30031, both ASCII.
local MODEL_ADDR  = 30000
-- One block covers inverter state through temperature:
-- pv V/A 39070..39077, grid V 39123..39125, freq 39139, temp 39141.
local STATUS_ADDR  = 39063
local STATUS_COUNT = 79
-- EPS / backup output, holding 39201..39218, read only. A new block,
-- not a reuse of the grid CT: the meter phases stay the grid CT.
-- foxess_modbus lists a 32-bit pair as [low word, high word] because
-- ModbusController.read shifts the first address by 0 and the next by
-- 16 (entity_descriptions.py, Inv.H3_SMART; issue #669). Current R is
-- [39205, 39204] and power R is [39211, 39210], so the high word sits
-- at the lower address. That is the same order as decode_i32_be and
-- the one this 1K5 already confirmed on the PV pairs at 39279.
-- FoxESS Modbus definition V1.05.04.00: voltage u16 x 0.1 V, current
-- i32 x 0.001 A, power i32 with the raw word in W (the integration's
-- 0.001 scale turns those watts into kW), frequency u16 x 0.01 Hz.
-- The PDF types the frequency I16; the integration reads it unsigned,
-- and so does this driver.
local EPS_ADDR  = 39201
local EPS_COUNT = 18
-- Load and inverter-side battery: load total 39225..39226,
-- battery voltage 39227, current 39228..39229, power total 39237..39238.
local POWER_ADDR  = 39219
local POWER_COUNT = 20
-- PV string power, i32 pairs: pv1 39279.., pv2 39281.., pv3 39283..,
-- pv4 39285...
local PV_ADDR  = 39279
local PV_COUNT = 8
-- Grid CT power, i32 pairs in 0.1 W units. Vendor sign: positive =
-- export. Total at 38814; per-phase R/S/T at 38816/38818/38820 — the
-- site meter's per-phase data feeds FTW's fuse bars.
local CT_ADDR  = 38814
local CT_COUNT = 8
-- Energy counters, u32 pairs in 0.01 kWh: solar 39601.., feed-in
-- 39613.., grid consumption 39617...
local ENERGY_ADDR  = 39601
local ENERGY_COUNT = 18
-- BMS singles (the individual-read-only block).
local SOC_ADDR      = 37612
local BAT_TEMP_ADDR = 37611
-- Highest and lowest cell temperature, i16 x 0.1 C, battery 1
-- (foxess_modbus _bms_entities, H3_PRO_SET | H3_SMART). Not yet seen
-- answering on the 1K5, and an unknown address here costs a timeout, so
-- each is read on every sixth poll (CELL_TEMP_EVERY_POLLS). They have
-- their own retry rather than `read`'s give-up, which lasts until restart:
-- one comms outage would turn them off for good. After three misses in a
-- row an address is asked again on every CELL_TEMP_RETRY_POLLS-th poll
-- until it answers, one timeout per retry on a unit without them.
local CELL_TEMP_EVERY_POLLS = 6
local CELL_TEMP_RETRY_POLLS = 60
local CELL_TEMPS = {
  { addr = 37617, metric = "battery_cell_temp_max_c", misses = 0, wait = 0 },
  { addr = 37618, metric = "battery_cell_temp_min_c", misses = 0, wait = 0 },
}

-- What the battery can do now (docs/WRITING-A-DRIVER.md).
local TEMP_MIN_C, TEMP_MAX_C = -40, 100

local function plausible_temp(c)
  if c == nil or c < TEMP_MIN_C or c > TEMP_MAX_C then
    return nil
  end
  return c
end

-- Remote control block (single-register writes only for enable/timeout;
-- the setpoint is one multi-register write, high word at 46003).
local RC_ENABLE_ADDR  = 46001
local RC_TIMEOUT_ADDR = 46002
local RC_POWER_ADDR   = 46003
local WORK_MODE_ADDR  = 49203
local WORK_MODE_SELF_USE = 1

-- The inverter reverts to its fallback work mode when the timeout
-- expires without a refresh. Hardware-derived floor: the master
-- processor samples the remote-control block slowly, and a 15 s
-- session expired before it ever acted — writes landed, read back
-- correctly, and did nothing. The FoxESS app's own force periods use
-- these same registers with a period-length timeout. 60 s is long
-- enough for the master to act and still reverts the inverter within
-- a minute if this driver dies; the driver-side lease below is the
-- tighter of the two guards.
local RC_TIMEOUT_S = 60
-- Battery charge ceiling register (i32 pair, high word at 46018):
-- how much the battery accepts right now, BMS included.
local BAT_CHARGE_LIMIT_ADDR = 46018
-- See the CHARGE section of the header for all three of these.
local CHARGE_BMS_MARGIN_W = 200
local CHARGE_BMS_FLOOR_W  = 250
-- How long a night charge may hold at 0 W waiting for the sleeping
-- BMS limit to come alive before the refusal is treated as genuine.
-- The RC block is sampled slowly by the inverter master (the same
-- fact behind the 60 s timeout floor), so seconds are not enough.
local CHARGE_WAKE_PATIENCE_MS = 180000
-- The wake stimulus, and the uptake ramp behind it. Hardware findings
-- on the discovering 1K5 (2026-08-20 morning, via the limit metric):
-- a session that asks for nothing never wakes the pack (12+ min of
-- flat-0 limit across held-at-zero sessions), and the register stays
-- flat 0 EVEN WHILE the pack demonstrably charges at the probe level
-- -- in the idle-at-floor state the register is simply dead, while
-- the pack itself takes whatever is asked (the unguarded v0.2.0
-- imported 4.5 kW from this exact state). So: probe with a gentle
-- charge, and when the pack provably follows, ramp the request on
-- MEASURED UPTAKE -- the guard the header's charge section always
-- named as the next step. The register path still takes over the
-- moment Pwr_limit_Bat_up actually rises.
local CHARGE_PROBE_W = 200
-- Ramp step per poll while escalating on uptake, and the fraction of
-- the current request the pack must be following for the ramp (or the
-- request itself) to be trusted.
local CHARGE_RAMP_STEP_W = 500
local CHARGE_FOLLOW_FRACTION = 0.5
local PV_VOLTS_DAYLIGHT   = 70
-- The PV reading is DC-side; the AC terminals see less after
-- conversion, and feeding raw DC PV into the AC setpoint makes the
-- inverter cover the gap from the battery. Two hardware calibration
-- points on this unit's efficiency curve (residual at held zero):
--   2026-08-05: -70 W at 2455 W PV, factor 1.0   -> eta ~ 0.972
--   2026-08-06: +71 W at 4025 W PV, factor 0.965 -> eta ~ 0.983
-- Efficiency rises with load, so one constant cannot zero both ends;
-- 0.977 keeps the residual within ~+/-25 W across the daytime range,
-- erring toward a few watts of charge (benign) in strong sun rather
-- than a steady drain. Recalibrate from held-zero residuals if panels
-- or firmware change.
local PV_AC_EFF = 0.977
-- Hold-at-zero release. Enter when SoC says the pack is full, leave
-- only once it has fallen clear of that band, so a reading that
-- chatters between 98 and 99 does not re-arm the AC cap. Compared in
-- whole percent: 98/100 is not exact in binary.
local HOLD_FULL_ENTER_PCT = 98
local HOLD_FULL_EXIT_PCT = 96
-- |battery W| at or under this is "not moving". A healthy hold is
-- also near 0 W; that alone must not release (self-use would start
-- the charge the hold exists to stop). The ratchet signal is this
-- idle power together with DC PV having fallen onto the AC cap.
local HOLD_IDLE_BAT_W = 100
local HOLD_PV_MIN_W = 50
-- PV at or below the AC cap, but not a collapse far past one derate
-- step. 0.90 covers a couple of missed 2.3% steps. A cloud that cuts
-- production in half is not the array sitting on our cap.
local HOLD_RATCHET_RATIO = 0.90
-- Remote-control battery bound. A healthy discharge already runs a
-- little past the target (about 80 W at 1000 W on this hardware);
-- 200 W is that slop and no more. The 14:33 overshoot was ~760 W.
local BAT_OVERSHOOT_W = 200
-- Release vs remote dwell. Inside the margin the previous choice
-- stands, so a load that chatters across the target does not flip
-- the mode. 12 polls is about a minute at the 5 s poll.
local DISCHARGE_RELEASE_MARGIN_W = 200
local DISCHARGE_RELEASE_POLLS = 3
local DISCHARGE_REENTER_POLLS = 12
-- Near-full small-signal dwell. SoC 96% is already close enough for
-- the 12:40 flap (target 0 vs +300–450 W, load 1.2–2.1 kW). A target
-- inside ±500 W does not change mode for two minutes. A larger
-- discharge is not held back by that timer.
local NEAR_FULL_PCT = 96
local SMALL_TARGET_W = 500
local MODE_DWELL_MS = 120000
-- The driver-side lease: without a fresh battery command inside this
-- window, release remote control rather than keep refreshing a stale
-- setpoint forever.
local RC_LEASE_MS = 60000

local identity_reported = false
local rated_w = nil
-- Device-fault latch: only raise/clear on a status block we actually
-- read, and only write the host state on a change (mirrors sungrow).
local fault_active = nil
-- 39067 while the inverter is islanded. nathanmarlor/foxess_modbus#1314
-- measured 0x0980 on a P3-5.0-SH through real outages, and a
-- 1K5-HI-10-V1 grid cut on 2026-12-03 did the same with Status 3
-- off-grid. Raising device_fault for it made FTW drop the driver, so
-- site SoC went to 0 while 37612 still read 86%. It is the island.
local ISLAND_FAULT = 0x0980
-- Last status3/fault words we logged for that island code. Nil when
-- the suppression is not in force, so leaving and re-entering logs again.
local island_fault_sig = nil

-- Remote-control state. rc_enabled tracks whether *we* enabled it: the
-- FoxESS app's own strategy periods use the same register, so a driver
-- that did not enable remote control must never write the disable.
local rc_enabled = false
local rc_target_w = nil       -- site convention: positive = charge
local rc_command_ms = 0
-- millis when a charge first found the BMS limit below the floor;
-- nil when no charge is waiting. See CHARGE_WAKE_PATIENCE_MS.
local charge_wake_since = nil
-- The uptake ramp's current request (W) while the limit register is
-- dead; nil when not ramping. Grows by CHARGE_RAMP_STEP_W per poll
-- while the measured battery charge keeps following.
local charge_ramp_w = nil
-- Battery power from the last poll, site convention (+ = charging).
local last_bat_w = nil
-- PV curtail cap (AC-output ceiling, W). nil = none. Armed by the
-- `curtail` action; only honoured when the operator opted in via
-- supports_pv_curtail (the host injects _supports_pv_curtail).
local pv_curtail_enabled = false
local curtail_cap_w = nil
local last_soc_fract = nil
-- PV generation as a positive magnitude, from the last poll. The
-- setpoint translation needs it; a command that arrives before the
-- first PV reading is refused rather than guessed.
local last_pv_w = nil
-- Highest PV string voltage from the last poll: the daylight detector.
local last_pv_volts = nil
-- Last AC setpoint written, for the sign-crossing pause.
local prev_vendor_w = nil
-- Hold-at-zero stand-down. full latch follows SoC hysteresis.
-- ratchet_floor_w is the DC PV (W) that must be seen again before a
-- zero target may write an AC cap; it stops a curtailed reading from
-- being used as the next cap. Neither is cleared by release_remote_control.
local hold_full_latched = false
local ratchet_floor_w = nil
local hold_release_logged = false
-- PV term that may be substituted for a curtailed last_pv_w. Tracks
-- the fresh reading while the pack can take surplus. House load is the
-- 39225..39226 total from the last power-block read.
local pv_ref_w = nil
local pv_prev_seen_w = nil
local prev_pv_limit_w = nil
local pending_pv_limit_w = nil
local pv_offer_w = nil
local last_load_w = nil
-- Discharge stand-down dwell. release_armed keeps remote control off
-- until export has been clearly needed for DISCHARGE_REENTER_POLLS.
local release_armed = false
local release_streak = 0
local remote_streak = 0
-- "released", "small" (near-full target inside ±500 W) or "active".
local control_mode = nil
local mode_since_ms = 0
local mode_changes = 0
local startup_cleared = false

-- Sanity bound on the computed setpoint: the translation subtracts two
-- live values, and one bad sample should not ask this hardware for
-- something absurd. Comfortably outside its ~10 kW rating both ways.
local MAX_SETPOINT_W = 15000

local function reg(regs, base, addr)
  return regs[addr - base + 1]
end

local function i32(regs, base, addr)
  return host.decode_i32_be(reg(regs, base, addr), reg(regs, base, addr + 1))
end

local function u32(regs, base, addr)
  return host.decode_u32_be(reg(regs, base, addr), reg(regs, base, addr + 1))
end

-- A 16-bit register, scaled, or nil when that word was not in the read.
-- A present 0 stays 0: the device said zero. A missing word stays nil.
local function scaled_u16(regs, base, addr, scale)
  local v = reg(regs, base, addr)
  if v == nil then
    return nil
  end
  return v * scale
end

-- High word at `addr`, low word at `addr + 1`, or nil if either word
-- was not in the read. Never substitutes 0 for a word that did not come
-- back: a short reply must not become a power.
local function i32_present(regs, base, addr)
  local hi = reg(regs, base, addr)
  local lo = reg(regs, base, addr + 1)
  if hi == nil or lo == nil then
    return nil
  end
  return host.decode_i32_be(hi, lo)
end

-- EPS fields that this read actually contained. Keys match the metrics
-- and the inverter emit, so /api/drivers shows the same numbers in both
-- places. Phases are R/S/T as L1/L2/L3.
local function eps_reading(regs)
  local out = {}
  local function put(key, value)
    if value ~= nil then
      out[key] = value
    end
  end
  put("eps_l1_v", scaled_u16(regs, EPS_ADDR, 39201, 0.1))
  put("eps_l2_v", scaled_u16(regs, EPS_ADDR, 39202, 0.1))
  put("eps_l3_v", scaled_u16(regs, EPS_ADDR, 39203, 0.1))
  local a1 = i32_present(regs, EPS_ADDR, 39204)
  local a2 = i32_present(regs, EPS_ADDR, 39206)
  local a3 = i32_present(regs, EPS_ADDR, 39208)
  if a1 ~= nil then put("eps_l1_a", a1 * 0.001) end
  if a2 ~= nil then put("eps_l2_a", a2 * 0.001) end
  if a3 ~= nil then put("eps_l3_a", a3 * 0.001) end
  put("eps_l1_w", i32_present(regs, EPS_ADDR, 39210))
  put("eps_l2_w", i32_present(regs, EPS_ADDR, 39212))
  put("eps_l3_w", i32_present(regs, EPS_ADDR, 39214))
  put("eps_w", i32_present(regs, EPS_ADDR, 39216))
  put("eps_hz", scaled_u16(regs, EPS_ADDR, 39218, 0.01))
  return out
end

-- A block that has stopped answering. The host counts every failed
-- host.modbus_read against the poll whether or not this driver caught
-- the error, so a block retried on every poll costs a failed poll on
-- every poll and the stale-telemetry watchdog takes the driver offline.
-- Three attempts absorb a transient blip; after that we stop asking.
-- A restart re-probes, so firmware that gains the block is picked up.
local GIVE_UP_AFTER = 3
local read_failures = {}

local function read(addr, count)
  if (read_failures[addr] or 0) >= GIVE_UP_AFTER then
    return nil
  end
  local ok, regs = pcall(host.modbus_read, addr, count, "holding")
  if ok and regs and regs[1] ~= nil then
    read_failures[addr] = nil
    return regs
  end
  local failures = (read_failures[addr] or 0) + 1
  read_failures[addr] = failures
  if failures == GIVE_UP_AFTER then
    host.log("info", string.format(
      "foxess_h3_smart: block %d did not answer %d times; leaving it " ..
      "alone until restart", addr, GIVE_UP_AFTER))
  end
  return nil
end

local function report_identity()
  local regs = read(MODEL_ADDR, 32)
  if not regs then
    return
  end
  local model  = host.decode_string(regs, 1, 16)
  local serial = host.decode_string(regs, 17, 16)
  if model == "" then
    return
  end
  host.set_model(model)
  if serial ~= "" then
    host.set_sn(serial)
  end
  -- Rated power straight from the family name: 1K5-HI-<kW>-V1.
  local kw = model:match("^1K5%-HI%-(%d+)")
  if kw then
    rated_w = tonumber(kw) * 1000
    pcall(host.set_rated_w, rated_w)
  end
  if not model:find("^1K5%-") and not model:find("^H3%-") then
    host.log("warn", "foxess_h3_smart: model '" .. model ..
      "' is not a known H3-Smart-map family; telemetry may be wrong")
  end
  identity_reported = true
end

function driver_init(config)
  host.set_make("FoxESS")
  pv_curtail_enabled = config ~= nil and config._supports_pv_curtail == true
end

local function read_battery_charge_limit_w()
  local regs = read(BAT_CHARGE_LIMIT_ADDR, 2)
  if not regs then
    return nil
  end
  -- Sign varies by model/firmware (the reference expects negative,
  -- this hardware has read positive); the magnitude is the limit.
  local v = math.abs(host.decode_i32_be(regs[1], regs[2]))
  if v > 20000 then
    return nil -- implausible for this hardware; treat as unreadable
  end
  return v
end

-- Defined below. Discharge calls it; the local must exist first.
local pv_reference_w

-- Translate a battery target (site convention, charge-positive) into
-- the vendor AC setpoint. Returns vendor watts, or nil + reason.
-- See the header for the model and every guard's justification.
local function compute_vendor(battery_target_w)
  if battery_target_w < 0 then
    -- DISCHARGE: AC = pv_ref * eff + |target|. pv_ref is the fresh
    -- reading when the pack can take surplus, and the upward probe
    -- when it cannot. The battery fills the difference; PV is given
    -- that reference as room, not the last curtailed sample.
    local pv = pv_reference_w()
    if pv == nil then
      return nil, "no PV reading yet"
    end
    return pv * PV_AC_EFF - battery_target_w
  end
  if battery_target_w == 0 then
    -- Healthy hold, pack able to take surplus: AC = pv * eff pins the
    -- battery at 0 and lets PV export. Zero must be an enforced
    -- setpoint then, not a release: self-use absorbs the surplus and
    -- a controller that releases watches native charging surge back
    -- (2026-08-05, ~90 s limit cycle, battery 250..2300 W). The full
    -- pack and the curtailment ratchet are decide_hold, not this line.
    if last_pv_w == nil then
      return nil, "no PV reading yet"
    end
    return last_pv_w * PV_AC_EFF
  end
  -- Charge: guard 1, the live BMS ceiling.
  local limit = read_battery_charge_limit_w()
  if limit == nil then
    return nil, "battery charge limit unreadable"
  end
  if limit < CHARGE_BMS_FLOOR_W then
    -- PENDING, day or night: the limit register follows the battery's
    -- ACTIVITY, not its capability -- an idle battery dozes off and
    -- reports no headroom until a session asks and waits. Refusing
    -- releases the session so nothing ever asks: that loop made grid
    -- charging never work at night (2026-08-18/19), and the night-only
    -- 0.9.4 fix left the identical loop in daylight with the battery
    -- idle at the SoC floor under weak PV (2026-08-19/20, SoC 11-14%,
    -- battery 0 W, sun up). Hold the battery at zero instead -- night:
    -- AC = 0; daylight: AC = pv, so PV passes to house + grid -- keep
    -- the session alive, re-read every poll, and let the refresh
    -- path's patience window bound a genuine full/cold/fault hold.
    -- Uptake ramp: the pack following the current request is the
    -- capability signal the dead register cannot give. Grow the
    -- request one step per poll while it follows; fall back to the
    -- probe when it stops.
    local request = CHARGE_PROBE_W
    local following = (last_bat_w or 0) >= (charge_ramp_w or CHARGE_PROBE_W) * CHARGE_FOLLOW_FRACTION
    if following then
      request = math.min(battery_target_w, (charge_ramp_w or CHARGE_PROBE_W) + CHARGE_RAMP_STEP_W)
    else
      -- Decay one step rather than reset: the inverter can lag a poll
      -- behind a raised request, and a full reset would saw-tooth.
      request = math.max(CHARGE_PROBE_W, (charge_ramp_w or CHARGE_PROBE_W) - CHARGE_RAMP_STEP_W)
    end
    charge_ramp_w = request
    local why = "probing " .. request .. " W while the BMS charge limit sleeps"
    if (last_pv_volts or 0) >= PV_VOLTS_DAYLIGHT then
      if last_pv_w == nil then
        return nil, "no PV reading yet"
      end
      return last_pv_w * PV_AC_EFF - request, why, true
    end
    return -request, why, true
  end
  local p_eff = math.min(battery_target_w, limit - CHARGE_BMS_MARGIN_W)
  -- Guard 2: daylight by string voltage, not power.
  if (last_pv_volts or 0) >= PV_VOLTS_DAYLIGHT then
    if last_pv_w == nil then
      return nil, "no PV reading yet"
    end
    return last_pv_w * PV_AC_EFF - p_eff
  end
  return -p_eff
end

-- The host's write bindings return an error string on failure and
-- nothing on success -- they do not raise. pcall alone therefore
-- reports success for a failed write; both layers must be checked.
local function checked_write(addr, value)
  local ok, err = pcall(host.write, addr, value)
  if ok and err == nil then
    return true
  end
  return false, tostring(err)
end

local function checked_write_multi(addr, values)
  local ok, err = pcall(host.write_registers, addr, values)
  if ok and err == nil then
    return true
  end
  return false, tostring(err)
end

local function soc_percent()
  if last_soc_fract == nil then
    return nil
  end
  return math.floor(last_soc_fract * 100 + 0.5)
end

-- True when a zero target must not write AC = pv * eff. Either the
-- pack is in the full band, or DC PV has already been pulled down
-- onto a positive AC cap we wrote (battery idle, PV still present).
-- A healthy hold keeps DC PV about 2.3% above that cap, so battery
-- power near 0 with the sun up is not by itself a release.
local function update_hold_block()
  local pct = soc_percent()
  if hold_full_latched then
    if pct ~= nil and pct <= HOLD_FULL_EXIT_PCT then
      hold_full_latched = false
    end
  end
  if pct ~= nil and pct >= HOLD_FULL_ENTER_PCT then
    hold_full_latched = true
  end
  if ratchet_floor_w ~= nil and last_pv_w ~= nil and last_pv_w > ratchet_floor_w then
    ratchet_floor_w = nil
  end
  local idle = math.abs(last_bat_w or 0) <= HOLD_IDLE_BAT_W
  local limit = prev_pv_limit_w or prev_vendor_w
  local on_cap = limit ~= nil and limit > 0
    and last_pv_w ~= nil and last_pv_w >= HOLD_PV_MIN_W
    and last_pv_w <= limit
    and last_pv_w >= limit * HOLD_RATCHET_RATIO
  if not hold_full_latched and ratchet_floor_w == nil and idle and on_cap then
    -- The floor is the DC PV that produced this cap. Re-arming a hold
    -- before the array is back above it would write the curtailed
    -- number and step the cap down again.
    ratchet_floor_w = limit / PV_AC_EFF
  end
  return hold_full_latched or ratchet_floor_w ~= nil
end

-- PV watts for the AC formula. Always the measurement. A stored
-- reference above the measurement is snapped down before it can be
-- written: on this inverter that gap is battery discharge.
function pv_reference_w()
  -- The setpoint uses the measurement. pv_ref_w is a separate,
  -- decaying record of unthrottled PV and is not written into AC.
  return last_pv_w
end

local function set_control_mode(mode)
  if control_mode == mode then
    return
  end
  if control_mode ~= nil then
    mode_changes = mode_changes + 1
  end
  control_mode = mode
  mode_since_ms = host.millis()
  host.emit_metric("foxess_mode_changes", mode_changes)
end

local function near_full_band()
  -- SoC only. A curtailment floor at a half-full pack must still be
  -- allowed to clear when PV climbs back; that is not the 12:40 flap.
  local pct = soc_percent()
  if pct ~= nil and pct >= NEAR_FULL_PCT then
    return true
  end
  return hold_full_latched
end

local function small_target(site_w)
  return site_w >= -SMALL_TARGET_W and site_w <= SMALL_TARGET_W
end

-- A reading at or under the AC cap we last wrote, while the pack is
-- near full, is the curtailed value. It must not become pv_ref.
local function pv_sample_is_curtailed()
  if last_pv_w == nil or not near_full_band() then
    return false
  end
  local limit = pv_offer_w or prev_pv_limit_w
  return limit ~= nil and limit > 0 and last_pv_w <= limit
end

local function refresh_pv_ref()
  if last_pv_w ~= nil and not pv_sample_is_curtailed() then
    pv_ref_w = last_pv_w
    return
  end
  if pv_ref_w == nil then
    return
  end
  pv_ref_w = math.floor(pv_ref_w * 0.8)
  if pv_ref_w < HOLD_PV_MIN_W then
    pv_ref_w = nil
  elseif last_pv_w ~= nil and pv_ref_w <= last_pv_w then
    -- Do not settle on the curtailed sample.
    pv_ref_w = nil
  end
end

-- For target 0: "release", a whole-watt AC setpoint, or nil + reason.
-- An explicit curtail cap is core asking for a ceiling. That ceiling
-- is written as itself once the pack cannot take surplus, so a
-- curtailed PV reading cannot walk it down. With no cap, remote
-- control is released and self-use exports.
local function decide_hold()
  local blocked = update_hold_block()
  if not blocked then
    if last_pv_w == nil then
      return nil, "no PV reading yet"
    end
    return math.floor(last_pv_w * PV_AC_EFF + 0.5)
  end
  if curtail_cap_w == nil then
    return "release"
  end
  if last_pv_w == nil then
    return nil, "no PV reading yet"
  end
  local cap = math.floor(curtail_cap_w + 0.5)
  local pv = pv_reference_w()
  if pv == nil then
    return nil, "no PV reading yet"
  end
  local pv_pass = math.floor(pv * PV_AC_EFF + 0.5)
  local limit = prev_pv_limit_w or prev_vendor_w
  local on_cap = limit ~= nil and limit > 0
    and last_pv_w ~= nil and last_pv_w <= limit
    and last_pv_w >= limit * HOLD_RATCHET_RATIO
  if on_cap and limit > pv_pass then
    return math.min(cap, limit)
  end
  return math.min(cap, pv_pass)
end

-- Returns ok, why, pending, released. `pending` is true when a night
-- charge is holding at 0 W waiting for the BMS limit (see compute_vendor).
-- `released` is true when a zero target stood down to self-use instead
-- of writing an AC cap.
local function commit_vendor(vendor, why, pending)
  if vendor > MAX_SETPOINT_W then
    vendor = MAX_SETPOINT_W
  elseif vendor < -MAX_SETPOINT_W then
    vendor = -MAX_SETPOINT_W
  end
  -- Guard 3: one cycle of 0 W when crossing import/export.
  if prev_vendor_w ~= nil and
     ((prev_vendor_w > 0 and vendor < 0) or (prev_vendor_w < 0 and vendor > 0)) then
    vendor = 0
  end
  prev_vendor_w = vendor
  if pending_pv_limit_w ~= nil then
    prev_pv_limit_w = pending_pv_limit_w
    -- Kept across a release so a sample sitting on this cap is still
    -- recognised as curtailed. A higher reading clears it.
    pv_offer_w = pending_pv_limit_w
  end
  pending_pv_limit_w = nil
  hold_release_logged = false
  -- Two's complement from the signed value directly. Adding 2^32 first
  -- would be exact only where Lua numbers are doubles; Lua's modulo is
  -- floored, so this yields the same two words while every operand
  -- stays small enough for a single-precision host.
  local hi = math.floor(vendor / 65536) % 65536
  local lo = vendor % 65536
  local ok, werr = checked_write_multi(RC_POWER_ADDR, { hi, lo })
  if not ok then
    return false, werr
  end
  return true, why, pending, false
end

local function write_setpoint(battery_target_w)
  local vendor, why, pending = compute_vendor(battery_target_w)
  if vendor == nil then
    return false, why
  end
  -- Whole watts: the PV derate makes vendor fractional, and the word
  -- split below assumes an integer (a fractional low word reaches the
  -- host as a float and only works because Go coerces it).
  vendor = math.floor(vendor + 0.5)
  -- Hard bound: AC <= measured PV (AC) + |discharge| + tolerance.
  -- A higher number is extra battery discharge when PV does not rise
  -- in the same cycle. A curtail cap may still pull it lower.
  if battery_target_w < 0 and last_pv_w ~= nil then
    local max_vendor = math.floor(last_pv_w * PV_AC_EFF + 0.5)
      + (-battery_target_w) + BAT_OVERSHOOT_W
    if vendor > max_vendor then
      vendor = max_vendor
    end
  end
  if curtail_cap_w ~= nil and vendor > curtail_cap_w then
    vendor = curtail_cap_w
  end
  if battery_target_w < 0 then
    local pv_ac = vendor + battery_target_w
    if pv_ac < 0 then pv_ac = 0 end
    pending_pv_limit_w = pv_ac
  elseif battery_target_w == 0 then
    pending_pv_limit_w = vendor
  end
  return commit_vendor(vendor, why, pending)
end

-- Defined below; apply stands down before enabling remote control.
local release_remote_control

local function ensure_remote_control()
  if rc_enabled then
    return true
  end
  -- Fallback first: if we vanish and the timeout fires, the inverter
  -- lands in self-use rather than whatever mode was last configured.
  local ok, mode = pcall(host.modbus_read, WORK_MODE_ADDR, 1, "holding")
  if ok and mode and mode[1] ~= nil and mode[1] ~= WORK_MODE_SELF_USE then
    checked_write(WORK_MODE_ADDR, WORK_MODE_SELF_USE)
  end
  if not checked_write(RC_TIMEOUT_ADDR, RC_TIMEOUT_S) then return false end
  if not checked_write(RC_ENABLE_ADDR, 1) then return false end
  rc_enabled = true
  return true
end

-- One count per poll, not per apply. A command in the same poll must
-- not advance the streak a second time.
local function update_discharge_hysteresis()
  if rc_target_w == nil or rc_target_w >= 0 then
    return
  end
  if curtail_cap_w ~= nil or not update_hold_block() or last_load_w == nil then
    release_streak = 0
    remote_streak = 0
    if curtail_cap_w ~= nil or not (hold_full_latched or ratchet_floor_w ~= nil) then
      release_armed = false
    end
    return
  end
  local export_w = -rc_target_w
  -- A real export-sized discharge that the house already covers
  -- releases on this poll. The ±500 W band is the oscillation, not this.
  if export_w > SMALL_TARGET_W
     and export_w <= last_load_w - DISCHARGE_RELEASE_MARGIN_W then
    release_armed = true
    release_streak = DISCHARGE_RELEASE_POLLS
    remote_streak = 0
    return
  end
  if export_w <= last_load_w - DISCHARGE_RELEASE_MARGIN_W then
    remote_streak = 0
    release_streak = release_streak + 1
    if release_streak >= DISCHARGE_RELEASE_POLLS then
      release_armed = true
    end
  elseif export_w > last_load_w + DISCHARGE_RELEASE_MARGIN_W then
    release_streak = 0
    remote_streak = remote_streak + 1
    if release_armed and remote_streak >= DISCHARGE_REENTER_POLLS then
      release_armed = false
    end
  else
    release_streak = 0
    remote_streak = 0
  end
end

-- Remote off, but the discharge target stays so the next polls can
-- finish the dwell. Lease expiry and default mode still clear it.
local function pause_remote_control()
  prev_vendor_w = nil
  prev_pv_limit_w = nil
  pending_pv_limit_w = nil
  if rc_enabled then
    rc_enabled = false
    checked_write(RC_ENABLE_ADDR, 0)
  end
end

-- Armed by update_discharge_hysteresis. An explicit curtail cap still
-- needs the setpoint. Unknown load never arms a release.
local function self_use_covers_discharge(site_w)
  if site_w >= 0 or curtail_cap_w ~= nil then
    return false
  end
  if not update_hold_block() then
    return false
  end
  return release_armed
end

local function apply_remote_control(site_w)
  -- Near full, a target inside ±500 W does not leave the mode we are
  -- already in until the dwell expires. 0 and +300–450 W are the same
  -- mode, so they do not count as a change either.
  if near_full_band() and small_target(site_w) and control_mode == "small" then
    -- 0 and a few hundred watts of charge are the same mode.
    site_w = 0
  elseif near_full_band() and small_target(site_w) and control_mode ~= nil
     and host.millis() - mode_since_ms < MODE_DWELL_MS then
    if control_mode == "released" or control_mode == "active" then
      if control_mode == "released" and rc_enabled then
        pause_remote_control()
      end
      if control_mode == "released" then
        return true, "mode dwell", false, true
      end
    end
  end
  if site_w == 0 then
    local decision, why = decide_hold()
    if decision == "release" then
      local was_on = rc_enabled
      release_remote_control()
      if was_on or not hold_release_logged then
        host.log("info", string.format(
          "foxess_h3_smart: hold-at-zero releasing remote control (soc=%s%% pv=%s W bat=%s W); a PV-derived AC cap would curtail",
          tostring(soc_percent()), tostring(last_pv_w), tostring(last_bat_w)))
        hold_release_logged = true
      end
      set_control_mode("released")
      return true, "released to self-use", false, true
    end
    if decision == nil then
      return false, why
    end
    if not ensure_remote_control() then
      return false, "remote control enable failed"
    end
    pending_pv_limit_w = decision
    set_control_mode(near_full_band() and "small" or "hold")
    return commit_vendor(decision, why, false)
  end
  if site_w < 0 and self_use_covers_discharge(site_w) then
    local was_on = rc_enabled
    pause_remote_control()
    if was_on or not hold_release_logged then
      host.log("info", string.format(
        "foxess_h3_smart: discharge %d W inside house load %s W for %d polls at soc=%s%%; releasing remote control",
        -site_w, tostring(last_load_w), DISCHARGE_RELEASE_POLLS, tostring(soc_percent())))
      hold_release_logged = true
    end
    set_control_mode("released")
    return true, "released to self-use", false, true
  end
  if not ensure_remote_control() then
    return false, "remote control enable failed"
  end
  local ok, why, pending, released = write_setpoint(site_w)
  if ok and not (control_mode == "active" and near_full_band()
      and small_target(site_w)
      and host.millis() - mode_since_ms < MODE_DWELL_MS) then
    set_control_mode(near_full_band() and small_target(site_w) and "small" or "active")
  end
  return ok, why, pending, released
end

function release_remote_control()
  rc_target_w = nil
  prev_vendor_w = nil
  prev_pv_limit_w = nil
  pending_pv_limit_w = nil
  charge_wake_since = nil
  charge_ramp_w = nil
  if rc_enabled then
    rc_enabled = false
    checked_write(RC_ENABLE_ADDR, 0)
  end
end

-- The effective battery target for the RC session, or nil when no
-- session should be active right now. A curtail-only session holds
-- the battery at zero under the cap's ceiling -- daylight only (see
-- the curtailment header section).
local function session_target()
  if rc_target_w ~= nil then
    return rc_target_w
  end
  if curtail_cap_w ~= nil and (last_pv_volts or 0) >= PV_VOLTS_DAYLIGHT then
    return 0
  end
  return nil
end

-- Full stand-down: cap disarmed too. Lease expiry, default mode and
-- cleanup land here -- a dead EMS must not leave a cap armed.
local function release_all()
  curtail_cap_w = nil
  release_remote_control()
end

function driver_poll()
  -- Before any read. A process restart leaves 46003 holding the last
  -- export. The inverter keeps acting on it until this write lands.
  if not startup_cleared then
    startup_cleared = true
    checked_write(RC_ENABLE_ADDR, 0)
    rc_enabled = false
  end
  if not identity_reported then
    report_identity()
  end

  local status = read(STATUS_ADDR, STATUS_COUNT)
  local power  = read(POWER_ADDR, POWER_COUNT)
  local pv     = read(PV_ADDR, PV_COUNT)
  local ct     = read(CT_ADDR, CT_COUNT)
  local energy = read(ENERGY_ADDR, ENERGY_COUNT)
  -- Backup output. Separate from the grid CT on purpose: during an
  -- outage the CT reads 0 W per phase and the EPS block is the only
  -- phase information. A miss gives the block up after three, like
  -- every other read() here, and emits nothing for it.
  local eps = read(EPS_ADDR, EPS_COUNT)
  -- The BMS charge ceiling (46018), read once per poll for the battery
  -- emit and the foxess_bms_charge_limit_w metric below.
  local bms_limit = read_battery_charge_limit_w()
  -- Inverter heatsink temperature, from the status block.
  local inverter_c = nil
  if status then
    inverter_c = plausible_temp(
      host.decode_i16(reg(status, STATUS_ADDR, 39141)) * 0.1)
  end

  -- ---- PV ----
  -- A string that reads all-zero V, A and W is not fitted; trailing
  -- absent strings are dropped so `mppts` is as long as the hardware.
  if status and pv then
    local mppts = {}
    local last_present = 0
    for s = 0, 3 do
      local v = reg(status, STATUS_ADDR, 39070 + 2 * s) * 0.1
      local a = reg(status, STATUS_ADDR, 39071 + 2 * s) * 0.01
      local w = i32(pv, PV_ADDR, PV_ADDR + 2 * s)
      if w < 0 then w = 0 end
      mppts[s + 1] = { V = v, A = a, W = w }
      if v ~= 0 or a ~= 0 or w ~= 0 then
        last_present = s + 1
      end
    end
    local pv_w = 0
    for s = 1, last_present do
      pv_w = pv_w + mppts[s].W
    end
    for s = #mppts, last_present + 1, -1 do
      mppts[s] = nil
    end

    local pv_out = {}
    pv_out.W = -pv_w
    pv_out.mppts = mppts
    if rated_w then
      pv_out.rated_w = rated_w
    end
    -- Inverter heatsink temperature rides the pv stream, sungrow-style.
    pv_out.temp_c = inverter_c
    if energy then
      pv_out.total_generation_Wh = u32(energy, ENERGY_ADDR, 39601) * 10
    end
    last_pv_w = pv_w
    local volts = 0
    for s = 1, #mppts do
      if mppts[s].V > volts then volts = mppts[s].V end
    end
    last_pv_volts = volts
    host.emit("pv", pv_out)
  end

  -- ---- Battery ----
  -- Vendor sign: positive = discharge. Site convention: positive = charge.
  if power then
    local bat_out = {}
    bat_out.W = -i32(power, POWER_ADDR, 39237)
    last_bat_w = bat_out.W
    bat_out.V = reg(power, POWER_ADDR, 39227) * 0.1
    bat_out.A = -i32(power, POWER_ADDR, 39228) * 0.001
    local soc = read(SOC_ADDR, 1)
    if soc then
      local fract = soc[1] / 100
      if fract >= 0 and fract <= 1 then
        bat_out.SoC_nom_fract = fract
        last_soc_fract = fract
      end
    end
    local bat_temp = read(BAT_TEMP_ADDR, 1)
    if bat_temp then
      bat_out.temperature_C = plausible_temp(host.decode_i16(bat_temp[1]) * 0.1)
    end
    -- How much the battery takes now. foxess_modbus reads 46018 as the
    -- most the battery accepts, BMS limits included, and this unit has
    -- shown it moving with the BMS (see the CHARGE header). The contract
    -- says 0 means "not allowed now", but here a 0 is left out, on
    -- purpose. A pack that has sat idle reads 0 and still charges when
    -- asked; sending that 0 would excuse a battery that could have
    -- followed. The cost: a cold or full pack that truly refuses charge
    -- also reads 0, the field is absent, and Core sees "unknown" rather
    -- than "limited" (compare srcfl/ftw#1993, the refusal near full). No
    -- discharge counterpart is documented for this map.
    if bms_limit ~= nil and bms_limit > 0 then
      bat_out.available_charge_W = bms_limit
    end
    -- Lifetime counters live in the energy block this poll already
    -- read; added only when it answered (a zero would read as a reset
    -- meter).
    if energy then
      bat_out.total_charge_Wh    = u32(energy, ENERGY_ADDR, 39605) * 10
      bat_out.total_discharge_Wh = u32(energy, ENERGY_ADDR, 39609) * 10
    end
    host.emit("battery", bat_out)
    if bat_out.temperature_C ~= nil then
      host.emit_metric("battery_temp_c", bat_out.temperature_C)
    end
    if bat_out.available_charge_W ~= nil then
      host.emit_metric("battery_available_charge_w", bat_out.available_charge_W)
    end
    -- House load, already in this block (39225..39226). foxess_modbus
    -- lists the pair [39226, 39225]: low word, then high word, which is
    -- high word first at 39225. Raw i32 watts, vendor sign, no new read.
    local load_w = i32_present(power, POWER_ADDR, 39225)
    if load_w ~= nil then
      last_load_w = load_w
      host.emit_metric("house_load_w", load_w)
    end
  end

  -- Cell temperature range, for history only.
  for _, t in ipairs(CELL_TEMPS) do
    if t.wait <= 0 then
      local ok, regs = pcall(host.modbus_read, t.addr, 1, "holding")
      if ok and regs and regs[1] ~= nil then
        t.misses = 0
        local c = plausible_temp(host.decode_i16(regs[1]) * 0.1)
        if c ~= nil then host.emit_metric(t.metric, c) end
      else
        t.misses = t.misses + 1
      end
      if t.misses >= GIVE_UP_AFTER then
        t.wait = CELL_TEMP_RETRY_POLLS
      else
        t.wait = CELL_TEMP_EVERY_POLLS
      end
    end
    t.wait = t.wait - 1
  end

  -- ---- Meter ----
  -- Vendor sign: positive = export. Site convention: positive = import.
  if ct then
    local met_out = {}
    met_out.W = -i32(ct, CT_ADDR, CT_ADDR) * 0.1
    if status then
      met_out.Hz   = reg(status, STATUS_ADDR, 39139) * 0.01
      met_out.L1_V = reg(status, STATUS_ADDR, 39123) * 0.1
      met_out.L2_V = reg(status, STATUS_ADDR, 39124) * 0.1
      met_out.L3_V = reg(status, STATUS_ADDR, 39125) * 0.1
      -- Per-phase CT power (site sign: import-positive), amps derived
      -- as W/V so the sign carries through — FTW's fuse bars read
      -- l1_a..l3_a signed, negative meaning export on that phase.
      met_out.L1_W = -i32(ct, CT_ADDR, 38816) * 0.1
      met_out.L2_W = -i32(ct, CT_ADDR, 38818) * 0.1
      met_out.L3_W = -i32(ct, CT_ADDR, 38820) * 0.1
      if met_out.L1_V > 0 then met_out.L1_A = met_out.L1_W / met_out.L1_V end
      if met_out.L2_V > 0 then met_out.L2_A = met_out.L2_W / met_out.L2_V end
      if met_out.L3_V > 0 then met_out.L3_A = met_out.L3_W / met_out.L3_V end
    end
    if energy then
      met_out.total_import_Wh = u32(energy, ENERGY_ADDR, 39617) * 10
      met_out.total_export_Wh = u32(energy, ENERGY_ADDR, 39613) * 10
    end
    host.emit("meter", met_out)
  end

  -- Fault codes 39067..39069 (already in the status read): any
  -- nonzero raises a device fault carrying the codes; all-zero clears.
  -- Both transitions require a status block we actually read — a
  -- failed read must neither raise nor clear.
  -- Exception, from the 2026-12-03 grid cut and foxess_modbus#1314:
  -- 39067 = 0x0980 alone, while Status 3 bit 0 says off-grid, is the
  -- island itself. Raising device_fault there makes FTW drop the
  -- driver. Any other code still latches, and so does 0x0980 while
  -- the grid is present. The raw words are logged when we suppress.
  if status then
    local f1 = reg(status, STATUS_ADDR, 39067) or 0
    local f2 = reg(status, STATUS_ADDR, 39068) or 0
    local f3 = reg(status, STATUS_ADDR, 39069) or 0
    local hi = reg(status, STATUS_ADDR, 39065)
    local lo = reg(status, STATUS_ADDR, 39066)
    local off_grid = hi ~= nil and lo ~= nil and (lo % 2 == 1)
    local island_only = off_grid and f1 == ISLAND_FAULT and f2 == 0 and f3 == 0
    if island_only then
      local sig = string.format("%d/%d/%d/%d/%d", hi, lo, f1, f2, f3)
      if sig ~= island_fault_sig then
        host.log("info", string.format(
          "foxess_h3_smart: 39067=0x%04X (%d) status3=%d/%d faults=%d/%d/%d while off-grid; not raising device_fault",
          f1, f1, hi, lo, f1, f2, f3))
        island_fault_sig = sig
      end
    else
      island_fault_sig = nil
    end
    local faulted = (f1 ~= 0 or f2 ~= 0 or f3 ~= 0) and not island_only
    if faulted and fault_active ~= true then
      host.set_device_fault(true, string.format(
        "inverter fault codes %d/%d/%d", f1, f2, f3))
      fault_active = true
    elseif not faulted and fault_active ~= false then
      host.set_device_fault(false, "")
      fault_active = false
    end
    -- Diagnostics for the metric browser: the values this week's
    -- debugging kept needing and never had.
    if inverter_c ~= nil then
      host.emit_metric("inverter_temp_c", inverter_c)
    end
    host.emit_metric("foxess_inverter_state", reg(status, STATUS_ADDR, 39063) or -1)
  end

  -- ---- Inverter: grid state and EPS ----
  -- Status 3 (FoxESS Modbus definition V1.05.04.00) is a 32-bit bitfield
  -- at 39065..39066, high word first. Its bit 0, "off-grid", therefore
  -- lands in 39066 bit 0. nathanmarlor/foxess_modbus#1314 measured it on a
  -- P3-5.0-SH of the same register family: 39066 read 1 while islanded and 0
  -- on grid, and 39065 read 0 in both, over two real outages and 27 short
  -- relay trips. A 1K5-HI-10-V1 grid cut on 2026-12-03 confirmed the same
  -- bit, with the grid CT at 0 W per phase. Both words also go to history,
  -- as foxess_status3_hi and _lo: one 32-bit value would not fit a 32-bit
  -- Lua integer. Only this vendor bit decides: an inverter in backup mode
  -- forms its own grid, so V and Hz cannot tell. Core debounces the state.
  -- EPS rides the same emit, and the same names go out as metrics, so the
  -- backup phases show under the driver as well as on the inverter stream.
  -- A missed EPS read leaves those keys out. It never fills the meter.
  local eps_out = nil
  if eps then
    eps_out = eps_reading(eps)
    for key, value in pairs(eps_out) do
      host.emit_metric(key, value)
    end
  end
  if status then
    local hi = reg(status, STATUS_ADDR, 39065)
    local lo = reg(status, STATUS_ADDR, 39066)
    if hi ~= nil and lo ~= nil then
      local inv = {
        grid_state = (lo % 2 == 1) and "off_grid" or "on_grid",
      }
      if eps_out then
        for key, value in pairs(eps_out) do
          inv[key] = value
        end
      end
      host.emit("inverter", inv)
      host.emit_metric("foxess_status3_hi", hi)
      host.emit_metric("foxess_status3_lo", lo)
    end
  end
  if prev_vendor_w ~= nil then
    host.emit_metric("foxess_rc_setpoint_w", prev_vendor_w)
  end
  -- The BMS charge ceiling as a time series: the 2026-08-18/19 night of
  -- refused charging was undiagnosable precisely because this value
  -- was only ever read inside command paths. One extra register pair
  -- per poll buys the ability to see the BMS's mood remotely. Read at
  -- the top of the poll, zeros included.
  if bms_limit ~= nil then
    host.emit_metric("foxess_bms_charge_limit_w", bms_limit)
  end

  -- Keep an active setpoint alive: the vendor timeout needs a
  -- refresh every poll, and the lease releases control when the EMS
  -- stops commanding instead of holding a stale target forever.
  -- SoC is known by now, so a curtailed sample is not copied into pv_ref.
  if last_pv_w ~= nil and pv_offer_w ~= nil and last_pv_w > pv_offer_w then
    pv_offer_w = nil
  end
  refresh_pv_ref()
  -- The dwell is counted here, once per poll, before that refresh.
  update_discharge_hysteresis()
  local refresh_target = session_target()
  if refresh_target ~= nil then
    if host.millis() - rc_command_ms > RC_LEASE_MS then
      host.log("info", "foxess_h3_smart: command lease expired; releasing remote control")
      release_all()
    else
      local ok, why, pending, released = apply_remote_control(refresh_target)
      if released then
        -- Stood down on purpose. The session target is cleared; do not
        -- treat it as a failed write and do not drop an explicit cap.
      elseif not ok and why ~= nil then
        -- The setpoint is no longer computable (battery stopped
        -- accepting charge, PV reading lost). Holding the session
        -- would freeze the last written value; native self-use is the
        -- safer place to wait.
        host.log("warn", "foxess_h3_smart: releasing remote control: " .. why)
        release_all()
      elseif pending then
        if (last_bat_w or 0) >= CHARGE_PROBE_W * CHARGE_FOLLOW_FRACTION then
          -- The pack is charging: pending-with-uptake is success in
          -- progress, not a refusal to time out.
          charge_wake_since = host.millis()
        end
        if charge_wake_since == nil then
          charge_wake_since = host.millis()
        elseif host.millis() - charge_wake_since > CHARGE_WAKE_PATIENCE_MS then
          -- The session has been alive for the whole window and the
          -- BMS still refuses: this is a genuine hold (cold, fault),
          -- not standby lag. Native self-use is the place to wait.
          host.log("warn", "foxess_h3_smart: BMS charge limit stayed below " ..
            CHARGE_BMS_FLOOR_W .. " W past the wake window; releasing remote control")
          release_all()
        end
      else
        charge_wake_since = nil
        charge_ramp_w = nil
      end
    end
  elseif rc_enabled then
    -- An armed cap with nothing to do right now (curtail-only session
    -- after dark): stand the RC session down but keep the cap armed
    -- so first daylight re-engages it.
    release_remote_control()
  end

  if curtail_cap_w ~= nil then
    host.emit_metric("foxess_pv_curtail_cap_w", curtail_cap_w)
  end
  -- After the setpoint refresh, so these match the decision just taken.
  host.emit_metric("foxess_rc_enabled", rc_enabled and 1 or 0)
  host.emit_metric("foxess_hold_released",
    (hold_full_latched or ratchet_floor_w ~= nil) and 1 or 0)
  host.emit_metric("foxess_discharge_released", release_armed and 1 or 0)
  host.emit_metric("foxess_mode_changes", mode_changes)
  -- Always publish, including a cleared reference, so a stale value
  -- does not sit in the metric after the sample was rejected.
  host.emit_metric("foxess_pv_ref_w", pv_ref_w or 0)

  return 5000
end

function driver_command(action, value, context)
  if action == "init" or action == "deinit" then
    return true
  end
  if action == "curtail" then
    if not pv_curtail_enabled then
      return "curtail not enabled; set supports_pv_curtail: true in the driver's config"
    end
    local cap = tonumber(value)
    if cap == nil then
      return "curtail command needs a numeric power_w"
    end
    curtail_cap_w = math.abs(cap)
    rc_command_ms = host.millis()
    local target = session_target()
    if target ~= nil then
      local ok, why = apply_remote_control(target)
      if not ok then
        curtail_cap_w = nil
        return why or "remote control write failed"
      end
    end
    return true
  end
  if action == "curtail_disable" then
    curtail_cap_w = nil
    if rc_target_w ~= nil then
      apply_remote_control(rc_target_w)
    else
      release_remote_control()
    end
    return true
  end
  if action ~= "battery" then
    return "unsupported action: " .. tostring(action)
  end
  local power_w = tonumber(value)
  if power_w == nil then
    return "battery command needs a numeric power_w"
  end
  -- power_w == 0 holds the battery at zero while it can still take
  -- surplus. A full pack, or PV already pulled down onto the AC cap,
  -- releases remote control instead of writing that cap. See decide_hold.

  -- Under remote control the inverter ignores its own Max SoC. Refuse
  -- charge for the whole full-pack latch (98% in, 96% out), not only
  -- at 99%, so a charge does not write a setpoint from curtailed PV.
  if power_w > 0 then
    update_hold_block()
    if hold_full_latched or (last_soc_fract ~= nil and last_soc_fract >= 0.99) then
      return "battery is full; refusing forced charge"
    end
  end
  rc_target_w = power_w
  rc_command_ms = host.millis()
  local ok, why, pending, released = apply_remote_control(power_w)
  if not ok then
    rc_target_w = nil
    return why or "remote control write failed"
  end
  if released then
    return true
  end
  if pending then
    if charge_wake_since == nil then
      charge_wake_since = host.millis()
      host.log("info", "foxess_h3_smart: charge accepted as pending; " .. tostring(why))
    end
  else
    charge_wake_since = nil
  end
  return true
end

function driver_default_mode()
  -- Safe state: the inverter's own self-use logic. Release remote
  -- control; if the write cannot go through, the vendor timeout
  -- reverts the inverter on its own within RC_TIMEOUT_S.
  release_all()
end

function driver_cleanup()
  release_all()
end

-- ====================== CONTROL V2 ENTRYPOINTS =====================
-- Called only by a control-v2 host running the signed package; the v1
-- entrypoints above remain for local operator builds. What changes
-- under v2, all host-enforced:
--   * every command runs inside a bounded write scope, and the result
--     must PROVE itself: "applied" requires at least one acknowledged
--     write plus a readback that the host itself observed;
--   * default mode must always write the release and read it back.
--     The v1 courtesy -- skip the disable when this driver did not
--     enable the session -- cannot be proven to the host, so the
--     signed package owns register 46001 outright. Operators running
--     FoxESS-app schedule periods must not enable managed control;
--     the local v1 build keeps the courtesy.
--   * results are structured tables, not booleans; codes are stable
--     tokens the fleet can aggregate.

local function v2_readback_setpoint()
  local ok, regs = pcall(host.modbus_read, RC_POWER_ADDR, 2, "holding")
  if ok and regs and regs[1] ~= nil then
    return host.decode_i32_be(regs[1], regs[2])
  end
  return nil
end

function driver_command_v2(cmd)
  local settled_state = rc_enabled and "controlled" or "unchanged"
  local command = cmd and (cmd.command or cmd.runtime_action)
  if command ~= "battery" then
    return { status = "rejected", code = "undeclared_command",
             message = "command not implemented: " .. tostring(command),
             device_state = settled_state }
  end
  local power_w = cmd.inputs and tonumber(cmd.inputs.power_w)
  if power_w == nil then
    return { status = "rejected", code = "missing_input",
             message = "battery command needs numeric inputs.power_w",
             device_state = settled_state }
  end
  if power_w > 0 then
    update_hold_block()
    if hold_full_latched or (last_soc_fract ~= nil and last_soc_fract >= 0.99) then
      return { status = "rejected", code = "battery_full",
               message = "battery is full; refusing forced charge",
               device_state = settled_state }
    end
  end
  rc_target_w = power_w
  rc_command_ms = host.millis()
  local ok, why, pending, released = apply_remote_control(power_w)
  if not ok then
    rc_target_w = nil
    return { status = "failed", code = "write_failed",
             message = why or "remote control write failed",
             device_state = "unknown" }
  end
  if released then
    local evidence = nil
    local read_ok, regs = pcall(host.modbus_read, RC_ENABLE_ADDR, 1, "holding")
    if read_ok and regs and regs[1] == 0 then
      evidence = { "write_ack", "readback" }
    end
    return {
      status = "accepted",
      code = power_w < 0 and "discharge_released_self_use" or "hold_released_self_use",
      message = "pack cannot take surplus; remote control released to self-use",
      device_state = "default",
      evidence = evidence,
    }
  end
  local verify = v2_readback_setpoint()
  if verify == nil or prev_vendor_w == nil or verify ~= prev_vendor_w then
    return { status = "failed", code = "readback_mismatch",
             message = "setpoint readback " .. tostring(verify) ..
               " does not match written " .. tostring(prev_vendor_w),
             device_state = "unknown" }
  end
  if pending then
    -- Night charge against a sleeping BMS limit: the 0 W hold is
    -- written and verified, the session keeps the inverter awake, and
    -- the real setpoint follows from the refresh path when the limit
    -- wakes. "accepted", not "applied" -- the charge has not happened.
    if charge_wake_since == nil then
      charge_wake_since = host.millis()
    end
    return {
      status = "accepted", code = "charge_pending_bms_wake",
      message = "probing " .. CHARGE_PROBE_W .. " W while the BMS charge limit wakes; full charge follows on refresh",
      device_state = "controlled",
      evidence = { "write_ack", "readback" },
    }
  end
  charge_wake_since = nil
  return {
    status = "applied", code = "ok",
    message = "battery " .. power_w .. " W held as AC setpoint " .. verify .. " W",
    device_state = "controlled",
    evidence = { "write_ack", "readback" },
    applied = { power_w = power_w, vendor_setpoint_w = verify },
  }
end

function driver_default_mode_v2(info)
  rc_target_w = nil
  curtail_cap_w = nil
  prev_vendor_w = nil
  rc_enabled = false
  local wrote, why = checked_write(RC_ENABLE_ADDR, 0)
  if not wrote then
    return { status = "failed", code = "write_failed",
             message = "remote-control disable not written (" ..
               tostring(why) .. "); vendor timeout reverts within " ..
               RC_TIMEOUT_S .. " s",
             device_state = "unknown" }
  end
  local ok, regs = pcall(host.modbus_read, RC_ENABLE_ADDR, 1, "holding")
  if not ok or not regs or regs[1] ~= 0 then
    return { status = "failed", code = "readback_mismatch",
             message = "remote-control enable register did not read back 0",
             device_state = "unknown" }
  end
  return { status = "defaulted", code = "ok",
           message = "remote control released; inverter in native self-use",
           device_state = "default",
           evidence = { "write_ack", "readback" } }
end
