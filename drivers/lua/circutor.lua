-- Circutor CVM-C10 Three-Phase Meter Driver
-- Emits: Meter only
-- Register type: INPUT (FC 0x04), the one the manual gives for every register
-- used here
-- 32-bit integers, high word first. The manual's own frame reads voltage L1
-- from 0000, so its hexadecimal addresses are the ones sent on the wire.
-- Default port 502, unit ID 1
--
-- Sign: the manual gives P > 0 as consumption and P < 0 as generation, which is
-- FTW's sign, but not in so many words for the power register. The driver
-- therefore checks the sign against the meter's own consumed/generated flag
-- and reports nothing when the two disagree.
--
-- The CEM meters have another map and their manuals do not say how power is
-- signed. The CVM-MINI and CVM-E3-MINI have another map too. None is read.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "circutor",
    name = "Circutor CVM-C10 meter",
    manufacturer = "Circutor",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Circutor CVM-C10 three-phase meter via Modbus. Read-only. The CEM-C, CVM-MINI and CVM-E3-MINI meters have other register maps and are not supported. A home that exports power must have the meter set to 4 quadrants, which is how it is delivered.",
    verification_status = "experimental",
    verification_notes = "Written from Circutor's CVM-C10 manual (M001B01-03); not yet run on a meter.",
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
                "Circutor: register %d answers again", addr))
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
                    "Circutor: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Circutor")
end

-- 32 bits, high word first, from the index-th register of a reply.
local function u32(regs, index)
    return host.decode_u32_be(regs[index], regs[index + 1])
end

local function i32(regs, index)
    return host.decode_i32_be(regs[index], regs[index + 1])
end

-- The meter counts whole kWh in one register and Wh in the next. Only the last
-- three digits of the second are used, so it does not matter whether it holds
-- the remainder or the whole count.
local function energy_wh(regs)
    return u32(regs, 1) * 1000.0 + u32(regs, 3) % 1000
end

-- Set once the meter has shown a mains frequency where a CVM-C10 has it. Its
-- relatives have an energy counter there or at 0x30, and would give a wrong
-- power.
local is_cvm_c10 = false

local function poll_once()
    -- Power status: 0x07D1 (bit 0 consumed, bit 1 generated, bits 2 and 3
    -- inductive and capacitive, the rest 0). Total active power: 0x30 (I32, W),
    -- right after the flag it is checked against.
    local st_regs = probe_read(0x07D1, 1, "input")
    local tw_regs = probe_read(0x30, 2, "input")

    -- Frequency: 0x3C (U32, 0.01 Hz)
    local hz_regs = probe_read(0x3C, 2, "input")
    local hz
    if hz_regs then
        hz = u32(hz_regs, 1) * 0.01
        if hz < 45 or hz > 65 then hz = nil end
    end
    if hz then is_cvm_c10 = true end
    if not is_cvm_c10 or not st_regs or st_regs[1] > 15 then return 5000 end
    local status = st_regs[1]
    local consumed, generated = status % 2 == 1, status % 4 >= 2
    local total_w
    if tw_regs then total_w = i32(tw_regs, 1) end
    if total_w and ((total_w > 0 and generated and not consumed)
            or (total_w < 0 and consumed and not generated)) then
        total_w = nil
    end

    -- Per phase from 0x00, 0x10 and 0x20: voltage (0.1 V), current (0.001 A),
    -- active power (W)
    local l1_v, l1_a, l1_w
    local l1_regs = probe_read(0x00, 6, "input")
    if l1_regs then
        l1_v, l1_a, l1_w = u32(l1_regs, 1) * 0.1, u32(l1_regs, 3) * 0.001, i32(l1_regs, 5)
    end
    local l2_v, l2_a, l2_w
    local l2_regs = probe_read(0x10, 6, "input")
    if l2_regs then
        l2_v, l2_a, l2_w = u32(l2_regs, 1) * 0.1, u32(l2_regs, 3) * 0.001, i32(l2_regs, 5)
    end
    local l3_v, l3_a, l3_w
    local l3_regs = probe_read(0x20, 6, "input")
    if l3_regs then
        l3_v, l3_a, l3_w = u32(l3_regs, 1) * 0.1, u32(l3_regs, 3) * 0.001, i32(l3_regs, 5)
    end

    -- Consumed active energy: 0xDC (kWh), 0xDE (Wh)
    local imp_regs = probe_read(0xDC, 4, "input")
    local import_wh
    if imp_regs then import_wh = energy_wh(imp_regs) end

    -- Generated active energy: 0xF0 (kWh), 0xF2 (Wh)
    local exp_regs = probe_read(0xF0, 4, "input")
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
    is_cvm_c10 = false
end
