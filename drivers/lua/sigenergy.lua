-- Sigenergy Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP/RTU
-- Reads plant-level data via slave address 247 (FC 0x04 input registers)
-- Control via holding registers (FC 0x06/0x10)
-- Reference: Sigenergy Modbus Protocol V2.5; the battery limits and cell
-- temperature come from V2.9 (2026-05-13)

PROTOCOL = "modbus"

-- Bounded register probe.
-- The host counts every failed host.modbus_read against the poll, even one
-- pcall caught here. A driver that keeps emitting while a register keeps
-- failing is marked offline by the stale-telemetry watchdog, and the site
-- then reports nothing at all. So: three tries, then ask the register again
-- every five minutes rather than on every poll. Three rather than one
-- because a single failure is not proof the register is missing -- the link
-- may just have been slow. Core keeps a poll fresh when the plant refuses one
-- read and others answer, and a register that answers again is back within
-- minutes instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is a plant that is off, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the plant up on the first poll it answers. Up to 1.2.0
-- such a start used up every try and the driver sent zeros until restart.
--
-- Poll reads only. The control path below writes and never reads, so a
-- register the poll gave up on cannot veto a later setpoint.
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
                "Sigenergy: register %d answers again", addr))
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
                    "Sigenergy: register %d did not answer %d times; asking " ..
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
-- A temperature in tenths of a degree, as the register holds it. Compared
-- in tenths so -40.0 and 100.0 stay in on any float width.
local function temp_c_from_tenths(tenths)
    if tenths < -400 or tenths > 1000 then return nil end
    return tenths * 0.1
end

local function plausible_power_w(v)
    if v == nil or v ~= v or v < 0 or v > 100000 then return nil end
    return v
end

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

-- FTW returns an error string from a refused write and never raises.
local function landed(err, addr, val)
    if err == nil or err == "" then return true end
    if not device_refused(err) then link_failed = true end
    host.log("warn", string.format("Sigenergy: write %d=%s failed: %s", addr, tostring(val), tostring(err)))
    return false
end

local function write(addr, val)
    return landed(host.write(addr, val), addr, val)
end

local function write_u32(addr, val)
    val = math.floor(math.abs(val))
    local hi = math.floor(val / 65536)
    local lo = val % 65536
    return landed(host.write_registers(addr, {hi, lo}), addr, val)
end

function driver_init(config)
    host.set_make("Sigenergy")
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power answered.
local function poll_once()
    -- =====================
    -- PV Telemetry
    -- =====================

    -- PV Power: 30035-30036, S32, kW, gain 1000 (raw = watts)
    local pvw_regs = probe_read(30035, 2, "input")
    if pvw_regs then
        local pv_w = math.abs(host.decode_i32_be(pvw_regs[1], pvw_regs[2]))
        host.emit("pv", {
            W = -pv_w,
        })
    end

    -- =====================
    -- Battery Telemetry
    -- =====================
    --
    -- The ESS registers are the only ones here a Sigenergy plant can lack.
    -- Every hybrid model in the range is sold without storage as well as with
    -- it -- a Sigen PV M1-HYA commissioned PV-only is the case this was found
    -- on -- and on such a plant 30014 and 30037 never answer.
    --
    -- Filling the fields with zero there does not report "no battery", it
    -- reports an empty one: a pack sitting at 0% that can absorb charge. The
    -- planner can then dispatch against storage that is not installed, and
    -- driver_command("battery", ...) writes 40032/40034, which a plant with no
    -- ESS does not implement. Zero is also indistinguishable from a real pack
    -- that has just run flat, so nothing downstream can tell the two apart.
    --
    -- So each field is filled only from a register that answered, and the DER
    -- is emitted only when the ESS power did. A plant with storage is
    -- unaffected; a plant without one stops claiming a battery.

    local battery = {}

    -- ESS Power: 30037-30038, S32, kW, gain 1000 (raw = watts)
    -- Sigenergy: >0 charging, <0 discharging → matches our convention
    local bat_regs = probe_read(30037, 2, "input")
    if bat_regs then
        battery.W = host.decode_i32_be(bat_regs[1], bat_regs[2])
    end

    -- ESS SOC: 30014, U16, %, gain 10
    local soc_regs = probe_read(30014, 1, "input")
    if soc_regs then
        battery.SoC_nom_fract = soc_regs[1] / 1000  -- gain 10 → percent, / 100 → fraction
    end

    if bat_regs then
        -- What the battery can do now, read only once the ESS power has
        -- answered above, so a PV-only plant is not asked for limits it has
        -- no battery for. Plant registers from "Sigenergy Modbus Protocol"
        -- V2.9 (2026-05-13), table 5-1, slave 247, FC04:
        --   30047-30048 [ESS] Available max charging power, U32, gain 1000, kW
        --   30049-30050 [ESS] Available max discharging power, same
        --   30286       [ESS] Average cell temperature, S16, gain 10, °C
        -- Gain 1000 on kW makes the raw value watts. Both power registers
        -- say "Count only the running inverters", and Sigenergy keeps the
        -- rated values apart at 30068/30070, so these follow the plant's
        -- state; the document does not say how they follow the BMS (charge
        -- level, temperature). 30286 is new in V2.9, so older firmware may
        -- not answer it; after three misses probe_read asks it only every
        -- five minutes.
        -- Battery cluster max/min temperature (30620/30621) and the
        -- inverter's own temperature (31003) exist only at an inverter's
        -- slave address (1-246), which this plant-address driver does not
        -- read. Plant 30039/30041 are the AC range the running inverters can
        -- feed or absorb, not headroom against the grid, so they are not sent
        -- as available_export_W/available_import_W.
        local lim_regs = probe_read(30047, 4, "input")
        if lim_regs then
            battery.available_charge_W = plausible_power_w(
                host.decode_u32_be(lim_regs[1], lim_regs[2]))
            battery.available_discharge_W = plausible_power_w(
                host.decode_u32_be(lim_regs[3], lim_regs[4]))
        end
        local temp_regs = probe_read(30286, 1, "input")
        if temp_regs then
            battery.temperature_C = temp_c_from_tenths(
                host.decode_i16(temp_regs[1]))
        end

        host.emit("battery", battery)
        if battery.temperature_C ~= nil then
            host.emit_metric("battery_temp_c", battery.temperature_C)
        end
        if battery.available_charge_W ~= nil then
            host.emit_metric("battery_available_charge_w",
                battery.available_charge_W)
        end
        if battery.available_discharge_W ~= nil then
            host.emit_metric("battery_available_discharge_w",
                battery.available_discharge_W)
        end
    end

    -- =====================
    -- Meter Telemetry
    -- =====================

    -- Grid Active Power: 30005-30006, S32, kW, gain 1000 (raw = watts)
    -- Sigenergy: >0 buy from grid (import), <0 sell to grid (export)
    -- Our convention: positive=import → matches directly
    local gw_regs = probe_read(30005, 2, "input")
    local meter_w
    if gw_regs then
        meter_w = host.decode_i32_be(gw_regs[1], gw_regs[2])
    end

    -- Grid per-phase active power: 30052-30057 (3 x S32, kW, gain 1000)
    local gp_regs = probe_read(30052, 6, "input")
    local l1_w, l2_w, l3_w
    if gp_regs then
        l1_w = host.decode_i32_be(gp_regs[1], gp_regs[2])
        l2_w = host.decode_i32_be(gp_regs[3], gp_regs[4])
        l3_w = host.decode_i32_be(gp_regs[5], gp_regs[6])
    end

    if meter_w ~= nil then
        host.emit("meter", {
            W    = meter_w,
            L1_W = l1_w,
            L2_W = l2_w,
            L3_W = l3_w,
        })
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

-- driver_default_mode is what Core believes: true (or nothing) means stood
-- down, false keeps control blocked and Core retrying.
--
-- A stand-down the inverter refuses is written at most once a minute. It is
-- false once FTW has commanded the inverter in this run; before that there is
-- nothing of FTW's to hand back, and it reports held. A stand-down lost on the
-- link is always false and goes out again on the next call: an FTW that
-- stopped earlier may have left the inverter forced. Core spaces its calls out.
local STAND_DOWN_RETRY_MS = 60000
local commanded = false
local stand_down_try_ms = nil

function driver_command(action, power_w, cmd)
    commanded = true
    stand_down_try_ms = nil
    if action == "init" then
        -- Enable Remote EMS
        return write(40029, 1)
    elseif action == "battery" then
        if power_w > 0 then
            -- Command charging (PV first)
            return write(40031, 4) and write_u32(40032, power_w)
        elseif power_w < 0 then
            -- Command discharging (ESS first)
            return write(40031, 6) and write_u32(40034, math.abs(power_w))
        end
        -- Max self-consumption
        return write(40031, 2)
    elseif action == "curtail" then
        -- Limit PV output
        return write_u32(40036, math.abs(power_w))
    elseif action == "curtail_disable" then
        -- Remove PV limit (set to max)
        return write_u32(40036, 4294967294)
    elseif action == "deinit" then
        -- Disable Remote EMS, return to local control
        return write(40029, 0)
    end
    return false
end

function driver_default_mode()
    local now = host.millis()
    if stand_down_try_ms and now - stand_down_try_ms < STAND_DOWN_RETRY_MS then
        return not commanded
    end
    link_failed = false
    local held = write(40029, 0)
    if link_failed then return false end
    stand_down_try_ms = now
    if held then commanded = false end
    return not commanded
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
