-- Chint DDSU666/DTSU666 Meter Driver
-- DDSU666 is single-phase; DTSU666 is three-phase. Their maps differ.
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- All values are F32 Big-Endian. The manuals' own frames send the address as
-- printed, so the hexadecimal addresses are the ones on the wire.
-- Default port 502
--
-- Sign: the DTSU666 manual shows current in at the input terminal as positive
-- active power, and counts it as forward energy. Wired with the grid at the
-- input, positive is import, as in FTW. The DDSU666 manual does not say how
-- power is signed; OpenEMS reads it the same way.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "chint",
    name = "Chint DDSU666/DTSU666 meter",
    manufacturer = "Chint",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Chint DDSU666 single-phase and DTSU666 three-phase meters via Modbus. Read-only. The meter must be set to Modbus RTU; it leaves the factory speaking DL/T 645. The DTSU666-H that inverter makers sell has another register map and is not supported.",
    verification_status = "experimental",
    verification_notes = "Written from Chint's DDSU666 and DTSU666 manuals; not yet run on a meter.",
    connection_defaults = {
        port = 502,
        unit_id = 1,
    },
}

-- IEEE-754 float32 from two big-endian registers. Kept in Lua so the driver
-- does not depend on a host helper: this is arithmetic, not I/O.
local function decode_f32_be(hi, lo)
    -- Work on the 16-bit halves. Combining them first overflows a 32-bit
    -- integer build, where 0x80000000 is negative and every value then
    -- decodes with a flipped sign.
    local sign = 1
    if hi >= 0x8000 then sign = -1; hi = hi - 0x8000 end
    local exponent = math.floor(hi / 128)
    local mantissa = (hi % 128) * 65536 + lo
    if exponent == 0 then
        if mantissa == 0 then return 0 end
        return sign * mantissa * 2^-149
    end
    -- 2^40 is past any reading in W, Wh or kWh. Beyond it are the fillers for
    -- "no value": float32's largest value, infinity and NaN.
    if exponent >= 127 + 40 then return nil end
    return sign * (1 + mantissa / 0x800000) * 2^(exponent - 127)
end

-- a * b, or nil when either has no value.
local function times(a, b)
    if a == nil or b == nil then return nil end
    return a * b
end

-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it, and a driver that keeps failing one read while it reports is
-- marked offline; a DDSU666 has no L2/L3 block, for one. So a register that
-- misses three times is asked again every five minutes rather than on every
-- poll. Three, because one miss can be a slow link. Five minutes, because Core
-- keeps a poll fresh when the meter refuses one read and others answer, and a
-- register that answers again is back within minutes instead of after a
-- restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is a meter that is off, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the meter up on the first poll it answers. Up to 1.0.5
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
                "Chint: register %d answers again", addr))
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
                    "Chint: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Chint")
end

local model
-- Voltage and current transformer ratios set on a DTSU666. The last answer is
-- kept: it is a setting, not a measurement.
local ratio_v, ratio_a

local function f32_at(addr)
    local regs = probe_read(addr, 2, "holding")
    if not regs then return nil end
    return decode_f32_be(regs[1], regs[2])
end

local function three_f32_at(addr)
    local regs = probe_read(addr, 6, "holding")
    if not regs then return nil, nil, nil end
    return decode_f32_be(regs[1], regs[2]), decode_f32_be(regs[3], regs[4]),
        decode_f32_be(regs[5], regs[6])
end

-- Which of the two this is. A DTSU666 has its frequency at 0x2044 in 0.01 Hz.
-- A DDSU666 has it at 0x200E in Hz, where a DTSU666 has a current; the line
-- voltage a DTSU666 has at 0x2000 is in 0.1 V and past any voltage there.
local function find_model()
    local hz = f32_at(0x2044)
    if hz and hz >= 4500 and hz <= 6500 then return "DTSU666" end
    hz = f32_at(0x200E)
    if hz and hz >= 45 and hz <= 65 then
        local volts = f32_at(0x2000)
        if volts and volts > 0 and volts < 440 then return "DDSU666" end
    end
    return nil
end

local function read_ddsu666()
    local hz    = f32_at(0x200E)
    local volts = f32_at(0x2000)
    local amps  = f32_at(0x2002)
    local watts = times(f32_at(0x2004), 1000)      -- kW

    -- 0x4000 is forward energy, but the manual also says that the meter adds
    -- reverse energy to it. The two agree only while 0x400A, reverse energy,
    -- is 0, so import is left out once the home has exported.
    local import_wh = times(f32_at(0x4000), 1000)  -- kWh
    local export_wh = times(f32_at(0x400A), 1000)  -- kWh
    if export_wh ~= 0 then import_wh = nil end

    if watts ~= nil then
        host.emit("meter", {
            W    = watts,
            L1_W = watts,
            L1_V = volts,
            L1_A = amps,
            Hz   = hz,
            total_import_Wh = import_wh,
            total_export_Wh = export_wh,
        })
    end
end

local function read_dtsu666()
    -- Current ratio 0x0006, voltage ratio 0x0007 (0.1). What the meter sends is
    -- the secondary side: the manual has the reader multiply by both. A meter
    -- wired straight through has 1 and 1.0. Without them there is no power.
    local ratio_regs = probe_read(0x0006, 2, "holding")
    if ratio_regs and ratio_regs[1] >= 1 and ratio_regs[1] <= 9999
        and ratio_regs[2] >= 1 and ratio_regs[2] <= 9999 then
        ratio_a, ratio_v = ratio_regs[1], ratio_regs[2] / 10
    end
    if not ratio_a then return end
    local ratio_w = ratio_a * ratio_v

    -- Voltage L-N: 0x2006, 0x2008, 0x200A (0.1 V)
    local l1_v, l2_v, l3_v = three_f32_at(0x2006)
    -- Current: 0x200C, 0x200E, 0x2010 (0.001 A)
    local l1_a, l2_a, l3_a = three_f32_at(0x200C)
    -- Total active power: 0x2012 (0.1 W). Per phase: 0x2014, 0x2016, 0x2018
    local total_w = f32_at(0x2012)
    local l1_w, l2_w, l3_w = three_f32_at(0x2014)
    -- Frequency: 0x2044 (0.01 Hz)
    local hz = f32_at(0x2044)
    -- Forward energy 0x101E, reverse energy 0x1028 (kWh)
    local import_kwh = f32_at(0x101E)
    local export_kwh = f32_at(0x1028)

    if total_w ~= nil then
        host.emit("meter", {
            W    = total_w * 0.1 * ratio_w,
            L1_W = times(l1_w, 0.1 * ratio_w),
            L2_W = times(l2_w, 0.1 * ratio_w),
            L3_W = times(l3_w, 0.1 * ratio_w),
            L1_V = times(l1_v, 0.1 * ratio_v),
            L2_V = times(l2_v, 0.1 * ratio_v),
            L3_V = times(l3_v, 0.1 * ratio_v),
            L1_A = times(l1_a, 0.001 * ratio_a),
            L2_A = times(l2_a, 0.001 * ratio_a),
            L3_A = times(l3_a, 0.001 * ratio_a),
            Hz   = times(hz, 0.01),
            total_import_Wh = times(import_kwh, 1000 * ratio_w),
            total_export_Wh = times(export_kwh, 1000 * ratio_w),
        })
    end
end

local function poll_once()
    if model == nil then
        model = find_model()
        if model then host.log("info", "Chint: this is a " .. model) end
    end
    if model == "DTSU666" then
        read_dtsu666()
    elseif model == "DDSU666" then
        read_ddsu666()
    end
    return 5000
end

function driver_poll()
    local interval = poll_once()
    settle_poll()
    return interval
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
    model, ratio_v, ratio_a = nil, nil, nil
end
