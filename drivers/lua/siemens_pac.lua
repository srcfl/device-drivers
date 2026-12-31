-- Siemens SENTRON PAC2200/PAC3200 Three-Phase Meter Driver
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- F32 and, for energy, F64, high word first. Siemens calls its addresses
-- offsets; mbmd and OpenEMS put the same numbers in the frame, 0-based.
-- Default port 502
--
-- Sign: positive power and the import counters go together, as in FTW, when
-- the current transformers face the way Siemens draws them. "With inverse
-- connection the measured values are inverted and receive a negative sign."
--
-- The PAC1020 has another map: it has maximum values at these addresses.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "siemens_pac",
    name = "Siemens SENTRON PAC2200/PAC3200 meter",
    manufacturer = "Siemens",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Siemens SENTRON PAC2200 and PAC3200 three-phase meters via Modbus TCP. Read-only. The PAC1020 has another register map and is not supported.",
    verification_status = "experimental",
    verification_notes = "Written from Siemens' PAC2200 and PAC3200 manuals; not yet run on a meter.",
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

-- IEEE-754 float64 from the four big-endian registers at regs[i]. As above:
-- 16-bit halves, and nothing from 2^40 up.
local function decode_f64_be(regs, i)
    local head = regs[i]
    if head >= 0x8000 then return nil end      -- a counter is never negative
    local exponent = math.floor(head / 16)
    if exponent == 0 then return 0 end
    if exponent >= 1023 + 40 then return nil end
    local fraction = ((regs[i + 3] / 65536 + regs[i + 2]) / 65536
        + regs[i + 1]) / 65536 + head % 16
    return (1 + fraction / 16) * 2.0^(exponent - 1023)
end

-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it, and a driver that keeps failing one read while it reports is
-- marked offline. So a register that misses three times is asked again
-- every five minutes rather than on every poll. Three, because one miss can
-- be a slow link. Five minutes, because Core keeps a poll fresh when the meter
-- refuses one read and others answer, and a register that answers again is
-- back within minutes instead of after a restart.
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
                "Siemens: register %d answers again", addr))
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
                    "Siemens: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Siemens")
end

-- Tariff 1 and tariff 2 lie side by side; the meter counts into one of them.
local function both_tariffs(regs)
    local first, second = decode_f64_be(regs, 1), decode_f64_be(regs, 5)
    if first == nil or second == nil then return nil end
    return first + second
end

-- Set once the meter has shown a mains frequency where a PAC2200 or PAC3200
-- has it. A PAC1020 has a voltage there.
local is_known = false

local function poll_once()
    -- Frequency: 55 (F32, Hz)
    local hz_regs = probe_read(55, 2, "holding")
    local hz
    if hz_regs then
        hz = decode_f32_be(hz_regs[1], hz_regs[2])
        if hz and (hz < 45 or hz > 65) then hz = nil end
    end
    if hz then is_known = true end
    if not is_known then return 5000 end

    -- Per-phase voltage L-N: 1, 3, 5 (F32, V)
    local v_regs = probe_read(1, 6, "holding")
    local l1_v, l2_v, l3_v
    if v_regs then
        l1_v = decode_f32_be(v_regs[1], v_regs[2])
        l2_v = decode_f32_be(v_regs[3], v_regs[4])
        l3_v = decode_f32_be(v_regs[5], v_regs[6])
    end

    -- Per-phase current: 13, 15, 17 (F32, A)
    local a_regs = probe_read(13, 6, "holding")
    local l1_a, l2_a, l3_a
    if a_regs then
        l1_a = decode_f32_be(a_regs[1], a_regs[2])
        l2_a = decode_f32_be(a_regs[3], a_regs[4])
        l3_a = decode_f32_be(a_regs[5], a_regs[6])
    end

    -- Per-phase active power: 25, 27, 29 (F32, W)
    local w_regs = probe_read(25, 6, "holding")
    local l1_w, l2_w, l3_w
    if w_regs then
        l1_w = decode_f32_be(w_regs[1], w_regs[2])
        l2_w = decode_f32_be(w_regs[3], w_regs[4])
        l3_w = decode_f32_be(w_regs[5], w_regs[6])
    end

    -- Total active power: 65 (F32, W)
    local tw_regs = probe_read(65, 2, "holding")
    local total_w
    if tw_regs then
        total_w = decode_f32_be(tw_regs[1], tw_regs[2])
    end

    -- Active energy import: 801 tariff 1, 805 tariff 2 (F64, Wh)
    local imp_regs = probe_read(801, 8, "holding")
    local import_wh
    if imp_regs then import_wh = both_tariffs(imp_regs) end

    -- Active energy export: 809 tariff 1, 813 tariff 2 (F64, Wh)
    local exp_regs = probe_read(809, 8, "holding")
    local export_wh
    if exp_regs then export_wh = both_tariffs(exp_regs) end

    -- Total power is the meter's defining reading: without it, say nothing.
    if total_w ~= nil then
        host.emit("meter", {
            W         = total_w,
            L1_W      = l1_w,
            L2_W      = l2_w,
            L3_W      = l3_w,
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
    local interval = poll_once()
    settle_poll()
    return interval
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
    is_known = false
end
