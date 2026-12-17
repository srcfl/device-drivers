-- Deye microinverter driver (SUN300G3 to SUN2000G3, SUN-M80G3 and relabelled
-- ones such as Bosswerk)
-- Emits: PV. READ-ONLY.
-- Protocol: Modbus, HOLDING registers, through the Solarman logger built
-- into the inverter (port 8899)
--
-- The inverter has no Modbus TCP port of its own. Its Wi-Fi logger takes
-- Modbus frames in an envelope that names the logger's serial number, and
-- FTW Core adds that envelope when the connection has `solarman_serial`. The
-- number is on the inverter's label and in the Solarman app. Core refuses
-- every write on such a connection.
--
-- The inverter and its logger run on the panels' power. They leave the
-- network at dusk and come back at dawn, so this device is offline at night.
--
-- Config example (config.yaml):
--   drivers:
--     - name: balcony
--       lua: drivers/deye_micro.lua
--       capabilities:
--         modbus:
--           host: "192.168.1.50"
--           port: 8899
--           unit_id: 1
--           solarman_serial: 4100000000
--
-- Register map. Deye's own document (Modbus protocol V118) is not published
-- at a lasting address; these agree in two open implementations that run on
-- real units, kbialek/deye-inverter-mqtt and davidrapan/ha-solarman, and were
-- read on two 600 W inverters on 17 December 2026:
--   0        device type: 0x0004 or 0x0400 is a microinverter
--   3-7      serial number, ASCII
--   16-17    rated power, 0.1 W, low word first
--   59       state. The implementations call 4 a fault, but two inverters that
--            delivered power said 4, one with no bit set in its fault
--            registers (103-106), so it is passed on and not judged
--   63-64    energy since new, 0.1 kWh, low word first
--   73       grid voltage, 0.1 V
--   76       AC current, 0.1 A, signed
--   79       grid frequency, 0.01 Hz
--   86-87    AC output power, 0.1 W, low word first
--   90       heat sink temperature, 0.01 C, offset 1000
--   109-116  voltage (0.1 V) and current (0.1 A) of inputs 1 to 4
--
-- Sign convention: the inverter reports what it makes as positive. The site
-- convention is that generation is negative; `w` is turned here.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "deye_micro",
  name         = "Deye microinverter",
  manufacturer = "Deye",
  version      = "0.1.0",
  protocols    = { "modbus" },
  capabilities = { "pv" },
  read_only    = true,
  description  = "Deye microinverters through their built-in Solarman Wi-Fi logger. Reads only: Core sends no write through a Solarman logger. Offline at night, when the panels give no power.",
  setup_hint   = "Use port 8899, and enter the logger serial number from the inverter's label or the Solarman app.",
  homepage     = "https://www.deyeinverter.com",
  authors      = { "Sourceful Labs AB" },
  verification_status = "experimental",
  verification_notes = "Read on two 600 W inverters on 17 December 2026, with the same values as pysolarmanv5. Models with three or four inputs are not read yet.",
  connection_defaults = {
    port    = 8899,
    unit_id = 1,
  },
}

PROTOCOL = "modbus"

local POLL_MS = 10000

-- What the inverter is, read once. Nothing is reported before it has said
-- that it is a microinverter: Deye's hybrids answer at the same port, and
-- mean other things by the same registers.
local identified = false
local refused = false

-- One read holds everything, so the values belong to the same moment.
local BLOCK, BLOCK_COUNT = 59, 58

local function read(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "holding")
    if ok and regs and regs[count] ~= nil then return regs end
    return nil
end

-- The block's register `addr`.
local function at(regs, addr)
    return regs[addr - BLOCK + 1]
end

local function identify()
    local regs = read(0, 19)
    if not regs then return end
    local kind = regs[1]
    if kind ~= 0x0004 and kind ~= 0x0400 then
        refused = true
        host.log("error", string.format(
            "Deye micro: this is not a microinverter (device type 0x%04x); " ..
            "reading nothing from it", kind))
        return
    end
    identified = true
    local serial = {}
    for i = 4, 8 do
        for _, byte in ipairs({ math.floor(regs[i] / 256), regs[i] % 256 }) do
            if byte >= 33 and byte <= 126 then
                serial[#serial + 1] = string.char(byte)
            end
        end
    end
    if #serial > 0 then host.set_sn(table.concat(serial)) end
    local rated_w = host.decode_u32_le(regs[17], regs[18]) * 0.1
    if rated_w > 0 then host.set_rated_w(rated_w) end
end

function driver_init(config)
    identified, refused = false, false
    host.set_make("Deye")
    host.set_poll_interval(POLL_MS)
end

function driver_poll()
    if refused then return POLL_MS end
    if not identified then identify() end
    if not identified then return POLL_MS end

    local regs = read(BLOCK, BLOCK_COUNT)
    if not regs then return POLL_MS end

    local state = at(regs, 59)
    local pv = {
        lifetime_wh = host.decode_u32_le(at(regs, 63), at(regs, 64)) * 100,
        l1_v        = at(regs, 73) * 0.1,
        l1_a        = host.decode_i16(at(regs, 76)) * 0.1,
        hz          = at(regs, 79) * 0.01,
        temp_c      = (at(regs, 90) - 1000) * 0.01,
        status      = state,
    }
    pv.w = -host.decode_u32_le(at(regs, 86), at(regs, 87)) * 0.1
    for input = 1, 4 do
        local v = at(regs, 107 + 2 * input) * 0.1
        local a = at(regs, 108 + 2 * input) * 0.1
        -- A model with fewer inputs answers zero for the rest.
        if v > 0 then
            pv["mppt" .. input .. "_v"] = v
            pv["mppt" .. input .. "_a"] = a
            host.emit_metric("pv_mppt" .. input .. "_v", v)
            host.emit_metric("pv_mppt" .. input .. "_a", a)
        end
    end
    host.emit("pv", pv)
    host.emit_metric("inverter_temp_c", pv.temp_c)
    host.emit_metric("inverter_l1_v", pv.l1_v)
    host.emit_metric("grid_hz", pv.hz)
    host.emit_metric("inverter_status", state)
    return POLL_MS
end

function driver_command(action, power_w, cmd)
    return false
end

function driver_default_mode()
    -- Read-only; there is nothing to hand back.
end

function driver_cleanup()
    identified, refused = false, false
end
