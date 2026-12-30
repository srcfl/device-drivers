-- Socomec Diris A-10/A14 and Countis E Meter Driver
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- U32/I32 with scaling, high word first. Addresses are the ones in Socomec's
-- Modbus tables, sent on the wire as they are: OpenEMS and mbmd put the same
-- numbers in the frame.
-- Default port 502
--
-- Sign: Socomec marks active power "+/-" and counts Ea+ and Ea-, without
-- saying in words which is import. OpenEMS and evcc read positive as import on
-- a grid meter, and so does this driver.
--
-- The Diris A20 and A40 have other maps and are not read.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "socomec",
    name = "Socomec Diris A-10/A14 and Countis E meter",
    manufacturer = "Socomec",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Socomec Diris A-10 and A14 and Countis E23, E24, E34, E44 and E47 meters via Modbus. Read-only. The Diris A20 and A40 have other register maps and are not supported.",
    verification_status = "experimental",
    verification_notes = "Written from Socomec's Modbus tables; not yet run on a meter.",
    connection_defaults = {
        port = 502,
        unit_id = 1,
    },
}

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
-- asking and picks the meter up on the first poll it answers. Up to 1.0.4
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
                "Socomec: register %d answers again", addr))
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
                    "Socomec: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Socomec")
end

-- U32 in kWh -> Wh. The Diris A-10 has no total here: its table calls the
-- registers reserved. A 0 or all ones is therefore left out.
local function energy_wh(regs)
    local hi, lo = regs[1], regs[2]
    if hi == 0 and lo == 0 then return nil end
    if hi == 0xFFFF and lo == 0xFFFF then return nil end
    return host.decode_u32_be(hi, lo) * 1000.0
end

local function poll_once()
    -- Per-phase voltage: 50520 (0xC558), 50522, 50524 (U32, 0.01 V)
    local v_regs = probe_read(50520, 6, "holding")
    local l1_v, l2_v, l3_v
    if v_regs then
        l1_v = host.decode_u32_be(v_regs[1], v_regs[2]) * 0.01
        l2_v = host.decode_u32_be(v_regs[3], v_regs[4]) * 0.01
        l3_v = host.decode_u32_be(v_regs[5], v_regs[6]) * 0.01
    end

    -- Frequency: 50526 (0xC55E) (U32). In 0.01 Hz, but 0.001 Hz on the Countis
    -- E23 and E24. Mains is 45 to 65 Hz, so the number shows which.
    local hz_regs = probe_read(50526, 2, "holding")
    local hz
    if hz_regs then
        local raw = host.decode_u32_be(hz_regs[1], hz_regs[2])
        if raw >= 4500 and raw <= 6500 then
            hz = raw * 0.01
        elseif raw >= 45000 and raw <= 65000 then
            hz = raw * 0.001
        end
    end

    -- Per-phase current: 50528 (0xC560), 50530, 50532 (U32, mA -> A)
    local a_regs = probe_read(50528, 6, "holding")
    local l1_a, l2_a, l3_a
    if a_regs then
        l1_a = host.decode_u32_be(a_regs[1], a_regs[2]) * 0.001
        l2_a = host.decode_u32_be(a_regs[3], a_regs[4]) * 0.001
        l3_a = host.decode_u32_be(a_regs[5], a_regs[6]) * 0.001
    end

    -- Total active power: 50536 (0xC568) (I32, 10 W). 50540 is apparent power.
    local tw_regs = probe_read(50536, 2, "holding")
    local total_w
    if tw_regs then
        total_w = host.decode_i32_be(tw_regs[1], tw_regs[2]) * 10
    end

    -- Per-phase active power: 50544 (0xC570), 50546, 50548 (I32, 10 W)
    local w_regs = probe_read(50544, 6, "holding")
    local l1_w, l2_w, l3_w
    if w_regs then
        l1_w = host.decode_i32_be(w_regs[1], w_regs[2]) * 10
        l2_w = host.decode_i32_be(w_regs[3], w_regs[4]) * 10
        l3_w = host.decode_i32_be(w_regs[5], w_regs[6]) * 10
    end

    -- Total Ea+: 50770 (0xC652) (U32, kWh). 50780 and on are partial counters.
    local imp_regs = probe_read(50770, 2, "holding")
    local import_wh
    if imp_regs then import_wh = energy_wh(imp_regs) end

    -- Total Ea-: 50776 (0xC658) (U32, kWh)
    local exp_regs = probe_read(50776, 2, "holding")
    local export_wh
    if exp_regs then export_wh = energy_wh(exp_regs) end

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
