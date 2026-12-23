-- ABB B23/B24/M4M Three-Phase Meter Driver
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- U32/I32 with scaling, U16 for frequency
-- Default port 502

PROTOCOL = "modbus"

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
-- asking and picks the meter up on the first poll it answers. Up to 1.0.6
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
                "ABB: register %d answers again", addr))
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
                    "ABB: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

-- A quantity the meter does not have still answers. It reads FFFF in every
-- register if it is unsigned and 7FFFFFFF if it is signed ("Unused registers"
-- in ABB's B23/B24 manual): export energy on an import-only meter, a phase
-- that is not wired. That is nil here, not 43 million ampere.
local function u32(regs, i)
    if regs[i] == 0xFFFF and regs[i + 1] == 0xFFFF then return nil end
    return host.decode_u32_be(regs[i], regs[i + 1])
end

local function i32(regs, i)
    if regs[i] == 0x7FFF and regs[i + 1] == 0xFFFF then return nil end
    return host.decode_i32_be(regs[i], regs[i + 1])
end

local function scaled(raw, factor)
    return raw and raw * factor
end

-- An energy counter: U64 in 0.01 kWh, high word first. A home's count fits
-- in the low two registers.
local function counter_wh(regs)
    local high = u32(regs, 1)
    if high == nil then return nil end
    return (high * 4294967296 + host.decode_u32_be(regs[3], regs[4])) * 10
end

function driver_init(config)
    host.set_make("ABB")
end

local function poll_once()
    -- Per-phase voltage: 23296(0x5B00), 23298, 23300 (U32, 0.1V)
    local v_regs = probe_read(23296, 6, "holding")
    local l1_v, l2_v, l3_v
    if v_regs then
        l1_v = scaled(u32(v_regs, 1), 0.1)
        l2_v = scaled(u32(v_regs, 3), 0.1)
        l3_v = scaled(u32(v_regs, 5), 0.1)
    end

    -- Per-phase current: 23308(0x5B0C), 23310, 23312 (U32, 0.01A)
    local a_regs = probe_read(23308, 6, "holding")
    local l1_a, l2_a, l3_a
    if a_regs then
        l1_a = scaled(u32(a_regs, 1), 0.01)
        l2_a = scaled(u32(a_regs, 3), 0.01)
        l3_a = scaled(u32(a_regs, 5), 0.01)
    end

    -- Total active power: 23316(0x5B14) (I32, 0.01W)
    local tw_regs = probe_read(23316, 2, "holding")
    local total_w
    if tw_regs then
        total_w = scaled(i32(tw_regs, 1), 0.01)
    end

    -- Per-phase power: 23318(0x5B16), 23320, 23322 (I32, 0.01W)
    local w_regs = probe_read(23318, 6, "holding")
    local l1_w, l2_w, l3_w
    if w_regs then
        l1_w = scaled(i32(w_regs, 1), 0.01)
        l2_w = scaled(i32(w_regs, 3), 0.01)
        l3_w = scaled(i32(w_regs, 5), 0.01)
    end

    -- Frequency: 23340(0x5B2C) (U16, 0.01Hz)
    local hz_regs = probe_read(23340, 1, "holding")
    local hz
    if hz_regs and hz_regs[1] ~= 0xFFFF then
        hz = hz_regs[1] * 0.01
    end

    -- Import energy: 20480(0x5000) (U64, 0.01kWh -> Wh)
    local imp_regs = probe_read(20480, 4, "holding")
    local import_wh
    if imp_regs then
        import_wh = counter_wh(imp_regs)
    end

    -- Export energy: 20484(0x5004) (U64, 0.01kWh -> Wh)
    local exp_regs = probe_read(20484, 4, "holding")
    local export_wh
    if exp_regs then
        export_wh = counter_wh(exp_regs)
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
