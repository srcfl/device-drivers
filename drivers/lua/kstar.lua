-- KSTAR KSE Series Inverter Driver
-- Emits: PV, Battery, Meter
-- Register type: INPUT (FC 0x04)
-- Port: 502
-- Community tier (untested)
--
-- Register map: KSTAR "Hybrid Inverter MODBUS RS485 Communication Protocol"
-- V2.9.1 (2024-07-21, document SFT-KSE-001), table 3.1 "Inverter basic
-- information", read-only input registers from 3000. Its model table
-- (3.1.5) covers the KSE single-phase models, the BluE-S 3680D/5000D/6000D
-- (and M1) and the E8KT/E10KT/E12KT three-phase models. Signs, which the
-- vendor does not state, are taken from davidrapan/ha-solarman
-- kstar_hybrid.yaml; addresses and scales agree with it and with
-- StephanJoubert/home_assistant_solarman kstar_hybrid.yaml (written from
-- V2.5). No code was copied.

-- No control code has been written for this inverter yet: driver_command
-- only refuses. It says read_only so FTW and the catalog tell the owner
-- plainly, instead of offering control that cannot work.
DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "kstar",
  name         = "KSTAR inverter",
  manufacturer = "KSTAR",
  version      = "1.3.2",
  protocols    = { "modbus" },
  capabilities = { "pv", "battery", "meter" },
  read_only    = true,
  description  = "KSTAR KSE and BluE-S series inverters via Modbus TCP. Read-only: no control code has been written for it yet, so FTW reads it but cannot charge or discharge the battery.",
}

PROTOCOL = "modbus"

-- Reading a register the device does not have costs a failed read on every
-- poll, and the host counts those against the poll whether or not Lua caught
-- the error. Enough of them and the site is marked offline and reports
-- nothing at all, which is worse than reporting one field less. Three tries
-- absorb a transient blip; after that a register is asked again every five
-- minutes rather than never. Core keeps a poll fresh when the inverter
-- refuses one read and others answer, so one refused read in sixty polls is
-- cheap, and a register that answers again is back within minutes instead
-- of after a restart.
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
                "KSTAR: register %d answers again", addr))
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
                    "KSTAR: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

local function plausible_temp(c)
    if c < -40 or c > 100 then return nil end
    return c
end

-- Inverter model, input 3045, KSTAR table 3.1.5. Only the codes the table
-- names are used; the rest are marked "reserve", and a reserved code gets no
-- meter rather than a guess. The S and T phase meter registers (3101-3108)
-- are "only for three phase model". The model does not change, so it is read
-- until it answers once, and only in a poll where PV or the battery block has
-- answered. Up to 1.3.0 an inverter asleep at start-up used up the model
-- read's three tries, and the meter was never read for the session.
local MODEL_PHASES = {
    [0]  = "single",  -- KSE-2K-048S
    [1]  = "single",  -- KSE-3K-048S
    [2]  = "single",  -- KSE-3.6K-048S
    [3]  = "single",  -- KSE-4.6K-048S
    [4]  = "single",  -- KSE-5K-048S
    [5]  = "single",  -- KSE-3.6K-048
    [6]  = "single",  -- KSE-4.6K-048
    [7]  = "single",  -- KSE-5K-048
    [8]  = "single",  -- KSE-6K-048
    [9]  = "single",  -- BluE-S 3680D
    [11] = "single",  -- BluE-S 5000D
    [12] = "single",  -- BluE-S 6000D
    [14] = "single",  -- KSE-3K-048S M1
    [15] = "single",  -- BluE-S 3680D M1
    [17] = "single",  -- BluE-S 5000D M1
    [18] = "single",  -- BluE-S 6000D M1
    [32] = "three",   -- E10KT
    [33] = "three",   -- E8KT
    [34] = "three",   -- E12KT
}

-- nil until known; "single", "three", or "unknown" for a code the table
-- does not name.
local phases = nil

local function detect_phases()
    if phases ~= nil or not poll_answered then return phases end
    local regs = probe_read(3045, 1, "input")
    if not regs then return nil end
    phases = MODEL_PHASES[regs[1]] or "unknown"
    if phases == "unknown" then
        host.log("warn", string.format(
            "KSTAR: inverter model code %d is not named in KSTAR's model " ..
            "table; grid meter left out", regs[1]))
    end
    return phases
end

function driver_init(config)
    host.set_make("KSTAR")
end

-- A stream goes out only when its read answered; nothing is sent as zero.
local function poll_once()
    -- ---- PV ----
    --
    -- 3000-3025 in one read:
    --   3000 PV1 input voltage   U16 x 0.1 V
    --   3012 PV1 input current   S16 x 0.01 A
    --   3024 PV1 input power     S16, 1 W
    --   3025 PV2 input power     S16, 1 W
    local pv_regs = probe_read(3000, 26, "input")
    if pv_regs then
        local pv_w = host.decode_i16(pv_regs[25]) + host.decode_i16(pv_regs[26])
        host.emit("pv", {
            W       = -pv_w,  -- generation is negative (site convention)
            mppt1_v = pv_regs[1] * 0.1,
            mppt1_a = host.decode_i16(pv_regs[13]) * 0.01,
        })
    end

    -- ---- Battery ----
    --
    -- 3055-3067 in one read:
    --   3055 inverter radiator temperature   S16 x 0.1 C
    --   3063 battery voltage                 U16 x 0.01 V
    --   3065 battery charge/discharge power  S16, 1 W
    --   3066 battery SOC                     U16 x 0.1 %
    --   3067 battery temperature             S16 x 0.1 C
    -- 3056 is the battery converter's heatsink, not the battery, and is not
    -- used. KSTAR does not give the sign of 3065. ha-solarman's KSTAR
    -- profile counts it as power into the DC bus (its "Power losses" sensor
    -- is PV + battery - inverter output), so positive is discharging, and
    -- the driver negates it (site convention: charging is positive).
    --
    -- 3070/3071 BAT_CHG_LIMIT_CURR / BAT_DISCHG_LIMIT_CURR (1 A) are not
    -- sent as available power: the map does not say whether they come from
    -- the BMS or move with it. 3078/3079 are percent settings.
    --
    -- Voltage and SoC both 0 means no pack is connected, not an empty one
    -- (docs/WRITING-A-DRIVER.md, "A hybrid inverter may have no battery"):
    -- the battery stream and the battery temperature are left out. The
    -- inverter temperature in the same read still goes out.
    local bat_regs = probe_read(3055, 13, "input")
    if bat_regs then
        local inverter_c = plausible_temp(host.decode_i16(bat_regs[1]) * 0.1)  -- 3055
        if inverter_c ~= nil then
            host.emit_metric("inverter_temp_c", inverter_c)
        end
        if bat_regs[9] == 0 and bat_regs[12] == 0 then  -- 3063, 3066
            bat_regs = nil
        end
    end
    if bat_regs then
        local battery = {
            W = -host.decode_i16(bat_regs[11]),   -- 3065
            V = bat_regs[9] * 0.01,               -- 3063
        }
        local soc_raw = bat_regs[12]              -- 3066
        if soc_raw <= 1000 then
            battery.SoC_nom_fract = soc_raw / 1000
        end
        local bat_temp_c = plausible_temp(host.decode_i16(bat_regs[13]) * 0.1)  -- 3067
        battery.temperature_C = bat_temp_c
        host.emit("battery", battery)
        if bat_temp_c ~= nil then
            host.emit_metric("battery_temp_c", bat_temp_c)
        end
    end

    -- ---- Meter ----
    --
    -- 3097-3108, four registers per phase (R, S, T):
    --   3097 grid voltage    U16 x 0.1 V
    --   3098 grid frequency  U16 x 0.01 Hz
    --   3099 meter current   S16 x 0.001 A
    --   3100 meter power     S16, 1 W
    -- KSTAR does not give the sign of the meter power. ha-solarman negates
    -- it "to match standard behavior of the other inverters" (import
    -- positive), and an owner there reported the raw value negative while
    -- importing. So the raw value is positive when exporting, and the
    -- driver negates it. The current is sent as read; its sign is not
    -- documented.
    --
    -- The map has no flag that says a meter or CT is fitted (3264 "CT Or
    -- Meter" only says which, and the alarm table has no meter fault). So
    -- with none fitted the driver sends whatever these registers hold, and
    -- 0 W cannot be told from a balanced site. The model is asked after PV
    -- and battery, so a timeout there cannot cost them.
    local p = detect_phases()
    local m_regs = nil
    if p == "single" then
        m_regs = probe_read(3097, 4, "input")
    elseif p == "three" then
        m_regs = probe_read(3097, 12, "input")
    end
    if m_regs then
        local w = host.decode_i16(m_regs[4])
        if p == "three" then
            w = w + host.decode_i16(m_regs[8]) + host.decode_i16(m_regs[12])
        end
        host.emit("meter", {
            W    = -w,
            L1_V = m_regs[1] * 0.1,
            L1_A = host.decode_i16(m_regs[3]) * 0.001,
            Hz   = m_regs[2] * 0.01,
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
    host.log("warn", "KSTAR control not yet implemented: " .. action)
    return false
end

function driver_default_mode()
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
    phases = nil
end
