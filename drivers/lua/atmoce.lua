-- ATMOCE Gateway Driver (MC100-T / MC100 / MG100)
-- Emits: PV, Battery, Meter
-- Protocol: Modbus TCP, port 502, FC 0x03 (holding registers)
-- Byte order: Big-Endian
-- Reference: Atmoce Gateway Modbus Protocol Interface V1.2

PROTOCOL = "modbus"

-- uint64 from four big-endian registers. Kept in Lua: arithmetic, not I/O.
local function decode_u64(w1, w2, w3, w4)
    return ((w1 * 65536 + w2) * 65536 + w3) * 65536 + w4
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
    host.log("warn", string.format("ATMOCE: write %d=%s failed: %s", addr, tostring(val), tostring(err)))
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

----------------------------------------------------------------------------
-- Absent-register guard
----------------------------------------------------------------------------
-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it. So a register this driver can live without must be read
-- less often once the device has made clear it will not answer — otherwise
-- the poll keeps failing, the stale-telemetry watchdog marks the gateway
-- offline, and the site reports nothing at all instead of one field less.
--
-- Three strikes rather than one: a single miss is more often a slow link
-- than a missing register. After that a register is asked again every five
-- minutes rather than never. Core keeps a poll fresh when the gateway
-- refuses one read and others answer, and a register that answers again is
-- back within minutes instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is a gateway that is off, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the gateway up on the first poll it answers. Up to 1.1.1
-- such a start used up every try and the driver sent zeros until restart.
--
-- Poll reads only. The control path below reads the protocol version on its
-- own, so a register the poll gave up on cannot veto a later setpoint.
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
                "ATMOCE: register %d answers again", addr))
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
                    "ATMOCE: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("ATMOCE")
end

-- A field whose register did not answer is left out, never sent as zero.
-- PV and meter go out only when their power answered, the battery only when
-- its power and status answered.
local function poll_once()
    -- =====================
    -- PV Telemetry
    -- =====================

    -- PV Power Output: 60069-60070, U32, kW, gain 1000 (raw = watts)
    local pvw_regs = probe_read(60069, 2, "holding")
    local pv_w
    if pvw_regs then
        pv_w = host.decode_u32_be(pvw_regs[1], pvw_regs[2])
    end

    -- Cumulative PV Generation: 60100-60103, U64, kWh, gain 100
    local pvgen_regs = probe_read(60100, 4, "holding")
    local pv_gen_wh
    if pvgen_regs then
        pv_gen_wh = decode_u64(pvgen_regs[1], pvgen_regs[2], pvgen_regs[3], pvgen_regs[4]) * 10
    end

    if pv_w ~= nil then
        host.emit("pv", {
            W           = -pv_w,
            total_generation_Wh = pv_gen_wh,
        })
    end

    -- =====================
    -- Battery Telemetry
    -- =====================

    -- ESS Charging/Discharging Power: 60071-60072, I32, kW, gain 1000 (raw = watts)
    local bat_regs = probe_read(60071, 2, "holding")
    local bat_w
    if bat_regs then
        bat_w = math.abs(host.decode_i32_be(bat_regs[1], bat_regs[2]))
    end

    -- ESS Status: 60067, U16 (1=Charging, 2=Discharging, 99=idle)
    local bst_regs = probe_read(60067, 1, "holding")
    local ess_status
    if bst_regs then
        ess_status = bst_regs[1]
    end

    -- Enforce sign: positive=charging, negative=discharging. Without the
    -- status the sign is unknown, so there is no battery power.
    if ess_status == nil then
        bat_w = nil
    elseif bat_w ~= nil then
        if ess_status == 2 then
            bat_w = -bat_w
        elseif ess_status ~= 1 then
            bat_w = 0
        end
    end

    -- ESS SOC: 60095, U16, %, gain 1 (0-100)
    local soc_regs = probe_read(60095, 1, "holding")
    local bat_soc
    if soc_regs then
        bat_soc = soc_regs[1] / 100  -- percent to fraction
    end

    if bat_w ~= nil then
        host.emit("battery", {
            W   = bat_w,
            SoC_nom_fract = bat_soc,
        })
    end

    -- =====================
    -- Meter Telemetry
    -- =====================

    -- Grid Active Power: 60073-60074, I32, kW, gain 1000 (raw = watts)
    -- ATMOCE: positive=import, negative=export → matches our convention
    local gw_regs = probe_read(60073, 2, "holding")
    local meter_w
    if gw_regs then
        meter_w = host.decode_i32_be(gw_regs[1], gw_regs[2])
    end

    -- Phase V/A: 60089-60094
    -- A_V(U16 g10), A_I(I16 g100), B_V, B_I, C_V, C_I
    local va_regs = probe_read(60089, 6, "holding")
    local l1_v, l1_a, l2_v, l2_a, l3_v, l3_a
    if va_regs then
        l1_v = va_regs[1] * 0.1
        l1_a = host.decode_i16(va_regs[2]) * 0.01
        l2_v = va_regs[3] * 0.1
        l2_a = host.decode_i16(va_regs[4]) * 0.01
        l3_v = va_regs[5] * 0.1
        l3_a = host.decode_i16(va_regs[6]) * 0.01
    end

    -- Cumulative Sales (export): 60178-60181, U64, kWh, gain 100
    local exp_regs = probe_read(60178, 4, "holding")
    local export_wh
    if exp_regs then
        export_wh = decode_u64(exp_regs[1], exp_regs[2], exp_regs[3], exp_regs[4]) * 10
    end

    -- Cumulative Purchase (import): 60184-60187, U64, kWh, gain 100
    local imp_regs = probe_read(60184, 4, "holding")
    local import_wh
    if imp_regs then
        import_wh = decode_u64(imp_regs[1], imp_regs[2], imp_regs[3], imp_regs[4]) * 10
    end

    if meter_w ~= nil then
        host.emit("meter", {
            W         = meter_w,
            L1_V      = l1_v,
            L2_V      = l2_v,
            L3_V      = l3_v,
            L1_A      = l1_a,
            L2_A      = l2_a,
            L3_A      = l3_a,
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
-- A stand-down the gateway refuses is written at most once a minute. It is
-- false once FTW has commanded the gateway in this run; before that there is
-- nothing of FTW's to hand back, and it reports held. A stand-down lost on the
-- link is always false and goes out again on the next call: an FTW that
-- stopped earlier may have left the gateway forced. Core spaces its calls out.
local STAND_DOWN_RETRY_MS = 60000
local commanded = false
local stand_down_try_ms = nil

local function claim()
    commanded = true
    stand_down_try_ms = nil
end

-- Remote control. Registers and values from evcc's atmoce templates and
-- github.com/pacorola/Atmoce_battery_HA, which is used with an MC100.
--   60301  1 = remote control on, 0 = the gateway runs the battery. The
--          gateway drops other control writes while this is 0.
--   60310  0 = charge, 1 = discharge, 2 = no order, the gateway runs the
--          battery, 99 = standby: neither charge nor discharge
--   60314  power for 0 and 1, U32, W
--   60322  most solar power, U32, W. From protocol 1.6. Taken only under
--          remote control, and the gateway keeps it after a hand-back.
--   60026  protocol version, 0x0106 = 1.6
local REMOTE_CONTROL, ORDER, ORDER_POWER = 60301, 60310, 60314
local SOLAR_LIMIT, PROTOCOL_VERSION = 60322, 60026
local ORDER_CHARGE, ORDER_DISCHARGE, ORDER_NONE, ORDER_STANDBY = 0, 1, 2, 99
-- No solar limit, 0xFFFFFFFF, as its two words: a host with 32-bit numbers
-- cannot hold it as one.
local NO_SOLAR_LIMIT = { 65535, 65535 }
local SOLAR_LIMIT_PROTOCOL = 0x0106

-- True from the write that turns remote control on until the next hand-back.
local remote_on = false
local solar_limited = false
local protocol_version
local told_no_solar_limit = false

-- End the order and return to local control. Both writes are tried: a refused
-- first one must not leave remote control on.
local function hand_back()
    remote_on = false
    local order_ended = write(ORDER, ORDER_NONE)
    local remote_off = write(REMOTE_CONTROL, 0)
    if order_ended and remote_off then commanded = false end
    return order_ended and remote_off
end

-- Turn remote control on, unless it is on already, and go straight to standby:
-- an old charge or discharge order must not run until the new one lands. The
-- gateway would drop the standby if it came first.
local function take_control()
    claim()
    if not remote_on then
        remote_on = write(REMOTE_CONTROL, 1) and write(ORDER, ORDER_STANDBY)
    end
    return remote_on
end

-- The power goes before the direction, so a new direction never runs at an old
-- power.
local function order_battery(power_w)
    if not take_control() then return false end
    if power_w > 0 then
        return write_u32(ORDER_POWER, power_w) and write(ORDER, ORDER_CHARGE)
    elseif power_w < 0 then
        return write_u32(ORDER_POWER, power_w) and write(ORDER, ORDER_DISCHARGE)
    end
    return write(ORDER, ORDER_STANDBY)
end

-- True or false once the gateway has told its protocol version, nil before.
local function has_solar_limit()
    if protocol_version == nil then
        local ok, regs = pcall(host.modbus_read, PROTOCOL_VERSION, 1, "holding")
        if ok and complete(regs, 1) then protocol_version = regs[1] end
    end
    return protocol_version and protocol_version >= SOLAR_LIMIT_PROTOCOL
end

-- Set the solar limit in watts, or lift it with nil. While the gateway runs the
-- battery, remote control is on only for the write.
local function set_solar_limit(watts)
    local borrowed = not remote_on
    local ok = take_control()
    if ok and watts then
        ok = write_u32(SOLAR_LIMIT, watts)
    elseif ok then
        ok = landed(host.write_registers(SOLAR_LIMIT, NO_SOLAR_LIMIT), SOLAR_LIMIT, "no limit")
        if ok then solar_limited = false end
    end
    if borrowed and not hand_back() then return false end
    return ok
end

local function curtail(power_w)
    if not has_solar_limit() then
        if not told_no_solar_limit then
            told_no_solar_limit = true
            host.log("warn", "ATMOCE: solar limit refused, the gateway has not said " ..
                "that it speaks protocol 1.6 or later")
        end
        return false
    end
    -- Also true for a write that gets lost: the gateway may have taken it.
    solar_limited = true
    return set_solar_limit(math.abs(power_w))
end

-- FTW Core remembers across a restart that it owes this, so the limit is
-- lifted also when this run did not set it.
local function curtail_disable()
    local possible = has_solar_limit()
    if possible == nil then return false end
    return not possible or set_solar_limit(nil)
end

function driver_command(action, power_w, cmd)
    if action == "init" then
        return take_control()
    elseif action == "battery" then
        return order_battery(power_w)
    elseif action == "curtail" then
        return curtail(power_w)
    elseif action == "curtail_disable" then
        return curtail_disable()
    elseif action == "deinit" then
        claim()
        local lifted = not solar_limited or set_solar_limit(nil)
        return hand_back() and lifted
    end
    return false
end

-- The solar limit stays: FTW Core lifts it with curtail_disable.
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
    local lifted = not solar_limited or set_solar_limit(nil)
    return (not commanded or hand_back()) and lifted
end
