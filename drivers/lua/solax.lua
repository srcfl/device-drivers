-- SolaX X1/X3 Hybrid Series Inverter Driver
-- Emits: PV, Battery, Meter
-- Register type: INPUT (FC 0x04)
-- Byte order: Big-Endian for multi-register values
-- Port: 502
-- Community tier (untested)

-- No control code has been written for this inverter yet: driver_command
-- only refuses. It says read_only so FTW and the catalog tell the owner
-- plainly, instead of offering control that cannot work.
DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "solax",
  name         = "SolaX X1/X3 inverter",
  manufacturer = "SolaX",
  version      = "1.2.2",
  protocols    = { "modbus" },
  capabilities = { "pv", "battery", "meter" },
  read_only    = true,
  description  = "SolaX X1 and X3 hybrid and string inverters via Modbus TCP. Read-only: no control code has been written for it yet, so FTW reads it but cannot charge or discharge the battery.",
}

PROTOCOL = "modbus"

-- Reading a register the device does not have costs a failed read on every
-- poll, and the host counts those against the poll whether or not Lua caught
-- the error. Enough of them and the site is marked offline and reports
-- nothing at all, which is worse than reporting one field less. So a
-- register that has missed three times is asked again every five minutes
-- rather than on every poll. Three tries, because one failure proves nothing
-- -- the link may just have been slow. Five minutes, because Core keeps a
-- poll fresh when the inverter refuses one read and others answer, and a
-- register that answers again is back within minutes instead of after a
-- restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is an inverter asleep, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the inverter up on the first poll it answers. Up to 1.2.0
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
                "SolaX: register %d answers again", addr))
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
                    "SolaX: register %d did not answer %d times; asking " ..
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
-- SolaX "Energy Storage Inverter Modbus TCP&RTU Communication protocols"
-- V3.28 (X1/X3 Hybrid G4), input registers:
--   0x0008  Temperature (radiator)   int16, 1 C
--   0x0014  BatVoltage_Charge1       int16, 0.1 V
--   0x0018  TemperatureBat           int16, 1 C
--   0x0024  BMS ChargeMaxCurrent     uint16, 0.1 A, "(real time)"
--   0x0025  BMS DischargeMaxCurrent  uint16, 0.1 A
-- The two currents are what the BMS allows now, a live limit.
-- homeassistant-solax-modbus uses the same addresses and scales for Gen3 to
-- Gen6, except that some X3 Gen5/Gen6 units report 0x0008 in tenths of a
-- degree. This driver has no generation check and follows the G4 map its
-- manifest lists, so on such a unit inverter_temp_c reads ten times high
-- (or is dropped above 100). It is history only; nothing decides on it.
----------------------------------------------------------------------------

-- A temperature outside -40..100 C or a power outside 0..100 kW is a
-- sentinel or a misread, so it is dropped, never clamped.
local function plausible_temp(c)
    if c == nil or c ~= c then return nil end
    if c < -40 or c > 100 then return nil end
    return c
end

local function plausible_power(w)
    if w == nil or w ~= w then return nil end
    if w < 0 or w > 100000 then return nil end
    return w
end

-- Watts the BMS allows now: its current limit times the battery voltage of
-- this poll. Without a fresh voltage there is no figure.
local function limit_w(amps, volts)
    if amps == nil or volts == nil or volts <= 0 then return nil end
    return plausible_power(amps * volts)
end

function driver_init(config)
    host.set_make("SolaX")
end

-- One string's power for the PV total. A string that missed only in this
-- poll gives nil, so the total is left out rather than sent low. A string
-- the inverter has refused three times in polls where other reads answered
-- is one it does not have, and adds nothing.
local function string_w(addr, regs)
    if regs then return regs[3] end
    if (read_failures[addr] or 0) >= GIVE_UP_AFTER then return 0 end
    return nil
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power answered.
local function poll_once()
    -- ---- PV ----

    -- PV1: voltage=0 (U16 × 0.1V), current=1 (U16 × 0.1A), power=2 (U16, W)
    local pv1_regs = probe_read(0, 3, "input")
    local mppt1_v, mppt1_a
    if pv1_regs then
        mppt1_v = pv1_regs[1] * 0.1
        mppt1_a = pv1_regs[2] * 0.1
    end

    -- PV2: voltage=3 (U16 × 0.1V), current=4 (U16 × 0.1A), power=5 (U16, W)
    local pv2_regs = probe_read(3, 3, "input")
    local mppt2_v, mppt2_a
    if pv2_regs then
        mppt2_v = pv2_regs[1] * 0.1
        mppt2_a = pv2_regs[2] * 0.1
    end

    local pv1_w, pv2_w = string_w(0, pv1_regs), string_w(3, pv2_regs)
    local pv_w
    if (pv1_regs or pv2_regs) and pv1_w ~= nil and pv2_w ~= nil then
        pv_w = pv1_w + pv2_w
    end

    -- Grid frequency: 7, U16 × 0.01Hz
    local hz_regs = probe_read(7, 1, "input")
    local hz
    if hz_regs then
        hz = hz_regs[1] * 0.01
    end

    -- Total PV energy: 68-69, U32 BE × 0.1 kWh
    local pvgen_regs = probe_read(68, 2, "input")
    local pv_gen_wh
    if pvgen_regs then
        pv_gen_wh = host.decode_u32_be(pvgen_regs[1], pvgen_regs[2]) * 0.1 * 1000
    end

    -- Emit PV telemetry (W always negative for generation)
    if pv_w ~= nil then
        host.emit("pv", {
            W           = -pv_w,
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            total_generation_Wh = pv_gen_wh,
        })
    end

    -- ---- Battery ----

    -- Battery voltage: 20, U16 × 0.1V
    local bv_regs = probe_read(20, 1, "input")
    local bat_v
    if bv_regs then
        bat_v = bv_regs[1] * 0.1
    end

    -- Battery current: 21, I16 × 0.1A
    local ba_regs = probe_read(21, 1, "input")
    local bat_a
    if ba_regs then
        bat_a = host.decode_i16(ba_regs[1]) * 0.1
    end

    -- Battery power: 22, I16, W (positive=charge, negative=discharge)
    local bw_regs = probe_read(22, 1, "input")
    local bat_w
    if bw_regs then
        bat_w = host.decode_i16(bw_regs[1])
    end

    -- A battery voltage read in this poll. The temperature and the limits
    -- need it: a hybrid without a pack answers zeros, and 0 C or 0 W
    -- would read as a cold battery that may not charge.
    local fresh_v
    if bat_v ~= nil and bat_v > 0 then fresh_v = bat_v end

    -- Battery temperature: 24 (0x0018), I16, whole degrees C. Earlier
    -- releases scaled it by 0.1, so 25 C showed as 2.5 C.
    local btemp_regs = probe_read(24, 1, "input")
    local bat_temp
    if btemp_regs and fresh_v then
        bat_temp = plausible_temp(host.decode_i16(btemp_regs[1]))
    end

    -- Battery SoC: 28, U16, %
    local bsoc_regs = probe_read(28, 1, "input")
    local bat_soc
    if bsoc_regs then
        bat_soc = bsoc_regs[1] / 100  -- percent to fraction
    end

    -- BMS charge / discharge max current: 36-37 (0x0024-0x0025), U16 × 0.1 A.
    local charge_a, discharge_a, charge_w, discharge_w
    local blim_regs = probe_read(36, 2, "input")
    if blim_regs and blim_regs[2] ~= nil then
        charge_a = blim_regs[1] * 0.1
        discharge_a = blim_regs[2] * 0.1
        charge_w = limit_w(charge_a, fresh_v)
        discharge_w = limit_w(discharge_a, fresh_v)
    end

    -- Emit Battery telemetry
    if bat_w ~= nil then
        host.emit("battery", {
            W      = bat_w,
            V      = bat_v,
            A      = bat_a,
            SoC_nom_fract    = bat_soc,
            temperature_C = bat_temp,
            available_charge_W    = charge_w,
            available_discharge_W = discharge_w,
        })
    end
    if bat_temp ~= nil then
        host.emit_metric("battery_temp_c", bat_temp)
    end
    if charge_w ~= nil then
        host.emit_metric("battery_charge_limit_a", charge_a)
        host.emit_metric("battery_available_charge_w", charge_w)
    end
    if discharge_w ~= nil then
        host.emit_metric("battery_discharge_limit_a", discharge_a)
        host.emit_metric("battery_available_discharge_w", discharge_w)
    end

    -- Inverter (radiator) temperature: 8, I16, whole degrees C on G4. X3
    -- Gen5/Gen6 may report tenths here (see above); history only.
    local itemp_regs = probe_read(8, 1, "input")
    if itemp_regs then
        local inv_temp = plausible_temp(host.decode_i16(itemp_regs[1]))
        if inv_temp ~= nil then
            host.emit_metric("inverter_temp_c", inv_temp)
        end
    end

    -- ---- Meter ----

    -- Grid power (meter): 70-71, I32 BE, W (positive=import)
    local mw_regs = probe_read(70, 2, "input")
    local meter_w
    if mw_regs then
        meter_w = host.decode_i32_be(mw_regs[1], mw_regs[2])
    end

    -- Feed-in (export) energy: 72-73, U32 BE × 0.01 kWh
    local exp_regs = probe_read(72, 2, "input")
    local export_wh
    if exp_regs then
        export_wh = host.decode_u32_be(exp_regs[1], exp_regs[2]) * 0.01 * 1000
    end

    -- Consumed (import) energy: 74-75, U32 BE × 0.01 kWh
    local imp_regs = probe_read(74, 2, "input")
    local import_wh
    if imp_regs then
        import_wh = host.decode_u32_be(imp_regs[1], imp_regs[2]) * 0.01 * 1000
    end

    -- Emit Meter telemetry
    if meter_w ~= nil then
        host.emit("meter", {
            W         = meter_w,
            Hz        = hz,
            total_import_Wh = import_wh,
            total_export_Wh = export_wh,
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

function driver_command(action, power_w, cmd)
    host.log("warn", "SolaX control not yet implemented: " .. action)
    return false
end

function driver_default_mode()
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
