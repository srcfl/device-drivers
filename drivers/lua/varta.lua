-- VARTA Storage Driver (Battery + Meter only)
-- Emits: Battery, Meter
-- Register type: HOLDING (FC 0x03)
-- Unit ID: 255
-- Port: 502
-- Community tier (untested)

-- No control code has been written for this storage yet: driver_command
-- only refuses. It says read_only so FTW and the catalog tell the owner
-- plainly, instead of offering control that cannot work.
DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "varta",
  name         = "VARTA storage",
  manufacturer = "VARTA",
  version      = "1.1.4",
  protocols    = { "modbus" },
  capabilities = { "battery", "meter" },
  read_only    = true,
  description  = "VARTA pulse neo, element and link storage via Modbus TCP. Read-only: no control code has been written for it yet, so FTW reads it but cannot charge or discharge the battery.",
}

PROTOCOL = "modbus"

-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it, so a register this unit does not answer costs a failed read
-- on every poll and the stale-telemetry watchdog takes the site offline. Ask
-- three times -- one miss can just be a slow link -- then ask again every
-- five minutes rather than on every poll. Core keeps a poll fresh when the
-- unit refuses one read and others answer, and a register that answers again
-- is back within minutes instead of after a restart.
--
-- A miss counts only in a poll where another read answered. A poll in which
-- nothing answered is a unit that is off, restarting or held by another
-- Modbus client, and says nothing about any one register: the driver keeps
-- asking and picks the unit up on the first poll it answers. Up to 1.1.2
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
                "VARTA: register %d answers again", addr))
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
                    "VARTA: register %d did not answer %d times; asking " ..
                    "again every %d minutes", addr, GIVE_UP_AFTER,
                    math.floor(RETRY_EVERY_MS / 60000)))
            end
        end
    end
    poll_answered, poll_missed = false, {}
end

function driver_init(config)
    host.set_make("VARTA")
end

-- A field whose register did not answer is left out, never sent as zero.
-- Battery and meter go out only when their power answered.
local function poll_once()
    -- ---- Battery ----

    -- Battery power: 1066, I16, W (positive=charge, negative=discharge)
    local bw_regs = probe_read(1066, 1, "holding")
    local bat_w
    if bw_regs then
        bat_w = host.decode_i16(bw_regs[1])
    end

    -- Battery SoC: 1068, U16, %
    local bsoc_regs = probe_read(1068, 1, "holding")
    local bat_soc
    if bsoc_regs then
        bat_soc = bsoc_regs[1] / 100  -- percent to fraction
    end

    -- Emit Battery telemetry
    if bat_w ~= nil then
        host.emit("battery", {
            W          = bat_w,
            SoC_nom_fract        = bat_soc,
        })
    end

    -- ---- Meter ----

    -- Grid power: 1078, I16, W (positive=import)
    local mw_regs = probe_read(1078, 1, "holding")
    local meter_w
    if mw_regs then
        meter_w = host.decode_i16(mw_regs[1])
    end

    -- Phase 1 voltage: 1080, U16 × 0.1V
    local lv_regs = probe_read(1080, 1, "holding")
    local l1_v
    if lv_regs then
        l1_v = lv_regs[1] * 0.1
    end

    -- Phase 1 current: 1081, U16 × 0.1A
    local la_regs = probe_read(1081, 1, "holding")
    local l1_a
    if la_regs then
        l1_a = la_regs[1] * 0.1
    end

    -- Emit Meter telemetry
    if meter_w ~= nil then
        host.emit("meter", {
            W    = meter_w,
            L1_V = l1_v,
            L1_A = l1_a,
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
    host.log("warn", "VARTA control not yet implemented: " .. action)
    return false
end

function driver_default_mode()
end

function driver_cleanup()
    read_failures, last_try_ms = {}, {}
    poll_answered, poll_missed = false, {}
end
