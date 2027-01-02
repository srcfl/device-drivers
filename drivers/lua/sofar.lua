-- Sofar Solar HYD Series Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP, ALL HOLDING registers (FC 0x03), Big-Endian word order
--
-- Sofar has two register maps, and an inverter has one of them:
--   G3  HYD 5-20KTL-3PH and HYD 3-6K-EP, registers from 0x0400
--   ES  HYD 3-6K-ES and ME3000SP, registers from 0x0200
-- The driver reads the grid frequency of each and keeps to the map that has
-- one. Up to 2.2.1 it took PV and battery from G3 and the grid from ES, so no
-- inverter gave it all three.
--
-- Sources: homeassistant-solax-modbus (plugin_sofar.py for G3,
-- plugin_sofar_old.py for ES) and evcc (sofarsolar-g3.yaml, sofarsolar.yaml).
--
-- Sign convention (site convention: positive W = INTO the site):
--   pv.w:       always negative (generation)
--   battery.w:  positive = charging, negative = discharging
--   meter.w:    positive = import from grid, negative = export
--
-- Sofar, in both maps:
--   battery power  positive = charge (matches site)
--   grid power     positive = export (the driver turns it)
--   PV power       unsigned magnitude (the driver negates it)
--
-- Read-only driver: no control surface implemented.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "sofar",
  name         = "Sofar hybrid inverter",
  manufacturer = "Sofar Solar",
  version      = "2.3.0",
  protocols    = { "modbus" },
  measurement_version = 1,
  capabilities = { "meter", "pv", "battery" },
  read_only    = true,
  description  = "Sofar Solar HYD-3PH, HYD-EP and HYD-ES hybrid inverters via Modbus TCP.",
  homepage     = "https://www.sofarsolar.com",
  authors      = { "FTW contributors" },
  tested_models = { "HYD-3PH", "HYD-EP", "HYD-ES", "ME3000SP" },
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

-- Block starts. The reference integration reads the G3 grid block in one go,
-- unused registers included.
local G3_GRID    = 0x0484  -- to 0x04A9
local G3_PV      = 0x0584  -- two strings of V, A, W
local G3_PACK1   = 0x0604  -- V, A, W, temperature, SoC
local G3_PACK2   = 0x060B  -- the same for the second battery input
local G3_SOC     = 0x0668  -- all packs together
local G3_ENERGY  = 0x0684  -- to 0x0693
local G3_SINK_C  = 0x041A
local ES_MAIN    = 0x0206  -- to 0x0221
local ES_PV      = 0x0250  -- two strings of V, A, W
local ES_SINK_C  = 0x0239

local family            -- "G3" or "ES", nil until the inverter has shown it
local second_pack = false

-- The value at an address within a block, unsigned or signed.
local function at(regs, start, addr) return regs[addr - start + 1] end
local function signed(regs, start, addr)
    return host.decode_i16(at(regs, start, addr))
end
local function u32(regs, start, addr)
    return host.decode_u32_be(at(regs, start, addr), at(regs, start, addr + 1))
end

local function read_family()
    local regs = probe_read(G3_GRID, 38, "holding")
    if regs and at(regs, G3_GRID, 0x0484) > 0 then
        family = "G3"
        return
    end
    regs = probe_read(ES_MAIN, 28, "holding")
    if regs and at(regs, ES_MAIN, 0x020C) > 0 then family = "ES" end
end

-- Volts and amps of the two strings, for the PV reading and as metrics.
local function strings(pv, regs)
    pv.mppt1_v, pv.mppt1_a = regs[1] * 0.1, regs[2] * 0.01
    pv.mppt2_v, pv.mppt2_a = regs[4] * 0.1, regs[5] * 0.01
    for _, name in ipairs({ "mppt1_v", "mppt1_a", "mppt2_v", "mppt2_a" }) do
        metric("pv_" .. name, pv[name])
    end
end

-- A phase the inverter does not have reads 0 V and is left out.
local function phase(meter, n, volts, watts, amps)
    if volts == 0 then return end
    meter["l" .. n .. "_v"] = volts * 0.1
    meter["l" .. n .. "_w"] = watts
    meter["l" .. n .. "_a"] = amps
    metric("meter_l" .. n .. "_v", volts * 0.1)
    metric("meter_l" .. n .. "_w", watts)
    metric("meter_l" .. n .. "_a", amps)
end

local function emit_battery(battery)
    host.emit("battery", battery)
    metric("battery_dc_v", battery.v)
    metric("battery_dc_a", battery.a)
    metric("battery_temp_c", battery.temp_c)
end

-- A hybrid without a pack answers 0, and 0 C reads as a cold battery.
local function pack_temp(volts, raw)
    if volts == 0 then return nil end
    return plausible_temp(host.decode_i16(raw))
end

local function heat_sink(addr)
    local regs = probe_read(addr, 1, "holding")
    if regs then
        metric("inverter_temp_c", plausible_temp(host.decode_i16(regs[1])))
    end
end

local function poll_g3()
    -- Energy, U32 x 0.1 kWh.
    local energy = probe_read(G3_ENERGY, 16, "holding")
    local function wh(addr)
        return energy and u32(energy, G3_ENERGY, addr) * 100 or nil
    end

    -- PV: V x 0.1, A x 0.01, W x 10 for each string. The hybrids have two.
    local pv_regs = probe_read(G3_PV, 6, "holding")
    if pv_regs then
        local pv = { lifetime_wh = wh(0x0686) }
        pv.w = -(pv_regs[3] + pv_regs[6]) * 10
        strings(pv, pv_regs)
        host.emit("pv", pv)
    end

    -- Battery: V x 0.1, A x 0.01, W x 10, C, %. The larger models take two
    -- packs. Once a second one has shown itself, a poll without it sends no
    -- battery: half the power is a wrong number.
    local one = probe_read(G3_PACK1, 5, "holding")
    local two = probe_read(G3_PACK2, 5, "holding")
    if two and two[1] > 0 then second_pack = true end
    if one and not second_pack then
        emit_battery({
            w      = host.decode_i16(one[3]) * 10,
            v      = one[1] * 0.1,
            a      = host.decode_i16(one[2]) * 0.01,
            temp_c = pack_temp(one[1], one[4]),
            soc    = one[5] / 100,
        })
    elseif one and two then
        local soc = probe_read(G3_SOC, 1, "holding")
        emit_battery({
            w   = (host.decode_i16(one[3]) + host.decode_i16(two[3])) * 10,
            soc = soc and soc[1] / 100 or nil,
        })
    end

    heat_sink(G3_SINK_C)

    -- Grid connection point: W x 10 and A x 0.01 per phase, V x 0.1.
    local grid = probe_read(G3_GRID, 38, "holding")
    if grid then
        local meter = {
            w         = -signed(grid, G3_GRID, 0x0488) * 10,
            hz        = at(grid, G3_GRID, 0x0484) * 0.01,
            import_wh = wh(0x068E),
            export_wh = wh(0x0692),
        }
        for n, volts in ipairs({ 0x048D, 0x0498, 0x04A3 }) do
            phase(meter, n, at(grid, G3_GRID, volts),
                -signed(grid, G3_GRID, volts + 6) * 10,
                at(grid, G3_GRID, volts + 5) * 0.01)
        end
        host.emit("meter", meter)
        metric("grid_hz", meter.hz)
    end
end

local function poll_es()
    local main = probe_read(ES_MAIN, 28, "holding")
    if main then
        -- PV 0x0215 W x 10, lifetime 0x021C kWh.
        local pv = { lifetime_wh = u32(main, ES_MAIN, 0x021C) * 1000 }
        pv.w = -at(main, ES_MAIN, 0x0215) * 10
        -- An ME3000SP has no strings of its own.
        local pv_regs = probe_read(ES_PV, 6, "holding")
        if pv_regs then strings(pv, pv_regs) end
        host.emit("pv", pv)

        -- Battery: W x 10, V x 0.1, A x 0.01, %, C.
        local volts = at(main, ES_MAIN, 0x020E)
        emit_battery({
            w      = signed(main, ES_MAIN, 0x020D) * 10,
            v      = volts * 0.1,
            a      = signed(main, ES_MAIN, 0x020F) * 0.01,
            soc    = at(main, ES_MAIN, 0x0210) / 100,
            temp_c = pack_temp(volts, at(main, ES_MAIN, 0x0211)),
        })

        -- Grid: W x 10, kWh. No phase currents: the sources do not say
        -- whether 0x0207 is the grid's current or the inverter's own.
        local meter = {
            w         = -signed(main, ES_MAIN, 0x0212) * 10,
            hz        = at(main, ES_MAIN, 0x020C) * 0.01,
            import_wh = u32(main, ES_MAIN, 0x0220) * 1000,
            export_wh = u32(main, ES_MAIN, 0x021E) * 1000,
        }
        for n, addr in ipairs({ 0x0206, 0x0208, 0x020A }) do
            phase(meter, n, at(main, ES_MAIN, addr))
        end
        host.emit("meter", meter)
        metric("grid_hz", meter.hz)
    end
    heat_sink(ES_SINK_C)
end

local function poll_once()
    if family == nil then
        read_family()
        if family == nil then return 5000 end
        host.log("info", "Sofar: register map " .. family)
    end
    if family == "G3" then poll_g3() else poll_es() end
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
    family, second_pack = nil, false
end
