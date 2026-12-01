-- Solis non-hybrid string inverter driver
-- Emits: PV
-- Protocol: Modbus TCP, input registers
--
-- Sign convention (site boundary -- positive W = into site):
--   PV w is always negative because generation reduces grid import.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "solis_string",
  name         = "Solis string inverter",
  manufacturer = "Ginlong Solis",
  version      = "1.1.4",
  protocols    = { "modbus" },
  capabilities = { "pv" },
  read_only    = true,
  description  = "Solis non-hybrid PV inverters via Modbus TCP.",
  homepage     = "https://www.ginlong.com",
  authors      = { "FTW contributors" },
  tested_models = { "S5-GC", "S6-GR1P", "3P-G4", "1P-G4" },
  verification_status = "experimental",
  verification_notes = "Read-only PV driver. Awaiting field verification on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

local sn_set = false

local function set_serial_from_config(config)
    if sn_set or type(config) ~= "table" then return end

    local sn = config.serial or config.sn
    if type(sn) == "string" then
        sn = sn:gsub("^%s+", ""):gsub("%s+$", "")
        if #sn > 0 then
            host.set_sn(sn)
            sn_set = true
        end
    end
end

-- 3004-3009 hold AC power, DC power and lifetime energy. Without them there
-- is no PV reading. 3021, 3033 and 3040 add detail; a model may lack one of
-- those blocks.
local POWER_BLOCK = 3004

-- The host counts every failed modbus_read against the poll whether or not
-- Lua caught it, so a detail block this inverter does not answer -- a
-- single-MPPT model has no 3021 range worth reading -- costs a failed read on
-- every poll forever, and the stale-telemetry watchdog takes the site offline
-- while the driver goes on emitting. Ask three times, since one miss can just
-- be a slow link, then leave the block alone.
--
-- The power block is asked on every poll. When it does not answer, the
-- inverter is down -- a string inverter sleeps when the sun is gone -- and
-- the driver sends nothing, which is the truth. Version 1.1.3 gave up on it
-- after three misses like a detail block and then sent 0 W until a restart,
-- so an inverter that slept through the night read 0 W all the next day.
--
-- While the power block is down, the detail blocks are not asked, and their
-- misses are forgotten: a sleeping inverter says nothing about which blocks
-- it has. They get three fresh tries once it answers again.
local GIVE_UP_AFTER = 3
local read_failures = {}
local power_down = false

local function read_input(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "input")
    if ok and regs and regs[1] ~= nil then return regs end
    return nil
end

local function probe_detail(addr, count)
    if (read_failures[addr] or 0) >= GIVE_UP_AFTER then return nil end
    local regs = read_input(addr, count)
    if regs then
        read_failures[addr] = nil
        return regs
    end
    local failures = (read_failures[addr] or 0) + 1
    read_failures[addr] = failures
    if failures == GIVE_UP_AFTER then
        host.log("info", string.format(
            "Solis string: register %d did not answer %d times; leaving it " ..
            "alone until the inverter next goes quiet", addr, GIVE_UP_AFTER))
    end
    return nil
end

-- Each decoder returns nil when its register did not answer, never 0.
local function u16(regs, idx)
    if regs then return regs[idx] end
    return nil
end

local function i16(regs, idx)
    if regs and regs[idx] then return host.decode_i16(regs[idx]) end
    return nil
end

local function u32be(regs, idx)
    if regs and regs[idx] and regs[idx + 1] then
        return host.decode_u32_be(regs[idx], regs[idx + 1])
    end
    return nil
end

local function scale(value, factor)
    if value == nil then return nil end
    return value * factor
end

local function metric(name, value)
    if value ~= nil then host.emit_metric(name, value) end
end

function driver_init(config)
    read_failures = {}
    power_down = false
    host.set_make("Ginlong Solis")
    set_serial_from_config(config)
    host.log("info", "Solis string: driver_init")
end

function driver_poll()
    local energy_regs = read_input(POWER_BLOCK, 6)
    local ac_w = u32be(energy_regs, 1)
    if ac_w == nil then
        if not power_down then
            host.log("info", "Solis string: power registers 3004-3009 did " ..
                "not answer; sending nothing until they do")
        end
        power_down = true
        read_failures = {}
        return 5000
    end
    if power_down then
        host.log("info", "Solis string: power registers answer again")
        power_down = false
    end

    local dc_w = u32be(energy_regs, 3)
    local lifetime_wh = scale(u32be(energy_regs, 5), 1000)

    local dc_regs = probe_detail(3021, 8)
    local mppt1_v = scale(u16(dc_regs, 1), 0.1)
    local mppt1_a = scale(u16(dc_regs, 2), 0.1)
    local mppt2_v = scale(u16(dc_regs, 3), 0.1)
    local mppt2_a = scale(u16(dc_regs, 4), 0.1)
    local mppt3_v = scale(u16(dc_regs, 5), 0.1)
    local mppt3_a = scale(u16(dc_regs, 6), 0.1)
    local mppt4_v = scale(u16(dc_regs, 7), 0.1)
    local mppt4_a = scale(u16(dc_regs, 8), 0.1)

    local ac_regs = probe_detail(3033, 6)
    local l1_v = scale(u16(ac_regs, 1), 0.1)
    local l2_v = scale(u16(ac_regs, 2), 0.1)
    local l3_v = scale(u16(ac_regs, 3), 0.1)
    local l1_a = scale(u16(ac_regs, 4), 0.1)
    local l2_a = scale(u16(ac_regs, 5), 0.1)
    local l3_a = scale(u16(ac_regs, 6), 0.1)

    local status_regs = probe_detail(3040, 4)
    local mode = u16(status_regs, 1)
    local temp_c = scale(i16(status_regs, 2), 0.1)
    local hz = scale(u16(status_regs, 3), 0.01)
    local status = u16(status_regs, 4)

    -- A field whose register did not answer is nil, so it is left out.
    host.emit("pv", {
        w           = -ac_w,
        dc_w        = dc_w,
        mppt1_v     = mppt1_v,
        mppt1_a     = mppt1_a,
        mppt2_v     = mppt2_v,
        mppt2_a     = mppt2_a,
        mppt3_v     = mppt3_v,
        mppt3_a     = mppt3_a,
        mppt4_v     = mppt4_v,
        mppt4_a     = mppt4_a,
        l1_v        = l1_v,
        l2_v        = l2_v,
        l3_v        = l3_v,
        l1_a        = l1_a,
        l2_a        = l2_a,
        l3_a        = l3_a,
        hz          = hz,
        temp_c      = temp_c,
        status      = status,
        mode        = mode,
        lifetime_wh = lifetime_wh,
    })

    metric("pv_dc_w", dc_w)
    metric("pv_mppt1_v", mppt1_v)
    metric("pv_mppt1_a", mppt1_a)
    metric("pv_mppt2_v", mppt2_v)
    metric("pv_mppt2_a", mppt2_a)
    metric("pv_mppt3_v", mppt3_v)
    metric("pv_mppt3_a", mppt3_a)
    metric("pv_mppt4_v", mppt4_v)
    metric("pv_mppt4_a", mppt4_a)
    metric("inverter_l1_v", l1_v)
    metric("inverter_l2_v", l2_v)
    metric("inverter_l3_v", l3_v)
    metric("inverter_l1_a", l1_a)
    metric("inverter_l2_a", l2_a)
    metric("inverter_l3_a", l3_a)
    metric("inverter_temp_c", temp_c)
    metric("grid_hz", hz)
    metric("inverter_status", status)
    metric("inverter_mode", mode)

    return 5000
end

function driver_command(action, power_w, cmd)
    return false
end

function driver_default_mode()
    -- Read-only PV driver; nothing to put back into autonomous mode.
end

function driver_cleanup()
    sn_set = false
    read_failures = {}
    power_down = false
end
