-- Janitza UMG Three-Phase Meter Driver
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- All values are F32 Big-Endian, from the 19000 list the UMG meters share.
-- Janitza's addresses are the ones sent on the wire: mbmd puts the same number
-- in the frame.
-- Default port 502
--
-- Sign: positive power is import, as in FTW. Janitza signs cos phi "- for the
-- supply of real power, + for obtaining real power", and calls import consumed
-- and export delivered.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "janitza",
    name = "Janitza UMG meter",
    manufacturer = "Janitza",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Janitza UMG 96, UMG 96RM, UMG 511, UMG 512 and UMG 604-PRO meters via Modbus. Read-only.",
    verification_status = "experimental",
    verification_notes = "Written from Janitza's Modbus address lists; not yet run on a meter.",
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
                "Janitza: register %d answers again", addr))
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
                    "Janitza: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Janitza")
end

local function poll_once()
    -- Per-phase voltage L-N: 19000, 19002, 19004 (F32, V)
    local v_regs = probe_read(19000, 6, "holding")
    local l1_v, l2_v, l3_v
    if v_regs then
        l1_v = decode_f32_be(v_regs[1], v_regs[2])
        l2_v = decode_f32_be(v_regs[3], v_regs[4])
        l3_v = decode_f32_be(v_regs[5], v_regs[6])
    end

    -- Per-phase current: 19012, 19014, 19016 (F32, A). 19006 to 19010 are the
    -- voltages between phases.
    local a_regs = probe_read(19012, 6, "holding")
    local l1_a, l2_a, l3_a
    if a_regs then
        l1_a = decode_f32_be(a_regs[1], a_regs[2])
        l2_a = decode_f32_be(a_regs[3], a_regs[4])
        l3_a = decode_f32_be(a_regs[5], a_regs[6])
    end

    -- Per-phase power: 19020, 19022, 19024 (F32, W)
    local w_regs = probe_read(19020, 6, "holding")
    local l1_w, l2_w, l3_w
    if w_regs then
        l1_w = decode_f32_be(w_regs[1], w_regs[2])
        l2_w = decode_f32_be(w_regs[3], w_regs[4])
        l3_w = decode_f32_be(w_regs[5], w_regs[6])
    end

    -- Total power: 19026 (F32, W)
    local tw_regs = probe_read(19026, 2, "holding")
    local total_w
    if tw_regs then
        total_w = decode_f32_be(tw_regs[1], tw_regs[2])
    end

    -- Frequency: 19050 (F32, Hz)
    local hz_regs = probe_read(19050, 2, "holding")
    local hz
    if hz_regs then
        hz = decode_f32_be(hz_regs[1], hz_regs[2])
    end

    -- Energy consumed, L1 to L3: 19068 (F32, Wh)
    local imp_regs = probe_read(19068, 2, "holding")
    local import_wh
    if imp_regs then
        import_wh = decode_f32_be(imp_regs[1], imp_regs[2])
    end

    -- Energy delivered, L1 to L3: 19076 (F32, Wh)
    local exp_regs = probe_read(19076, 2, "holding")
    local export_wh
    if exp_regs then
        export_wh = decode_f32_be(exp_regs[1], exp_regs[2])
    end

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
end
