-- Acrel DTSD1352 Three-Phase Meter Driver
-- Emits: Meter only
-- Register type: HOLDING (FC 0x03)
-- U16/I32 values, high word first. The manual's own frames send the address as
-- printed, so its hexadecimal addresses are the ones on the wire.
-- Default port 502
--
-- The meter sends what it measures after its transformers. The manual has the
-- reader multiply by the voltage ratio PT and the current ratio CT, which the
-- meter also sends.
--
-- Sign: active power is signed, and its energies are named forward and
-- reverse. The manual does not say in words that forward is import. Wired in
-- the direction the manual draws, positive is import, as in FTW.

PROTOCOL = "modbus"

DRIVER = {
    host_api_min = 1,
    host_api_max = 1,
    id = "acrel",
    name = "Acrel DTSD1352 meter",
    manufacturer = "Acrel",
    version = "1.1.0",
    protocols = { "modbus" },
    measurement_version = 1,
    capabilities = { "meter" },
    read_only = true,
    description = "Acrel DTSD1352 three-phase meter via Modbus. Read-only.",
    verification_status = "experimental",
    verification_notes = "Written from Acrel's DTSD1352 manual; not yet run on a meter.",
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
                "Acrel: register %d answers again", addr))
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
                    "Acrel: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("Acrel")
end

-- Voltage and current ratios. The last answer is kept: they are settings, not
-- measurements.
local ratio_v, ratio_a

local function poll_once()
    -- PT 0x8D, CT 0x8E (U16, 1-9999). A meter wired straight through has 1 and
    -- 1. Until both are known no value has a scale.
    local ratio_regs = probe_read(0x8D, 2, "holding")
    if ratio_regs and ratio_regs[1] >= 1 and ratio_regs[1] <= 9999
        and ratio_regs[2] >= 1 and ratio_regs[2] <= 9999 then
        ratio_v, ratio_a = ratio_regs[1], ratio_regs[2]
    end
    if not ratio_v then return 5000 end
    -- 1.0 keeps the products out of 32-bit integers.
    local ratio_w = 1.0 * ratio_v * ratio_a

    -- Per-phase voltage: 0x61, 0x62, 0x63 (U16, 0.1 V)
    local v_regs = probe_read(0x61, 3, "holding")
    local l1_v, l2_v, l3_v
    if v_regs then
        l1_v = v_regs[1] * 0.1 * ratio_v
        l2_v = v_regs[2] * 0.1 * ratio_v
        l3_v = v_regs[3] * 0.1 * ratio_v
    end

    -- Per-phase current: 0x64, 0x65, 0x66 (U16, 0.01 A)
    local a_regs = probe_read(0x64, 3, "holding")
    local l1_a, l2_a, l3_a
    if a_regs then
        l1_a = a_regs[1] * 0.01 * ratio_a
        l2_a = a_regs[2] * 0.01 * ratio_a
        l3_a = a_regs[3] * 0.01 * ratio_a
    end

    -- Frequency: 0x77 (U16, 0.01 Hz)
    local hz_regs = probe_read(0x77, 1, "holding")
    local hz
    if hz_regs then hz = hz_regs[1] * 0.01 end

    -- Active power: 0x164, 0x166, 0x168 per phase (I32, 0.001 kW)
    local w_regs = probe_read(0x164, 6, "holding")
    local l1_w, l2_w, l3_w
    if w_regs then
        l1_w = host.decode_i32_be(w_regs[1], w_regs[2]) * ratio_w
        l2_w = host.decode_i32_be(w_regs[3], w_regs[4]) * ratio_w
        l3_w = host.decode_i32_be(w_regs[5], w_regs[6]) * ratio_w
    end

    -- Total active power: 0x16A (I32, 0.001 kW)
    local tw_regs = probe_read(0x16A, 2, "holding")
    local total_w
    if tw_regs then
        total_w = host.decode_i32_be(tw_regs[1], tw_regs[2]) * ratio_w
    end

    -- Forward active energy: 0x0A (U32, 0.01 kWh). 0x00 counts both directions.
    local imp_regs = probe_read(0x0A, 2, "holding")
    local import_wh
    if imp_regs then
        import_wh = host.decode_u32_be(imp_regs[1], imp_regs[2]) * 10 * ratio_w
    end

    -- Reverse active energy: 0x14 (U32, 0.01 kWh)
    local exp_regs = probe_read(0x14, 2, "holding")
    local export_wh
    if exp_regs then
        export_wh = host.decode_u32_be(exp_regs[1], exp_regs[2]) * 10 * ratio_w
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
    ratio_v, ratio_a = nil, nil
end
