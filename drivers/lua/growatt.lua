-- Growatt Hybrid Inverter Driver
-- Emits: PV, Battery, Meter (READ-ONLY)
-- Protocol: Modbus TCP, INPUT registers (FC 0x04), Big-Endian word order
--
-- Ported from sourceful-hugin/device-support/drivers/lua/growatt.lua
-- for FTW Lua host v2.1.
--
-- Sign convention (site convention — positive W = INTO the site):
--   pv.w:       always negative (generation)
--   battery.w:  positive = charging, negative = discharging
--   meter.w:    positive = import from grid, negative = export
--
-- Growatt reports separate charge / discharge power registers; we
-- combine them into a signed site-convention value at the boundary.
-- Grid power is two registers as well, import and export, and neither is
-- negative: import minus export is the signed value.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "growatt",
  name         = "Growatt hybrid inverter",
  manufacturer = "Growatt",
  version      = "2.3.0",
  protocols    = { "modbus" },
  measurement_version = 1,
  capabilities = { "meter", "pv", "battery" },
  read_only    = true,
  description  = "Growatt SPH / MOD hybrid inverters via Modbus TCP.",
  homepage     = "https://www.growatt.com",
  authors      = { "FTW contributors" },
  tested_models = { "SPH", "MOD" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

----------------------------------------------------------------------------
-- Absent registers
----------------------------------------------------------------------------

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
                "Growatt: register %d answers again", addr))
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
                    "Growatt: register %d did not answer %d times; asking " ..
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
-- Growatt Modbus RTU Protocol II V1.39, input registers (the SPH addresses
-- match homeassistant-solax-modbus and Growatt-Local-Modbus):
--   93    Temp1, inverter temperature          0.1 C (all families)
--   1040  battery temperature                  0.1 C (SPA/SPH)
--   1114  uwMaxTemprCell_10T, max cell temp    0.1 C (SPA/SPH BMS block)
--   1115  uwMinTemprCell_10T, min cell temp    0.1 C
-- The BMS block has one BMS_MaxCurr (1090) for charge and discharge
-- together, and the protocol gives it no unit, so this driver reports no
-- available_* figures.
----------------------------------------------------------------------------

-- A temperature outside -40..100 C is a sentinel or a misread, so it is
-- dropped, never clamped.
local function plausible_temp(c)
    if c == nil or c ~= c then return nil end
    if c < -40 or c > 100 then return nil end
    return c
end

-- A read that answered with every register asked for, or nil. A shorter
-- reply would leave a missing word for the decoders to misread.
local function read_input(addr, count)
    local regs = probe_read(addr, count, "input")
    if regs and regs[count] ~= nil then return regs end
    return nil
end

----------------------------------------------------------------------------
-- Initialization
----------------------------------------------------------------------------

function driver_init(config)
    host.set_make("Growatt")
    host.log("info", "Growatt: driver_init")
end

----------------------------------------------------------------------------
-- Telemetry polling
----------------------------------------------------------------------------

local function poll_once()
    -- A read that failed is left out, never sent as 0 (docs/WRITING-A-DRIVER.md,
    -- "Never fabricate"): 0 W looks like a site in balance, 0 % SoC like an
    -- empty pack. Each field comes only from a read that answered with every
    -- register asked for, and PV and meter go out only with their power.

    -- ---- PV ----

    local pv = {}

    -- PV total power: 1-2, U32 BE × 0.1 W
    local pvw_regs = read_input(1, 2)
    if pvw_regs then
        pv.w = -host.decode_u32_be(pvw_regs[1], pvw_regs[2]) * 0.1   -- generation is negative
    end

    -- PV1 V/A: 3-4, U16 × 0.1 V, U16 × 0.1 A
    local m1_regs = read_input(3, 2)
    if m1_regs then
        pv.mppt1_v = m1_regs[1] * 0.1
        pv.mppt1_a = m1_regs[2] * 0.1
    end

    -- PV2 V/A: 7-8, U16 × 0.1 V, U16 × 0.1 A
    local m2_regs = read_input(7, 2)
    if m2_regs then
        pv.mppt2_v = m2_regs[1] * 0.1
        pv.mppt2_a = m2_regs[2] * 0.1
    end

    -- Grid frequency: 37, U16 × 0.01 Hz
    local hz_regs = read_input(37, 1)
    local hz
    if hz_regs then
        hz = hz_regs[1] * 0.01
        host.emit_metric("grid_hz", hz)
    end

    -- Total PV lifetime energy: 91-92, U32 BE × 0.1 kWh → × 1000 for Wh
    local pvgen_regs = read_input(91, 2)
    if pvgen_regs then
        pv.lifetime_wh = host.decode_u32_be(pvgen_regs[1], pvgen_regs[2]) * 0.1 * 1000
    end

    if pv.w ~= nil then host.emit("pv", pv) end
    for _, name in ipairs({ "mppt1_v", "mppt1_a", "mppt2_v", "mppt2_a" }) do
        if pv[name] ~= nil then host.emit_metric("pv_" .. name, pv[name]) end
    end

    -- ---- Battery ----

    -- Growatt Modbus RTU Protocol II V1.39 puts discharge first:
    --   1009-1010  Pdischarge1  discharge power, U32 BE × 0.1 W
    --   1011-1012  Pcharge1     charge power,    U32 BE × 0.1 W
    -- Growatt-Local-Modbus maps them the same way. Up to 2.2.0 this driver
    -- read them the other way round and showed charging as discharging
    -- (srcfl/device-drivers#263).
    local bdisw_regs = read_input(1009, 2)
    local bat_discharge_w
    if bdisw_regs then
        bat_discharge_w = host.decode_u32_be(bdisw_regs[1], bdisw_regs[2]) * 0.1
    end

    local bchgw_regs = read_input(1011, 2)
    local bat_charge_w
    if bchgw_regs then
        bat_charge_w = host.decode_u32_be(bchgw_regs[1], bchgw_regs[2]) * 0.1
    end

    -- Battery voltage: 1013, U16 × 0.1 V
    local bv_regs = read_input(1013, 1)
    local bat_v
    if bv_regs then bat_v = bv_regs[1] * 0.1 end

    -- Battery SoC: 1014, U16, percent → 0-1 fraction
    local bsoc_regs = read_input(1014, 1)
    local bat_soc
    if bsoc_regs then bat_soc = bsoc_regs[1] / 100 end

    -- Battery temperature: 1040, U16 × 0.1 °C
    local btemp_regs = read_input(1040, 1)
    local bat_temp
    if btemp_regs then
        bat_temp = plausible_temp(btemp_regs[1] * 0.1)
    end

    -- A PV-only Growatt (no battery connected) still answers the battery
    -- registers with 0, which made FTW render a phantom "Battery" node on
    -- Overview even though no battery exists. A real battery reports a
    -- terminal voltage and/or SoC above 0 even at rest, so treat all-zero
    -- battery readings as "no battery present" and skip the emit.
    --   see srcfl/ftw#1669
    -- Only a read that answered can show a battery (docs/WRITING-A-DRIVER.md,
    -- "A hybrid inverter may have no battery").
    local function above_zero(v) return v ~= nil and v > 0 end
    local has_battery = above_zero(bat_v) or above_zero(bat_soc)
        or above_zero(bat_charge_w) or above_zero(bat_discharge_w)
    if has_battery then
        local battery = { v = bat_v, soc = bat_soc, temp_c = bat_temp }
        -- Net power needs both registers: either alone is not the net.
        -- Positive = charging, negative = discharging (site convention).
        if bat_charge_w ~= nil and bat_discharge_w ~= nil then
            battery.w = bat_charge_w - bat_discharge_w
        end
        host.emit("battery", battery)
        if bat_v ~= nil then
            host.emit_metric("battery_dc_v", bat_v)
        end
        if bat_temp ~= nil then
            host.emit_metric("battery_temp_c", bat_temp)
        end

        -- Max / min cell temperature from the BMS: 1114-1115, U16 × 0.1 °C.
        local cell_regs = read_input(1114, 2)
        if cell_regs then
            local cell_max = plausible_temp(cell_regs[1] * 0.1)
            local cell_min = plausible_temp(cell_regs[2] * 0.1)
            if cell_max ~= nil then
                host.emit_metric("battery_cell_temp_max_c", cell_max)
            end
            if cell_min ~= nil then
                host.emit_metric("battery_cell_temp_min_c", cell_min)
            end
        end
    end

    -- Inverter temperature: 93, U16 × 0.1 °C
    local itemp_regs = read_input(93, 1)
    if itemp_regs then
        local inv_temp = plausible_temp(itemp_regs[1] * 0.1)
        if inv_temp ~= nil then
            host.emit_metric("inverter_temp_c", inv_temp)
        end
    end

    -- ---- Meter ----

    local meter = { hz = hz }

    -- Grid power, 1015-1030, U32 BE x 0.1 W, none of them signed:
    --   1015 / 1017 / 1019 / 1021  "Pac to user", import: L1, L2, L3, total
    --   1023 / 1025 / 1027 / 1029  "Pac to grid", export: L1, L2, L3, total
    -- One read, so that import and export are from the same moment.
    local grid_regs = read_input(1015, 16)
    if grid_regs then
        local function net_w(at)
            return (host.decode_u32_be(grid_regs[at], grid_regs[at + 1])
                - host.decode_u32_be(grid_regs[at + 8], grid_regs[at + 9])) * 0.1
        end
        meter.w = net_w(7)
        -- A single-phase inverter leaves the phases at 0, and some three-phase
        -- ones fill only the total. Then the phases say nothing.
        local l1_w, l2_w, l3_w = net_w(1), net_w(3), net_w(5)
        if math.abs(l1_w + l2_w + l3_w - meter.w) <= 50
            and (l1_w ~= 0 or l2_w ~= 0 or l3_w ~= 0) then
            meter.l1_w, meter.l2_w, meter.l3_w = l1_w, l2_w, l3_w
        end
    end

    -- Per-phase voltages: L1=38, L2=42, L3=46, U16 x 0.1 V. An SPH-TL3 answers
    -- the voltage between two phases here, about 400 V; that is left out.
    -- 39, 43 and 47 are the inverter's own output current, not the grid's, and
    -- FTW guards the main fuse with the grid's.
    for phase, addr in ipairs({ 38, 42, 46 }) do
        local v_regs = read_input(addr, 1)
        if v_regs and v_regs[1] < 3000 then
            meter["l" .. phase .. "_v"] = v_regs[1] * 0.1
        end
    end

    -- Total import energy: 1046-1047, U32 BE x 0.1 kWh
    local imp_regs = read_input(1046, 2)
    if imp_regs then
        meter.import_wh = host.decode_u32_be(imp_regs[1], imp_regs[2]) * 100
    end

    -- Total export energy: 1050-1051, U32 BE x 0.1 kWh
    local exp_regs = read_input(1050, 2)
    if exp_regs then
        meter.export_wh = host.decode_u32_be(exp_regs[1], exp_regs[2]) * 100
    end

    if meter.w ~= nil then host.emit("meter", meter) end
    for phase = 1, 3 do
        for _, unit in ipairs({ "v", "w" }) do
            local name = "l" .. phase .. "_" .. unit
            if meter[name] ~= nil then host.emit_metric("meter_" .. name, meter[name]) end
        end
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
-- Control (read-only driver — no battery control implemented)
----------------------------------------------------------------------------

-- Read-only driver: control is not implemented. Returning false lets the
-- control loop register the no-op without flooding the log — the EMS
-- sends a battery dispatch every tick even when power_w = 0.
function driver_command(action, power_w, cmd)
    return false
end

function driver_default_mode()
    -- Read-only driver: device manages itself autonomously.
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
