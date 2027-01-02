-- victron.lua
-- Victron Energy Venus OS / Cerbo GX Modbus TCP driver
-- Emits: PV, Battery, Meter telemetry (READ-ONLY)

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "victron",
  name         = "Victron Energy GX",
  manufacturer = "Victron Energy",
  version      = "2.4.0",
  protocols    = { "modbus" },
  measurement_version = 1,
  unit_ids     = { 100 },
  capabilities = { "meter", "pv", "battery" },
  read_only    = true,
  description  = "Victron Cerbo GX / Venus GX monitoring via Modbus TCP.",
  setup_hint   = "On the GX device, enable Settings > Integrations > Modbus TCP Server (older Venus OS: Settings > Services).",
  homepage     = "https://www.victronenergy.com",
  authors      = { "FTW contributors" },
  tested_models = { "Cerbo GX", "Venus GX" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 100, -- the GX device's system service, which these registers belong to
  },
}
--
-- Register map: Victron's dbus_modbustcp attributes.csv (the source of the
-- CCGX-Modbus-TCP-register-list.xlsx), service com.victronenergy.system.
--
-- Register conventions:
--   Register type: HOLDING (FC 0x03)
--   Reads from Venus OS / Cerbo GX acting as a Modbus server.
--   Unit ID 100 is the "system" aggregate — pre-summed across all inverters,
--   chargers, and MPPTs wired to the GX. Configure unit_id: 100 in YAML.
--
-- Sign convention (site, after this driver):
--   pv.w      negative = generation (this driver negates at the boundary)
--   battery.w positive = charging, negative = discharging
--   meter.w   positive = import, negative = export
--
-- Victron reports grid power already with import positive / export negative,
-- so meter.w passes through unchanged. PV is reported positive and is negated
-- here. Battery power at register 842 is reported with the same sign as the
-- site convention (positive = charging), so it passes through unchanged.
-- (The legacy hugin driver negated it; that driver was tagged community/
-- untested and the inversion looks like a misread of the register map.)

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- Absent-register guard
----------------------------------------------------------------------------
-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it. So a register this driver can live without must not be
-- read on every poll once the GX has made clear it will not answer —
-- otherwise the poll keeps failing, the stale-telemetry watchdog marks the
-- device offline, and the site reports nothing at all instead of one field
-- less. A GX with no battery service, or with no DC-coupled MPPT, is a
-- normal install and must not cost a failed read every five seconds.
--
-- Three strikes rather than one: a single miss is more often a slow link
-- than a missing register. After that a register is asked again every five
-- minutes rather than never: one refused read in sixty polls is cheap, and
-- a register that answers again is back within minutes instead of after a
-- restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is a GX that is booting, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the GX up on the first poll it answers. Up to 2.2.2 such
-- a start used up every try and the driver sent nothing until restart.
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
                "Victron: register %d answers again", addr))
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
                    "Victron: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

----------------------------------------------------------------------------
-- Discovery (driver_fingerprint, read-only)
----------------------------------------------------------------------------
-- The GX device's system service answers on Unit ID 100. Its serial number, at
-- 800-805, is the network address: 12 small hexadecimal letters and digits.
--
-- These reads do not go through probe_read, which counts misses for
-- driver_poll.
function driver_fingerprint()
    local ok, regs = pcall(host.modbus_read, 800, 6, "holding")
    if not ok or not complete(regs, 6) then return nil end
    local serial = ""
    for i = 1, 6 do
        local hi, lo = math.floor(regs[i] / 256), regs[i] % 256
        serial = serial .. string.char(hi, lo)
    end
    if #serial ~= 12 or serial:find("[^0-9a-f]") then return nil end
    return true, {
        make = "Victron Energy",
        serial = serial,
        confidence = 0.95,
    }
end

function driver_init(config)
    host.set_make("Victron")

    -- Serial number: unit 100, register 800 (product id) + 801 is reserved.
    -- The Venus OS system service doesn't expose a scalar SN at unit 100, so
    -- we leave set_sn for a future per-inverter driver variant. Device
    -- identity falls back to ARP/endpoint resolution — see
    -- docs/device-identity.md.
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

local function poll_once()
    ------------------------------------------------------------------
    -- PV (solar generation)
    ------------------------------------------------------------------

    -- A read that failed is left out, never sent as 0 (docs/WRITING-A-DRIVER.md,
    -- "Never fabricate"). PV is the sum of the parts that answered: a GX with
    -- no DC-coupled MPPT does not answer 850, and one with no AC-coupled PV
    -- inverter does not answer 808. With neither, there is no PV reading.

    -- Solar inverters on the AC side, U16, W per phase L1/L2/L3, by where they
    -- are wired in: 808 on the output of the MultiPlus or Quattro, 811 on the
    -- grid side, 814 on the genset side.
    local pv_ac_w
    for _, addr in ipairs({ 808, 811, 814 }) do
        local regs = probe_read(addr, 3, "holding")
        if regs and regs[3] ~= nil then   -- all three phases answered
            pv_ac_w = (pv_ac_w or 0) + regs[1] + regs[2] + regs[3]
        end
    end

    -- PV DC-coupled MPPT output power: register 850 (U16, W)
    local pvdc_regs = probe_read(850, 1, "holding")
    local pv_dc_w
    if pvdc_regs then
        pv_dc_w = pvdc_regs[1]
    end

    if pv_ac_w ~= nil or pv_dc_w ~= nil then
        local pv_total = (pv_ac_w or 0) + (pv_dc_w or 0)
        -- Site convention: PV generation is negative (power flowing out of the
        -- array into the site).
        host.emit("pv", {
            w = -pv_total,
        })
    end

    ------------------------------------------------------------------
    -- Meter (grid connection point)
    ------------------------------------------------------------------

    -- Grid per-phase power: 820/821/822 (I16, W), import positive (matches site).
    -- NOTE: 823-825 are genset power (not voltage), 826 is active-input source
    -- (not current). Only 820-822 are grid power registers on Venus OS unit 100.
    -- A failed read sends no meter reading: 0 W looks like a site in balance.
    local grid_regs = probe_read(820, 3, "holding")
    if grid_regs and grid_regs[3] ~= nil then
        local l1_w = host.decode_i16(grid_regs[1])
        local l2_w = host.decode_i16(grid_regs[2])
        local l3_w = host.decode_i16(grid_regs[3])

        host.emit("meter", {
            w    = l1_w + l2_w + l3_w,
            l1_w = l1_w,
            l2_w = l2_w,
            l3_w = l3_w,
        })

        -- Diagnostics: long-format TS DB
        host.emit_metric("meter_l1_w", l1_w)
        host.emit_metric("meter_l2_w", l2_w)
        host.emit_metric("meter_l3_w", l3_w)
    end

    ------------------------------------------------------------------
    -- Battery
    ------------------------------------------------------------------

    -- Battery block: 840-843 in one atomic read (com.victronenergy.system).
    --   840 — /Dc/Battery/Voltage (U16, 0.1 V)
    --   841 — /Dc/Battery/Current (I16, 0.1 A) — positive = charging
    --   842 — /Dc/Battery/Power   (I16, W)     — positive = charging (matches site)
    --   843 — /Dc/Battery/Soc     (U16, %)     — convert to 0.0–1.0 fraction
    --
    -- 844 is /Dc/Battery/State (0 idle, 1 charging, 2 discharging), not a
    -- temperature. Earlier versions read it as 0.1 °C and reported a battery
    -- at 0.0, 0.1 or 0.2 °C. The system service has no battery temperature
    -- register (Victron's attributes.csv for dbus_modbustcp).
    --
    -- The BMS's own limits and temperatures (/Info/MaxChargeCurrent 307,
    -- /Info/MaxDischargeCurrent 308, /Dc/0/Temperature 262,
    -- /System/MinCellTemperature 318, /System/MaxCellTemperature 319) live on
    -- the battery service, which the GX serves on its own unit ID. This
    -- driver talks to one unit ID and the host cannot read another one, so it
    -- cannot report them. victron_mqtt reads them.
    --
    -- A read that failed leaves the battery out: zeros would look like an
    -- empty, idle pack.
    local bat_regs = probe_read(840, 4, "holding")
    if bat_regs then
        local bat_v   = bat_regs[1] * 0.1
        local bat_a   = host.decode_i16(bat_regs[2]) * 0.1
        local bat_w   = host.decode_i16(bat_regs[3])
        local bat_soc = bat_regs[4] / 100

        host.emit("battery", {
            w   = bat_w,
            v   = bat_v,
            a   = bat_a,
            soc = bat_soc,
        })
        host.emit_metric("battery_dc_v", bat_v)
        host.emit_metric("battery_dc_a", bat_a)
    end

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
-- Control (read-only driver)
----------------------------------------------------------------------------

-- This driver is READ-ONLY: no battery force-charge, no export curtailment.
-- Victron's ESS module accepts control via /Hub4/DisableCharge, /DisableFeedIn
-- and /AcPowerSetpoint on service com.victronenergy.settings, but those are
-- dbus-first and are not in the default Modbus register map. Extend this
-- driver if/when we validate the write path on a real Cerbo GX.
function driver_command(action, power_w, cmd)
    if action == "init" or action == "deinit" then
        return true
    end
    return false
end

function driver_default_mode()
    -- Nothing to revert — device runs in its own ESS mode autonomously.
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
