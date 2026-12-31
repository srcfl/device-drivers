-- Solinteg Hybrid Inverter Driver
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP/RTU (all registers via FC 0x03 holding)
-- Byte order: Big-Endian
-- Covers: Gen1 (MHT/MHS) and Gen2 (M2HT/M2HS) series
-- Register reference: Solinteg Hybrid Inverter Modbus Register Table V00.22

PROTOCOL = "modbus"

local MODE_GENERAL  = 257   -- 0x0101: General Mode (self-consumption)
local MODE_EMS_BATT = 771   -- 0x0303: EMS Battery Control Mode

-- Solinteg control convention (from EMS examples):
--   Pbat negative = charge, positive = discharge
--   Pinv positive = export, negative = import
-- Our convention:
--   Battery W: positive = charge, negative = discharge
--   Meter W:   positive = import, negative = export

-- Bounded register probe.
-- The host counts every failed host.modbus_read against the poll, even one
-- pcall caught here. A driver that keeps emitting while a register keeps
-- failing is marked offline by the stale-telemetry watchdog, and the site
-- then reports nothing at all. So: three tries, then ask the register again
-- every five minutes rather than on every poll. Three rather than one
-- because a single failure is not proof the register is missing -- the link
-- may just have been slow. Core keeps a poll fresh when the inverter refuses
-- one read and others answer, and a register that answers again is back
-- within minutes instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is an inverter asleep, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the inverter up on the first poll it answers. Up to 1.2.0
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
                "Solinteg: register %d answers again", addr))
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
                    "Solinteg: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

-- What the battery can do now (docs/WRITING-A-DRIVER.md)
--
-- The 33000 block is the BMS's. M-TEC's Energy Butler RTU protocol (a
-- rebadged Solinteg) gives 33003 battery temperature, 0.1 C; croedel/MTECmqtt and
-- homeassistant-solax-modbus add 33009 max and 33011 min cell temperature,
-- U16, 0.1 C. 11032 is the inverter's first temperature sensor, I16, 0.1 C.
-- homeassistant-solax-modbus also lists charge and discharge limits at
-- 33021/33023, with a note that they may be at 32005/32006 instead. That is
-- too unsure to report as a live limit, so this driver sends no available_*
-- figures until Solinteg's own table confirms one address.
--
-- A temperature outside -40..100 C is a sentinel or a misread, so it is
-- dropped, never clamped.
local function plausible_temp(c)
    if c == nil or c ~= c then return nil end
    if c < -40 or c > 100 then return nil end
    return c
end

-- Convert signed int16 to uint16 for modbus write
local function to_u16(val)
    val = math.floor(val)
    if val < 0 then
        return val + 65536
    end
    return val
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
local function write(addr, val)
    local err = host.write(addr, val)
    if err == nil or err == "" then return true end
    if not device_refused(err) then link_failed = true end
    host.log("warn", string.format("Solinteg: write %d=%d failed: %s", addr, val, tostring(err)))
    return false
end

function driver_init(config)
    host.set_make("Solinteg")
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV, battery and meter go out only when their power answered.
local function poll_once()
    -- =====================
    -- PV Telemetry
    -- =====================

    -- Total PV Input Power: 11028-11029, U32, kW, gain 1000 (raw = watts)
    local pvw_regs = probe_read(11028, 2, "holding")
    local pv_w
    if pvw_regs then
        pv_w = host.decode_u32_be(pvw_regs[1], pvw_regs[2])
    end

    -- PV1+PV2 Voltage/Current: 11038-11041, U16, gain 10
    local pv_regs = probe_read(11038, 4, "holding")
    local mppt1_v, mppt1_a, mppt2_v, mppt2_a
    if pv_regs then
        mppt1_v = pv_regs[1] * 0.1
        mppt1_a = pv_regs[2] * 0.1
        mppt2_v = pv_regs[3] * 0.1
        mppt2_a = pv_regs[4] * 0.1
    end

    -- Module temperature: 11032, I16, C, gain 10
    local temp_regs = probe_read(11032, 1, "holding")
    local inv_temp
    if temp_regs then
        inv_temp = plausible_temp(host.decode_i16(temp_regs[1]) * 0.1)
    end

    -- Total PV Generation: 31112-31113, U32, kWh, gain 10
    local pvgen_regs = probe_read(31112, 2, "holding")
    local pv_gen_wh
    if pvgen_regs then
        pv_gen_wh = host.decode_u32_be(pvgen_regs[1], pvgen_regs[2]) * 100
    end

    if pv_w ~= nil then
        host.emit("pv", {
            W           = -pv_w,
            mppt1_v     = mppt1_v,
            mppt1_a     = mppt1_a,
            mppt2_v     = mppt2_v,
            mppt2_a     = mppt2_a,
            total_generation_Wh = pv_gen_wh,
            temperature_C      = inv_temp,
        })
    end
    if inv_temp ~= nil then
        host.emit_metric("inverter_temp_c", inv_temp)
    end

    -- =====================
    -- Battery Telemetry
    -- =====================

    -- 30254: Battery_V (U16, V, gain 10)
    -- 30255: Battery_I (I16, A, gain 10)
    -- 30256: Battery_Mode (U16: 0=discharge, 1=charge)
    -- 30257: (padding)
    -- 30258-30259: Battery_P (I32, kW, gain 1000 = raw watts)
    local bat_regs = probe_read(30254, 6, "holding")
    local bat_v, bat_a, bat_mode, bat_w
    if bat_regs then
        bat_v    = bat_regs[1] * 0.1
        bat_a    = host.decode_i16(bat_regs[2]) * 0.1
        bat_mode = bat_regs[3]
        bat_w    = math.abs(host.decode_i32_be(bat_regs[5], bat_regs[6]))
    end

    -- Enforce our sign convention using Battery_Mode
    -- positive = charging, negative = discharging. Power and mode come from
    -- the same read, so both are known or neither is.
    if bat_mode == 0 then
        bat_w = -bat_w
    end

    -- SOC: 33000, U16, %, gain 100 (raw 9500 = 95.00%)
    local soc_regs = probe_read(33000, 1, "holding")
    local bat_soc
    if soc_regs then
        bat_soc = soc_regs[1] / 10000  -- percent to fraction
    end

    -- BMS Pack Temperature: 33003, I16, C, gain 10. Only with a battery
    -- voltage in this poll: a hybrid without a pack answers 0, and 0 C
    -- reads as a cold battery.
    local has_voltage = bat_regs ~= nil and bat_v > 0
    local btemp_regs = probe_read(33003, 1, "holding")
    local bat_temp
    if btemp_regs and has_voltage then
        bat_temp = plausible_temp(host.decode_i16(btemp_regs[1]) * 0.1)
    end

    -- Battery charge energy: 31108-31109, U32, kWh, gain 10
    local bchg_regs = probe_read(31108, 2, "holding")
    local bat_charge_wh
    if bchg_regs then
        bat_charge_wh = host.decode_u32_be(bchg_regs[1], bchg_regs[2]) * 100
    end

    -- Battery discharge energy: 31110-31111, U32, kWh, gain 10
    local bdis_regs = probe_read(31110, 2, "holding")
    local bat_discharge_wh
    if bdis_regs then
        bat_discharge_wh = host.decode_u32_be(bdis_regs[1], bdis_regs[2]) * 100
    end

    if bat_w ~= nil then
        host.emit("battery", {
            W            = bat_w,
            V            = bat_v,
            A            = bat_a,
            SoC_nom_fract          = bat_soc,
            temperature_C       = bat_temp,
            total_charge_Wh    = bat_charge_wh,
            total_discharge_Wh = bat_discharge_wh,
        })
    end
    if bat_temp ~= nil then
        host.emit_metric("battery_temp_c", bat_temp)
    end

    -- Max / min cell temperature: 33009 and 33011, U16, C, gain 10.
    if has_voltage then
        local cell_regs = probe_read(33009, 3, "holding")
        if cell_regs then
            local cell_max = plausible_temp(cell_regs[1] * 0.1)
            local cell_min = plausible_temp(cell_regs[3] * 0.1)
            if cell_max ~= nil then
                host.emit_metric("battery_cell_temp_max_c", cell_max)
            end
            if cell_min ~= nil then
                host.emit_metric("battery_cell_temp_min_c", cell_min)
            end
        end
    end

    -- =====================
    -- Meter Telemetry
    -- =====================

    -- Phase currents: 10983-10985, U16, A, gain 10
    local mc_regs = probe_read(10983, 3, "holding")
    local l1_a, l2_a, l3_a
    if mc_regs then
        l1_a = mc_regs[1] * 0.1
        l2_a = mc_regs[2] * 0.1
        l3_a = mc_regs[3] * 0.1
    end

    -- Per-phase + total active power: 10994-11001 (I32 pairs, kW, gain 1000 = raw W)
    local mp_regs = probe_read(10994, 8, "holding")
    local l1_w, l2_w, l3_w, meter_w
    if mp_regs then
        l1_w    = host.decode_i32_be(mp_regs[1], mp_regs[2])
        l2_w    = host.decode_i32_be(mp_regs[3], mp_regs[4])
        l3_w    = host.decode_i32_be(mp_regs[5], mp_regs[6])
        meter_w = host.decode_i32_be(mp_regs[7], mp_regs[8])
    end

    -- AC side voltages + frequency: 11009-11015
    -- Phase A V, A I, Phase B V, B I, Phase C V, C I, Freq
    local mv_regs = probe_read(11009, 7, "holding")
    local l1_v, l2_v, l3_v, hz
    if mv_regs then
        l1_v = mv_regs[1] * 0.1   -- U16, V, gain 10
        l2_v = mv_regs[3] * 0.1
        l3_v = mv_regs[5] * 0.1
        hz   = mv_regs[7] * 0.01  -- U16, Hz, gain 100
    end

    -- Grid energy: 11002-11005
    -- 11002-11003: Export/injection energy, U32, kWh, gain 100
    -- 11004-11005: Import/purchasing energy, U32, kWh, gain 100
    local me_regs = probe_read(11002, 4, "holding")
    local export_wh, import_wh
    if me_regs then
        export_wh = host.decode_u32_be(me_regs[1], me_regs[2]) * 10
        import_wh = host.decode_u32_be(me_regs[3], me_regs[4]) * 10
    end

    -- Solinteg Pmeter: positive=export, negative=import
    -- Our convention: positive=import, negative=export. The phase powers come
    -- from the same read as the total, so they are known whenever it is.
    if meter_w ~= nil then
        host.emit("meter", {
            W         = -meter_w,
            L1_W      = -l1_w,
            L2_W      = -l2_w,
            L3_W      = -l3_w,
            L1_V      = l1_v,
            L2_V      = l2_v,
            L3_V      = l3_v,
            L1_A      = l1_a,
            L2_A      = l2_a,
            L3_A      = l3_a,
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

local function claim()
    commanded = true
    stand_down_try_ms = nil
end

-- True from the write that turns EMS battery control on until the next
-- hand-back.
local remote_on = false
local told_no_solar_limit = false
-- The working mode the owner had before FTW's first order.
local owner_mode

local function working_mode()
    local ok, regs, err = pcall(host.modbus_read, 50000, 1, "holding")
    if ok and complete(regs, 1) then return regs[1] end
    if not device_refused(err) then link_failed = true end
    return nil
end

-- Back to the owner's mode, or to general mode when FTW never saw it. In an
-- inverter FTW has not ordered in this run, the mode is only changed if an
-- earlier run left it under EMS battery control.
local function hand_back()
    remote_on = false
    if not commanded then
        local mode = working_mode()
        if link_failed then return false end
        if mode and mode ~= MODE_EMS_BATT then return true end
    end
    if not write(50000, owner_mode or MODE_GENERAL) then return false end
    commanded = false
    return true
end

-- Turn EMS battery control on, unless it is on already. The inverter follows
-- 50207 only in that mode and keeps its last value, so it goes to 0 first: an
-- old target must not run until the new one lands. The new target goes after
-- the mode, because an owner saw one written before it be read back but not
-- acted on (github.com/henrikekblad/spotnav-home-assistant, battery/commands.py).
local function take_control()
    claim()
    if not remote_on then
        -- 0x01xx and 0x02xx are the owner's modes, 0x03xx the remote ones.
        local mode = working_mode()
        if mode and mode >= 0x0100 and mode < 0x0300 then owner_mode = mode end
        remote_on = write(50207, 0) and write(50000, MODE_EMS_BATT)
    end
    return remote_on
end

function driver_command(action, power_w, cmd)
    if action == "init" then
        return take_control()
    elseif action == "battery" then
        if not take_control() then return false end
        -- Solinteg 50207: negative=charge, positive=discharge
        -- Our power_w: positive=charge, negative=discharge
        -- Register unit: kW * 100 = W / 10
        local reg_val = to_u16(math.floor(-power_w / 10))
        return write(50207, reg_val) and write(50210, 0)  -- PV priority
    elseif action == "curtail" then
        -- The public register maps have an export limit (25100, 25103) and no
        -- limit on solar power. Up to 1.2.2 this charged the battery instead.
        if not told_no_solar_limit then
            told_no_solar_limit = true
            host.log("warn", "Solinteg: solar limit refused, the driver knows no " ..
                "register that limits solar power")
        end
        return false
    elseif action == "curtail_disable" then
        return true  -- FTW never limits solar here, so there is nothing to lift
    elseif action == "deinit" then
        claim()
        return hand_back()
    end
    return false
end

function driver_default_mode()
    local now = host.millis()
    if stand_down_try_ms and now - stand_down_try_ms < STAND_DOWN_RETRY_MS then
        return not commanded
    end
    link_failed = false
    hand_back()
    if link_failed then return false end
    stand_down_try_ms = now
    return not commanded
end

-- FTW Core stands the driver down before this, so there is normally nothing
-- left to write.
function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
    return not commanded or hand_back()
end
