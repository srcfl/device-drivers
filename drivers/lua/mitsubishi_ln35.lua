-- Mitsubishi MSZ-LN35 air-to-air heat pump via an M5Stack Atom CN105
-- Modbus TCP bridge. Read-only.
--
-- Emits: metrics only, via host.emit_metric. The bridge reports on/off and
-- compressor frequency, not watts, so this driver never invents hp_power_w
-- unless the owner sets rated_w. A heat pump is a load; this driver emits
-- no meter stream and does no sign conversion.
-- Control: none. FTW reads telemetry. Heating and comfort stay with Home
-- Assistant on the ESP32 bridge. The holding-register map is listed at the
-- end of this file and is not read or written.
--
-- SOURCE
--   Register map of frahlg/mitsubishi-ln35-modbus, the M5Stack Atom Lite /
--   AtomS3 Lite ESP32 CN105-to-Modbus-TCP firmware. Port 502, unit ID 1.
--   Addresses below are the firmware's own numbers: input 0 is comm_status.
--   There is no documented-minus-one offset.
--
--   Input registers (FC 04), read-only telemetry:
--     0  comm_status         uint16  0 disconnected, 1 connected, 2 stale
--     1  room_temp_c10       int16   room temperature, 0.1 °C
--     2  operating           uint16  0 idle, 1 heating or cooling
--     3  compressor_freq_hz  uint16  compressor frequency, Hz; 0 when off
--     4  active_power        uint16  0 off, 1 on
--     5  active_mode         uint16  1 Heat, 2 Dry, 3 Cool, 7 Fan, 8 Auto
--     6  active_setpoint_c10 int16   active setpoint, 0.1 °C
--     7  active_fan          uint16  0 Auto, 1 Quiet, 2 Low, 3 Med, 5 High,
--                                    6 SuperHigh
--     8  active_vane         uint16  0 Auto, 1-5 Pos 1-5, 7 Swing
--     9  active_wide_vane    uint16  1 <<, 2 <, 3 |, 4 >, 5 >>, 8 <>, 12 Swing
--    10  poll_age_s          uint16  seconds since last valid CN105 response
--    11  error_count         uint16  wrapping CN105 checksum/timeout counter
--
-- STALE DATA
--   comm_status 0 or 2, or poll_age_s above STALE_AFTER_S, means the last
--   CN105 sample is not fresh. Temperatures, mode and operating state from
--   that sample are left out. comm_status, poll_age_s and error_count still
--   go out so an operator can see the bridge.
--
-- POWER
--   active_power is on/off, not watts. hp_power_w is emitted only when the
--   owner sets config.rated_w: 0 when the unit is off, rated_w when it is
--   on. Without that figure the heating card stays hidden, which is honest.
--
-- SETUP
--   Flash the Atom with mitsubishi-ln35-modbus, wire CN105, join the LAN.
--   The indoor unit needs no Mitsubishi cloud account.
--
-- Config example (config.yaml):
--   drivers:
--     - name: mitsubishi_ln35
--       lua: drivers/mitsubishi_ln35.lua
--       config:
--         rated_w: 850          # optional; MSZ-LN35 heating input, owner's figure
--       capabilities:
--         modbus:
--           host: <bridge-ip>
--           port: 502
--           unit_id: 1

PROTOCOL = "modbus"

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "mitsubishi_ln35",
  name         = "Mitsubishi MSZ-LN35 (CN105 Modbus)",
  manufacturer = "Mitsubishi Electric",
  version      = "0.1.0",
  protocols    = { "modbus" },
  capabilities = { "heatpump" },
  read_only    = true,
  description  = "Mitsubishi MSZ-LN35 air-to-air heat pump via an M5Stack Atom CN105 Modbus TCP bridge. Read-only: room temperature, setpoint, mode, fan, vanes and compressor frequency. It is read-only because FTW reads heat-pump telemetry; heating and comfort control stay with Home Assistant on the ESP32 bridge.",
  setup_hint   = "Flash the M5Stack Atom with the CN105 Modbus TCP firmware and connect it to the indoor unit.",
  homepage     = "https://github.com/frahlg/mitsubishi-ln35-modbus",
  authors      = { "Fredrik Ahlgren" },
  tested_models = {},
  verification_status = "experimental",
  verification_notes  = "Written from the mitsubishi-ln35-modbus register map. Not yet run on an MSZ-LN35 or the Atom bridge.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

local INPUT_START    = 0
local INPUT_COUNT    = 12

local IN_COMM        = 1
local IN_ROOM        = 2
local IN_OPERATING   = 3
local IN_FREQ        = 4
local IN_POWER       = 5
local IN_MODE        = 6
local IN_SETPOINT    = 7
local IN_FAN         = 8
local IN_VANE        = 9
local IN_WIDE        = 10
local IN_AGE         = 11
local IN_ERRORS      = 12

local COMM_CONNECTED = 1
local STALE_AFTER_S  = 60
local POLL_MS        = 5000

-------------------------------------------------------------------------------
-- Bounded reads. A block that misses three polls in a row is skipped for
-- 1, 2, 4 ... polls, at most MAX_SKIP_POLLS, then tried again. The host
-- counts every failed read against the poll.
-------------------------------------------------------------------------------

local BACK_OFF_AFTER = 3
local MAX_SKIP_POLLS = 20
local read_failures = {}
local skip_until = {}
local poll_no = 0

local function probe_read(addr, count, kind)
    local key = kind .. ":" .. addr
    if skip_until[key] and poll_no < skip_until[key] then return nil end
    local ok, regs = pcall(host.modbus_read, addr, count, kind)
    if ok and regs then
        for i = 1, count do
            if regs[i] == nil then ok = false break end
        end
    end
    if ok and regs then
        if (read_failures[key] or 0) >= BACK_OFF_AFTER then
            host.log("info", "Mitsubishi LN35: " .. kind .. " " .. addr
                .. " answers again")
        end
        read_failures[key] = nil
        skip_until[key] = nil
        return regs
    end
    local failures = (read_failures[key] or 0) + 1
    read_failures[key] = failures
    if failures >= BACK_OFF_AFTER then
        local wait = 1
        for _ = 1, failures - BACK_OFF_AFTER do
            wait = wait * 2
            if wait >= MAX_SKIP_POLLS then
                wait = MAX_SKIP_POLLS
                break
            end
        end
        skip_until[key] = poll_no + 1 + wait
        if failures == BACK_OFF_AFTER then
            host.log("info", string.format(
                "Mitsubishi LN35: %s %d did not answer %d times; retrying "
                .. "less often, at most every %d polls",
                kind, addr, BACK_OFF_AFTER, MAX_SKIP_POLLS))
        end
    end
    return nil
end

local function s16(raw)
    if raw == nil then return nil end
    return host.decode_i16(raw)
end

local function temp_c(raw)
    local v = s16(raw)
    if v == nil then return nil end
    return v / 10
end

local function emit(name, value, unit)
    if value ~= nil then host.emit_metric(name, value, unit) end
end

local rated_w = nil

function driver_init(config)
    host.set_make("Mitsubishi Electric")
    host.set_model("MSZ-LN35")
    rated_w = nil
    if config and config.rated_w ~= nil then
        local w = tonumber(config.rated_w)
        if w ~= nil and w == w and w > 0 and w < math.huge then
            rated_w = w
        end
    end
    if config and config.sn and config.sn ~= "" then
        host.set_sn(config.sn)
    end
    host.log("info", "Mitsubishi LN35: read-only Modbus TCP bridge, port 502 unit 1")
end

function driver_poll()
    poll_no = poll_no + 1

    local input = probe_read(INPUT_START, INPUT_COUNT, "input")
    if not input then
        host.emit_metric("hp_poll_ok", 0, "")
        return POLL_MS
    end

    local comm = input[IN_COMM]
    local age = input[IN_AGE]
    emit("hp_comm_status", comm, "")
    emit("hp_poll_age_s", age, "s")
    emit("hp_error_count", input[IN_ERRORS], "")

    local fresh = comm == COMM_CONNECTED
        and age ~= nil and age <= STALE_AFTER_S
    if not fresh then
        host.emit_metric("hp_poll_ok", 0, "")
        if comm == 0 then
            host.set_device_fault(true, "CN105 disconnected")
        elseif comm == 2 or (age ~= nil and age > STALE_AFTER_S) then
            host.set_device_fault(true, "CN105 telemetry stale")
        end
        return POLL_MS
    end

    host.set_device_fault(false, "")
    host.emit_metric("hp_poll_ok", 1, "")

    emit("hp_indoor_temp_c", temp_c(input[IN_ROOM]), "°C")
    emit("hp_target_temp_c", temp_c(input[IN_SETPOINT]), "°C")
    emit("hp_operating", input[IN_OPERATING], "")
    emit("hp_compressor_frequency_current", input[IN_FREQ], "Hz")
    emit("hp_active_power", input[IN_POWER], "")
    emit("hp_active_mode", input[IN_MODE], "")
    emit("hp_active_fan", input[IN_FAN], "")
    emit("hp_active_vane", input[IN_VANE], "")
    emit("hp_active_wide_vane", input[IN_WIDE], "")

    -- On/off is not watts. Emit hp_power_w only from the owner's rated_w.
    if rated_w ~= nil and input[IN_POWER] ~= nil then
        if input[IN_POWER] == 0 then
            emit("hp_power_w", 0, "W")
        elseif input[IN_POWER] == 1 then
            emit("hp_power_w", rated_w, "W")
        end
    end

    return POLL_MS
end

-- Read-only: every command is refused and nothing is written.
function driver_command(action, _power_w, _cmd)
    host.log("debug", "Mitsubishi LN35: read-only, ignoring action="
        .. tostring(action))
    return false
end

-- Nothing to release: this driver never writes to the bridge.
function driver_default_mode()
end

function driver_cleanup()
    rated_w = nil
end

-- Not used by this read-only driver. Home Assistant writes these holding
-- registers on the same bridge.
--   0  power               uint16  0 off, 1 on
--   1  mode                uint16  1 Heat, 2 Dry, 3 Cool, 7 Fan, 8 Auto
--   2  setpoint_c10        int16   160-310 = 16.0-31.0 °C
--   3  fan                 uint16  0 Auto, 1 Quiet, 2 Low, 3 Med, 5 High, 6 SuperHigh
--   4  vane                uint16  0 Auto, 1-5 Pos 1-5, 7 Swing
--   5  wide_vane           uint16  1 <<, 2 <, 3 |, 4 >, 5 >>, 8 <>, 12 Swing
--   6  remote_temp_c10     int16   external room temp, 0.1 °C; 0 = internal
