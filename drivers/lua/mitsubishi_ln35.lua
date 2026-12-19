-- Mitsubishi MSZ-LN35 air-to-air heat pump via an M5Stack Atom CN105
-- Modbus TCP bridge.
--
-- Emits: metrics only, via host.emit_metric. The bridge reports on/off and
-- compressor frequency, not watts, so this driver never invents hp_power_w
-- unless the owner sets rated_w. A heat pump is a load; this driver emits
-- no meter stream and does no sign conversion.
-- Control: on. The bridge's holding registers write power, mode, setpoint,
-- fan and vanes, the same settings as the indoor unit's remote.
--
-- SOURCE
--   Register map of frahlg/mitsubishi-ln35-modbus, the M5Stack Atom Lite /
--   AtomS3 Lite ESP32 CN105-to-Modbus-TCP firmware. Port 502, unit ID 1.
--   Addresses below are the firmware's own numbers: input 0 is comm_status,
--   holding 0 is power. There is no documented-minus-one offset.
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
--   Holding registers (FC 03/06/16), read/write:
--     0  power               uint16  0 off, 1 on
--     1  mode                uint16  same codes as active_mode
--     2  setpoint_c10        int16   160-310 = 16.0-31.0 °C
--     3  fan                 uint16  same codes as active_fan
--     4  vane                uint16  same codes as active_vane
--     5  wide_vane           uint16  same codes as active_wide_vane
--     6  remote_temp_c10     int16   external room temp, 0.1 °C; 0 = internal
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
-- CONTROL
--   driver_command("heatpump", _, cmd) writes the holding registers named
--   in cmd: power, mode, setpoint_c or setpoint_c10, fan, vane, wide_vane,
--   remote_temp_c or remote_temp_c10. Values outside the map are refused.
--   driver_command("curtail") writes power 0. curtail_disable restores the
--   power the unit had before the first write of this run.
--   The first successful holding read of a run is the owner's state.
--   driver_default_mode writes that state back, and only after this driver
--   has written. A refused restore returns false and retries at most once
--   a minute.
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
  description  = "Mitsubishi MSZ-LN35 air-to-air heat pump via an M5Stack Atom CN105 Modbus TCP bridge. Reports room temperature, setpoint, mode, fan, vanes and compressor frequency, and writes the same settings the remote can.",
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
local HOLDING_START  = 0
local HOLDING_COUNT  = 7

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

local HR_POWER       = 0
local HR_MODE        = 1
local HR_SETPOINT    = 2
local HR_FAN         = 3
local HR_VANE        = 4
local HR_WIDE        = 5
local HR_REMOTE      = 6

local COMM_CONNECTED = 1
local STALE_AFTER_S  = 60
local POLL_MS        = 5000
local SETPOINT_MIN   = 160
local SETPOINT_MAX   = 310

local MODE_OK = { [1] = true, [2] = true, [3] = true, [7] = true, [8] = true }
local FAN_OK  = { [0] = true, [1] = true, [2] = true, [3] = true, [5] = true, [6] = true }
local VANE_OK = { [0] = true, [1] = true, [2] = true, [3] = true, [4] = true, [5] = true, [7] = true }
local WIDE_OK = { [1] = true, [2] = true, [3] = true, [4] = true, [5] = true, [8] = true, [12] = true }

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

local function encode_i16(v)
    v = math.floor(v)
    if v < 0 then return v + 65536 end
    return v
end

local function emit(name, value, unit)
    if value ~= nil then host.emit_metric(name, value, unit) end
end

local function write_holding(addr, value)
    local ok, err = pcall(host.modbus_write, addr, value)
    if not ok then
        return false, tostring(err)
    end
    -- FTW returns an error string on failure and nothing on success.
    if err ~= nil and err ~= true then
        return false, tostring(err)
    end
    return true
end

-------------------------------------------------------------------------------
-- Control state
-------------------------------------------------------------------------------

local rated_w = nil
local owner_holding = nil     -- snapshot before the first write of this run
local wrote_this_run = false
local WRITE_ATTEMPTS = 3
local write_failures = 0
local last_default_ms = nil

local function writes_allowed()
    return write_failures < WRITE_ATTEMPTS
end

local function note_write(ok)
    if ok then
        write_failures = 0
    else
        write_failures = write_failures + 1
    end
end

local function snapshot_holding(regs)
    if owner_holding ~= nil or regs == nil then return end
    owner_holding = {}
    for i = 1, HOLDING_COUNT do
        owner_holding[i] = regs[i]
    end
end

local function write_checked(addr, value)
    if not writes_allowed() then
        host.log("warn", "Mitsubishi LN35: holding writes refused "
            .. WRITE_ATTEMPTS .. " times; not writing until a write succeeds")
        return false
    end
    local ok, err = write_holding(addr, value)
    note_write(ok)
    if not ok then
        host.log("warn", "Mitsubishi LN35: write holding " .. addr
            .. " failed: " .. tostring(err))
        return false
    end
    wrote_this_run = true
    return true
end

local function as_int(value)
    local n = tonumber(value)
    if n == nil or n ~= n then return nil end
    return math.floor(n)
end

local function setpoint_c10_from(cmd)
    if cmd.setpoint_c10 ~= nil then
        return as_int(cmd.setpoint_c10)
    end
    if cmd.setpoint_c ~= nil then
        local c = tonumber(cmd.setpoint_c)
        if c == nil or c ~= c then return nil end
        return math.floor(c * 10 + 0.5)
    end
    return nil
end

local function remote_c10_from(cmd)
    if cmd.remote_temp_c10 ~= nil then
        return as_int(cmd.remote_temp_c10)
    end
    if cmd.remote_temp_c ~= nil then
        local c = tonumber(cmd.remote_temp_c)
        if c == nil or c ~= c then return nil end
        return math.floor(c * 10 + 0.5)
    end
    return nil
end

-------------------------------------------------------------------------------
-- Entry points
-------------------------------------------------------------------------------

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
    host.log("info", "Mitsubishi LN35: Modbus TCP bridge, port 502 unit 1")
end

function driver_poll()
    poll_no = poll_no + 1

    local input = probe_read(INPUT_START, INPUT_COUNT, "input")
    local holding = probe_read(HOLDING_START, HOLDING_COUNT, "holding")
    snapshot_holding(holding)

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

    if holding then
        emit("hp_power_set", holding[HR_POWER + 1], "")
        emit("hp_mode_set", holding[HR_MODE + 1], "")
        emit("hp_setpoint_set_c", temp_c(holding[HR_SETPOINT + 1]), "°C")
        emit("hp_fan_set", holding[HR_FAN + 1], "")
        emit("hp_vane_set", holding[HR_VANE + 1], "")
        emit("hp_wide_vane_set", holding[HR_WIDE + 1], "")
        local remote = s16(holding[HR_REMOTE + 1])
        if remote ~= nil and remote ~= 0 then
            emit("hp_remote_temp_c", remote / 10, "°C")
        end
    end

    return POLL_MS
end

function driver_command(action, _power_w, cmd)
    cmd = cmd or {}

    if action == "init" then
        return true
    elseif action == "deinit" then
        return driver_default_mode()
    elseif action == "curtail" then
        return write_checked(HR_POWER, 0)
    elseif action == "curtail_disable" then
        if owner_holding == nil then
            host.log("warn", "Mitsubishi LN35: no owner power to restore")
            return false
        end
        return write_checked(HR_POWER, owner_holding[HR_POWER + 1])
    elseif action ~= "heatpump" then
        return false
    end

    local writes = {}

    if cmd.power ~= nil then
        local power = as_int(cmd.power)
        if power ~= 0 and power ~= 1 then
            host.log("warn", "Mitsubishi LN35: refusing power "
                .. tostring(cmd.power))
            return false
        end
        writes[#writes + 1] = { HR_POWER, power }
    end

    if cmd.mode ~= nil then
        local mode = as_int(cmd.mode)
        if not MODE_OK[mode] then
            host.log("warn", "Mitsubishi LN35: refusing mode "
                .. tostring(cmd.mode))
            return false
        end
        writes[#writes + 1] = { HR_MODE, mode }
    end

    local setpoint = setpoint_c10_from(cmd)
    if cmd.setpoint_c ~= nil or cmd.setpoint_c10 ~= nil then
        if setpoint == nil or setpoint < SETPOINT_MIN or setpoint > SETPOINT_MAX then
            host.log("warn", "Mitsubishi LN35: refusing setpoint "
                .. tostring(cmd.setpoint_c or cmd.setpoint_c10))
            return false
        end
        writes[#writes + 1] = { HR_SETPOINT, encode_i16(setpoint) }
    end

    if cmd.fan ~= nil then
        local fan = as_int(cmd.fan)
        if not FAN_OK[fan] then
            host.log("warn", "Mitsubishi LN35: refusing fan "
                .. tostring(cmd.fan))
            return false
        end
        writes[#writes + 1] = { HR_FAN, fan }
    end

    if cmd.vane ~= nil then
        local vane = as_int(cmd.vane)
        if not VANE_OK[vane] then
            host.log("warn", "Mitsubishi LN35: refusing vane "
                .. tostring(cmd.vane))
            return false
        end
        writes[#writes + 1] = { HR_VANE, vane }
    end

    if cmd.wide_vane ~= nil then
        local wide = as_int(cmd.wide_vane)
        if not WIDE_OK[wide] then
            host.log("warn", "Mitsubishi LN35: refusing wide_vane "
                .. tostring(cmd.wide_vane))
            return false
        end
        writes[#writes + 1] = { HR_WIDE, wide }
    end

    local remote = remote_c10_from(cmd)
    if cmd.remote_temp_c ~= nil or cmd.remote_temp_c10 ~= nil then
        if remote == nil then
            host.log("warn", "Mitsubishi LN35: refusing remote_temp")
            return false
        end
        writes[#writes + 1] = { HR_REMOTE, encode_i16(remote) }
    end

    if #writes == 0 then
        host.log("warn", "Mitsubishi LN35: heatpump command named no setting")
        return false
    end

    -- Capture owner state before the first write if poll has not yet.
    if owner_holding == nil then
        snapshot_holding(probe_read(HOLDING_START, HOLDING_COUNT, "holding"))
    end

    for i = 1, #writes do
        if not write_checked(writes[i][1], writes[i][2]) then
            return false
        end
    end
    return true
end

function driver_default_mode()
    -- The indoor unit keeps running on its last remote settings. Safe
    -- stand-down is to put back what the owner had before this driver wrote.
    if not wrote_this_run then
        return true
    end
    if owner_holding == nil then
        return false
    end

    local now = host.millis()
    if last_default_ms ~= nil and (now - last_default_ms) < 60000
        and write_failures > 0 then
        return false
    end
    last_default_ms = now

    if not writes_allowed() then
        -- Gave up on a device that never took a write and was never
        -- successfully commanded after that: report held so the watchdog
        -- does not escalate. After a successful write, a refused restore
        -- stays false.
        if wrote_this_run then
            return false
        end
        return true
    end

    for i = 1, HOLDING_COUNT do
        local ok, err = write_holding(i - 1, owner_holding[i])
        note_write(ok)
        if not ok then
            host.log("warn", "Mitsubishi LN35: default-mode restore of holding "
                .. (i - 1) .. " failed: " .. tostring(err))
            return false
        end
    end
    wrote_this_run = false
    return true
end

function driver_cleanup()
    owner_holding = nil
    wrote_this_run = false
    write_failures = 0
    last_default_ms = nil
    rated_w = nil
end
