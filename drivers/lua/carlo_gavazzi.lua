-- Carlo Gavazzi EM24, EM300/ET300 and EM530 Three-Phase Meter Driver
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- INT32, low word first. Addresses are the ones sent on the wire, which Carlo
-- Gavazzi calls the physical address: the first register is 0.
-- Default port 502, unit ID 1
--
-- Sign: positive power is import, as in FTW ("negative values correspond to
-- exported active power"). In the easy connection mode (A, and the PFA
-- models) the meter always reports P > 0, so export reads as import. A home
-- that exports needs the bidirectional mode, set on the meter.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "carlo_gavazzi",
    name = "Carlo Gavazzi EM24/EM300/EM530 meter",
    manufacturer = "Carlo Gavazzi",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Carlo Gavazzi EM24, EM340, EM300/ET300 and EM530 three-phase meters via Modbus. Read-only. A home that exports power must have the meter in its bidirectional mode: in easy connection mode the meter counts export as import.",
    verification_status = "experimental",
    verification_notes = "Written from Carlo Gavazzi's communication protocols; not yet run on a meter.",
    connection_defaults = {
        port = 502,
        unit_id = 1,
    },
}

-- INT32, low word first, times the source's scale. A high word of 0x7FFF is the
-- meter's "EEE", past its range.
local function i32(regs, index, scale)
    if regs[index + 1] == 0x7FFF then return nil end
    return host.decode_i32_le(regs[index], regs[index + 1]) * scale
end

-- Voltage, current and power sit in the same place on every model here.
-- Frequency and energy do not: the RS-485 EM24 has a map of its own.
local MAPS = {
    em24_rs485 = { hz = 0x37, import = 0x3E, export = 0x5C },
    others     = { hz = 0x33, import = 0x34, export = 0x4E },
}

-- By Carlo Gavazzi's identification code. Codes 71-73, 1956 and 2096 are not in
-- its documents but in Victron's dbus-cgwacs, which reads the same registers.
-- Other codes are left alone: the single-phase meters have another map, and
-- code 340 is an engineering sample with the words the other way round.
local function map_for(code)
    if (code >= 45 and code <= 48) or (code >= 71 and code <= 73) then
        return MAPS.em24_rs485
    end
    if code == 331 or code == 332 or code == 335 or code == 336    -- EM/ET330
        or code == 341 or code == 345                              -- EM/ET340
        or (code >= 1648 and code <= 1653)                         -- EM24 Ethernet
        or (code >= 1744 and code <= 1750)                         -- EM530
        or code == 1856 or code == 1956 or code == 2096
        or (code >= 1760 and code <= 1766) then                    -- EM540
        return MAPS.others
    end
    return nil
end

-- The map of this meter, once it has said which it is.
local map
local unknown_logged = false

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
                "Carlo Gavazzi: register %d answers again", addr))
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
                    "Carlo Gavazzi: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Carlo Gavazzi")
end

local function poll_once()
    -- Identification code: 0x0B (U16). The meter wants it read alone. Until it
    -- has answered, nothing is reported.
    if not map then
        local id_regs = probe_read(0x0B, 1, "holding")
        if not id_regs then return 5000 end
        map = map_for(id_regs[1])
        if not map then
            if not unknown_logged then
                unknown_logged = true
                host.log("warn", string.format("Carlo Gavazzi: identification " ..
                    "code %d is not a meter this driver reads; nothing is " ..
                    "reported", id_regs[1]))
            end
            return 60000
        end
    end

    -- Per-phase voltage: 0x00, 0x02, 0x04 (INT32, 0.1 V)
    local v_regs = probe_read(0x00, 6, "holding")
    local l1_v, l2_v, l3_v
    if v_regs then
        l1_v, l2_v, l3_v = i32(v_regs, 1, 0.1), i32(v_regs, 3, 0.1), i32(v_regs, 5, 0.1)
    end

    -- Per-phase current: 0x0C, 0x0E, 0x10 (INT32, 0.001 A)
    local a_regs = probe_read(0x0C, 6, "holding")
    local l1_a, l2_a, l3_a
    if a_regs then
        l1_a, l2_a, l3_a = i32(a_regs, 1, 0.001), i32(a_regs, 3, 0.001), i32(a_regs, 5, 0.001)
    end

    -- Per-phase power: 0x12, 0x14, 0x16 (INT32, 0.1 W)
    local w_regs = probe_read(0x12, 6, "holding")
    local l1_w, l2_w, l3_w
    if w_regs then
        l1_w, l2_w, l3_w = i32(w_regs, 1, 0.1), i32(w_regs, 3, 0.1), i32(w_regs, 5, 0.1)
    end

    -- Total power: 0x28 (INT32, 0.1 W)
    local tw_regs = probe_read(0x28, 2, "holding")
    local total_w
    if tw_regs then total_w = i32(tw_regs, 1, 0.1) end

    -- Frequency (INT16, 0.1 Hz) and total energy (INT32, 0.1 kWh -> Wh)
    local hz_regs = probe_read(map.hz, 1, "holding")
    local hz
    if hz_regs then hz = hz_regs[1] * 0.1 end

    local imp_regs = probe_read(map.import, 2, "holding")
    local import_wh
    if imp_regs then import_wh = i32(imp_regs, 1, 100.0) end

    local exp_regs = probe_read(map.export, 2, "holding")
    local export_wh
    if exp_regs then export_wh = i32(exp_regs, 1, 100.0) end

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
    map, unknown_logged = nil, false
end
