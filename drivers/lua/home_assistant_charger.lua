-- Charger from Home Assistant (MQTT, read and control)
-- Emits: EV
-- Protocol: MQTT (one message Home Assistant publishes, one FTW publishes)
--
-- For a charger that Home Assistant already reads and steers through its
-- own integration: myenergi zappi, Easee, go-e, Wallbox, Ohme, Zaptec or any
-- other. Two automations the owner writes in Home Assistant do the mapping,
-- so FTW holds no Home Assistant token and calls no Home Assistant API.
-- docs/home-assistant-charger.md has both automations for a zappi and for
-- a charger that takes a current.
--
--   1. State. Home Assistant publishes one JSON message to state_topic every
--      10 seconds and whenever a charger entity changes.
--   2. Command. FTW publishes one JSON message to command_topic when it wants
--      the charger to do something else. The automation turns it into the
--      integration's own service calls.
--
-- The state message. Leave out, or send null for, what Home Assistant does
-- not know.
--   available     true when the charger's entities have values
--   power_w       charging power in W, positive into the car (required)
--   connected     true when a car is plugged in, false when not (required)
--   charging      true while the charger delivers
--   offered_a     the current per phase the charger is set to give now, as
--                 the integration reads it back: 0 when stopped or paused.
--                 A charger that only starts and stops sends max_a when on.
--                 FTW sees from it that the charger took its order; without
--                 it FTW knows only that the message left the box.
--   session_wh    energy this session, Wh
--   lifetime_wh   energy the charger has delivered in all, Wh
--   voltage       supply voltage, V
--   l1_a, l2_a, l3_a   current per phase, A
--   observed_at   when the integration last read the charger, Unix seconds:
--                 as_timestamp of the power sensor's last_reported. Send it
--                 for an integration that polls a cloud; FTW then knows how
--                 old the power is instead of taking it as live, and drops
--                 a reading older than 180 s. A value in milliseconds is
--                 taken as such.
--
-- The command message:
--   {"command":"set","amps":16,"phases":3,"seq":7}
--       amps 0 stops or pauses the charger. Any other value is whole amps
--       per phase, at least min_a and at most max_a.
--   {"command":"release","seq":8}
--       FTW no longer steers the charger: put back the owner's own setting.
-- seq counts up from 1 at each start of the driver. FTW publishes with QoS 0
-- and does not retain, so a broker never replays an old order.
--
-- Control. An order of power_w becomes whole amps per phase, rounded down:
--     amps = floor(power_w / (voltage * phases))
-- phases is 3 unless the installation is one-phase (config.phases = 1) and
-- at most one phase carries current, or Core asks for one phase and exactly
-- one phase carries current. A charger at rest counts as three-phase, so a
-- three-phase car never gets a one-phase sum. The result never exceeds Core's
-- max_amps_per_phase or cap_amps_per_phase or config.max_a. Below min_a it is
-- 0; an order is never rounded up.
--
-- A charger that only starts and stops (config.on_off = true, a zappi in
-- Fast and Stop) is sent max_a only when the order is at least max_a x
-- 230 V x phases and Core's caps allow max_a, and 0 otherwise. The order is
-- compared at 230 V, not at the measured voltage, so a step does not fall
-- short when the supply runs high. Give its loadpoint the steps 0 and
-- max_a x 240 V x phases (7680 W for 32 A on one phase); Core then plans
-- for the most the charger can draw.
--
-- A start/stop charger that keeps to the main fuse by itself
-- (config.own_load_balancing = true with on_off: a zappi with its own grid
-- clamp and grid limit) starts when the order and Core's caps leave at least
-- min_a, compared at 230 V. Core's order then means run: the charger sets
-- its own current, up to max_a, and lowers it when the house uses more. Core
-- still reads the site meter and stops it when the fuse is over its limit.
-- Set it only when the charger's own grid limit is at least 1 A below FTW's
-- main fuse.
--
-- A changed order is published at once. While Core keeps ordering, the
-- same order is published again when the charger has not taken it after
-- 30 s, three times at most, and the driver reports command_stalled after
-- 90 s. The count starts again whenever the charger takes the order. Once
-- it is spent, the same order returns false and publishes nothing until the
-- charger takes it or the order changes. An automation that is missing or
-- broken therefore costs four messages, not one every poll. A publish the
-- host refuses is tried again at most once a minute.
-- ev_resume and ev_start carry no order. They repeat Core's last order when
-- it is at most 30 s old. Otherwise they start at min_a (max_a for an on/off
-- charger, from a cap of min_a when it balances its own load) when the last cap Core named allows it, and publish nothing when
-- Core has named no cap in this run; Core's next order then decides. A cap
-- in the command counts too. When the cap leaves no room they return false,
-- and stop the charger if FTW left it on.
-- When a car leaves and FTW's last order left the charger on, the driver
-- stops it, so the next car waits for FTW.
-- driver_default_mode stops the charger, but only after FTW has ordered it
-- in this run; Core runs it at every start. It returns true once the
-- charger reads back 0 A, publishes again at most once a minute, and
-- returns false until then. After it, the driver resends nothing until
-- Core orders again.
-- driver_release publishes "release", for the owner's own setting, but
-- only after FTW has ordered the charger in this run.
--
-- Freshness. Home Assistant publishes every 10 s. After 90 s without a
-- usable message the driver stops emitting, so Core sees the gap instead of
-- an old reading. An integration that has lost the charger marks its
-- entities unavailable; send available false then.
--
-- Config (MQTT host/port/user live on the capability grant, not here):
--
--   drivers:
--     - name: zappi
--       lua: drivers/home_assistant_charger.lua
--       capabilities:
--         mqtt:
--           host: 192.168.1.10   # the broker Home Assistant uses
--           port: 1883
--       config:
--         state_topic: ftw/charger/zappi/state
--         command_topic: ftw/charger/zappi/command
--         max_a: 32        # the most the charger gives per phase
--         min_a: 6         # optional; the least it charges at (default 6)
--         phases: 1        # optional; 1 for a one-phase installation (default 3)
--         on_off: true     # optional; it only starts and stops (default false)
--         own_load_balancing: true  # optional, with on_off; the charger has
--                          # its own grid clamp and limit (default false)
--         make: myenergi   # optional
--         model: zappi     # optional
--         serial: "12345678"  # optional; binds the readings to one charger

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "home_assistant_charger",
  name         = "Charger (Home Assistant MQTT)",
  manufacturer = "Home Assistant",
  version      = "0.2.0",
  protocols    = { "mqtt" },
  capabilities = { "ev" },
  description  = "Any charger Home Assistant can read and steer, through two Home Assistant automations over MQTT. Reads power, cable, charging and session energy, and sets the charging current or starts and stops the charger.",
  homepage     = "https://www.home-assistant.io/integrations/mqtt/",
  authors      = { "FTW contributors" },
  tested_models = {},
  verification_status = "experimental",
  verification_notes = "Written from Home Assistant's MQTT and template documentation and tested with the Lua harness; not yet run against a charger.",
}

PROTOCOL = "mqtt"

-- File-local so host.mqtt_subscribe(state_topic) stays a static topic
-- expression for the MQTT contract tests.
local state_topic = "ftw/charger/state"
local command_topic = "ftw/charger/command"

local POLL_MS = 5000
local WATCHDOG_TIMEOUT_S = 60
-- No usable message for this long: stop emitting.
local FRESH_MS = 90000
-- The same order again after this long without the charger taking it.
local RESEND_MS = 30000
local RESEND_LIMIT = 3
-- An order not taken after this long is reported as stalled.
local STALL_MS = 90000
-- A resume reuses an order at most this old.
local ORDER_FRESH_MS = 30000
-- A stop the charger has not taken is published again after this long.
local RETRY_STOP_MS = 60000
-- Resends only while Core has sent a command within this long.
local CORE_FRESH_MS = 120000
-- An on/off charger needs an order of at least max_a x phases at this
-- voltage.
local NOMINAL_V = 230
-- A reading whose observed_at is older than this is dropped; Core gets the
-- same bound as power_max_age_s.
local OBSERVED_MAX_S = 180

local MIN_A = 6
local MAX_A = 80

-- Config.
local max_a_cfg = nil
local min_a_cfg = MIN_A
-- Both topics are set; without them FTW sends no order.
local topics_ok = false
-- A state topic is set; without it the driver reads nothing.
local state_ok = false
local phases_cfg = 3
local on_off = false
-- An on/off charger that lowers its own current to keep to the main fuse.
local own_balancing = false

-- The last usable reading, and host.millis() when it arrived.
local reading = nil
local reading_ms = nil
-- At least one message carried offered_a.
local readback_seen = false
local warned_no_readback = false

-- The order FTW last published: amps (0 = stop), when, how often.
local sent_a = nil
local sent_ms = nil
local sent_count = 0
local sent_first_ms = nil
local seq = 0
-- An order the host refused to publish, and when.
local refused_a, refused_ms = nil, nil

-- Core's last order, its phases and cap, and when Core last commanded.
local order_a, order_ms = nil, nil
local order_phases = nil
local cap_a = nil
local core_ms = nil
local resume_wait_logged = false

local ftw_wrote = false
local left_on = false
local stood_down = false
local stand_down_try_ms = nil
local unplug_try_ms = nil

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

local function num(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return nil
  end
  return v
end

local function in_range(v, lo, hi)
  v = num(v)
  if v and v >= lo and v <= hi then return v end
  return nil
end

local function bool_or_nil(v)
  if v == true or v == false then return v end
  return nil
end

-- 0..99 with two digits.
local function two(n)
  if n < 10 then return "0" .. tostring(n) end
  return tostring(n)
end

-- Days since 1970-01-01 to year, month, day (Howard Hinnant's algorithm).
local function civil_from_days(z)
  z = z + 719468
  local era = math.floor(z / 146097)
  local doe = z - era * 146097
  local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524)
    - math.floor(doe / 146096)) / 365)
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
  local mp = math.floor((5 * doy + 2) / 153)
  local d = doy - math.floor((153 * mp + 2) / 5) + 1
  local m = mp < 10 and mp + 3 or mp - 9
  if m <= 2 then y = y + 1 end
  return y, m, d
end

-- Unix seconds to RFC 3339 in UTC, whole seconds.
local function rfc3339(seconds)
  local s = math.floor(seconds)
  local days = math.floor(s / 86400)
  local rest = s - days * 86400
  local y, m, d = civil_from_days(days)
  return string.format("%04d-%s-%sT%s:%s:%sZ", y, two(m), two(d),
    two(math.floor(rest / 3600)), two(math.floor(rest / 60) % 60), two(rest % 60))
end

local function decode(payload)
  local ok, p = pcall(host.json_decode, payload)
  if ok and type(p) == "table" then return p end
  return nil
end

-- A reading Core can use: available, with power and the cable.
local function reading_from(p)
  if p.available ~= true then return nil end
  local w = in_range(p.power_w, -100, 100000)
  local connected = bool_or_nil(p.connected)
  if not w or connected == nil then return nil end
  local observed = num(p.observed_at)
  if observed and observed > 1e11 then observed = observed / 1000 end
  if observed and observed <= 0 then observed = nil end
  return {
    w           = w,
    connected   = connected,
    charging    = bool_or_nil(p.charging),
    offered_a   = in_range(p.offered_a, 0, MAX_A),
    session_wh  = in_range(p.session_wh, 0, 1e9),
    lifetime_wh = in_range(p.lifetime_wh, 0, 1e12),
    voltage     = in_range(p.voltage, 100, 300),
    l1_a        = in_range(p.l1_a, 0, MAX_A),
    l2_a        = in_range(p.l2_a, 0, MAX_A),
    l3_a        = in_range(p.l3_a, 0, MAX_A),
    observed_at = observed,
  }
end

local function fresh(now)
  return reading ~= nil and reading_ms ~= nil and now - reading_ms <= FRESH_MS
end

-- Phases that carry more than 1 A, or nil when the message gave no currents.
local function measured_phases()
  if not reading then return nil end
  local seen, loaded = false, 0
  for _, a in ipairs({ reading.l1_a, reading.l2_a, reading.l3_a }) do
    if a then
      seen = true
      if a > 1 then loaded = loaded + 1 end
    end
  end
  if not seen then return nil end
  return loaded
end

local function phases_for(cmd)
  local measured = measured_phases()
  if phases_cfg == 1 and (measured == nil or measured <= 1) then return 1 end
  if type(cmd) == "table" and cmd.phase_mode == "1p" and measured == 1 then return 1 end
  return 3
end

-- Core's per-phase cap in an order, in whole amps, or nil when it sent none.
local function order_cap(cmd)
  if type(cmd) ~= "table" then return nil end
  local cap = nil
  local m = num(cmd.max_amps_per_phase)
  if m and m > 0 then cap = m end
  local c = num(cmd.cap_amps_per_phase)
  if c and c >= 0 and (not cap or c < cap) then cap = c end
  if not cap then return nil end
  return math.floor(cap + 0.001)
end

-- The least order and cap, in amps per phase, that start an on/off charger.
local function start_a()
  return own_balancing and min_a_cfg or max_a_cfg
end

-- Whole amps per phase for a power order. Rounds down and never up; an
-- on/off charger gets all of max_a or nothing.
local function amps_for(power_w, cmd)
  power_w = num(power_w)
  if not power_w or power_w <= 0 or not max_a_cfg then return 0 end
  if type(cmd) ~= "table" then cmd = {} end
  local phases = phases_for(cmd)
  local cap = order_cap(cmd)
  if on_off then
    if power_w >= start_a() * NOMINAL_V * phases and (not cap or cap >= start_a()) then
      return max_a_cfg
    end
    return 0
  end
  local voltage = num(cmd.voltage)
  if not voltage or voltage < 100 then
    voltage = (reading and reading.voltage) or NOMINAL_V
  end
  -- 0.001 A of slack so float rounding cannot turn 6.0 into 5.
  local amps = math.floor(power_w / (voltage * phases) + 0.001)
  local limit = max_a_cfg
  if cap and cap < limit then limit = cap end
  if amps > limit then amps = limit end
  if amps < min_a_cfg then return 0 end
  return amps
end

-- The charger's read-back current matches an order of amps.
local function matches(offered, amps)
  if offered == nil then return false end
  if amps == 0 then return offered < 1 end
  if on_off then return offered >= 1 end
  return math.abs(offered - amps) < 1
end

-- The charger holds the order FTW last published.
local function taken(now)
  if sent_a == nil then return false end
  if not readback_seen then return true end
  return fresh(now) and matches(reading.offered_a, sent_a)
end

-- FTW returns nothing when it sends and an error text when it refuses; a
-- host or mock that returns true has sent it too.
local function publish(payload)
  if not topics_ok then return false, "no command_topic configured" end
  local ok, result = pcall(host.mqtt_publish, command_topic, payload)
  if not ok then return false, tostring(result) end
  if result == nil or result == true then return true end
  return false, tostring(result)
end

local function publish_set(amps, now)
  -- An order the host refused is tried again at most once a minute.
  if refused_a == amps and refused_ms and now - refused_ms < RETRY_STOP_MS then
    return false
  end
  seq = seq + 1
  local payload = string.format('{"command":"set","amps":%d,"phases":%d,"seq":%d}',
    amps, order_phases or phases_for(nil), seq)
  local ok, err = publish(payload)
  if not ok then
    host.log("warn", "home_assistant_charger: publish to " .. command_topic ..
      " failed: " .. tostring(err))
    refused_a, refused_ms = amps, now
    return false
  end
  refused_a, refused_ms = nil, nil
  if sent_a ~= amps then
    sent_count = 0
    sent_first_ms = now
  end
  sent_a, sent_ms = amps, now
  sent_count = sent_count + 1
  ftw_wrote = true
  left_on = amps > 0
  return true
end

-- Order amps (0 stops). Publishes a changed order; the poll resends the
-- same one while the count lasts. Once it is spent and the charger still
-- has not taken it, say so.
local function apply(amps, now)
  if sent_a ~= amps then return publish_set(amps, now) end
  left_on = amps > 0
  return taken(now) or sent_count <= RESEND_LIMIT
end

-- Core still steers: it has not stood down and has commanded lately.
local function steering(now)
  return not stood_down and core_ms ~= nil and now - core_ms <= CORE_FRESH_MS
end

-- The same order again while the charger has not taken it, bounded, and
-- only while Core steers.
local function resend_if_needed(now)
  if sent_a == nil or taken(now) or not steering(now) then return end
  if not fresh(now) or sent_count > RESEND_LIMIT then return end
  -- No car: the unplug stop below decides, not a resend.
  if sent_a > 0 and reading.connected == false then return end
  if sent_ms and now - sent_ms < RESEND_MS then return end
  publish_set(sent_a, now)
end

local function stalled(now)
  if sent_a == nil or not readback_seen or taken(now) or not steering(now) then return false end
  return sent_first_ms ~= nil and now - sent_first_ms >= STALL_MS
end

-- amps within Core's last cap and config.max_a: 0 when the cap leaves no
-- room for the charger's least current (start_a when on/off).
local function within_cap(amps)
  if amps <= 0 then return 0 end
  if amps > max_a_cfg then amps = max_a_cfg end
  if on_off then
    if cap_a and cap_a < start_a() then return 0 end
    return amps
  end
  if cap_a and amps > cap_a then amps = cap_a end
  amps = math.floor(amps)
  if amps < min_a_cfg then return 0 end
  return amps
end

-- A car left; if FTW left the charger on, stop it so the next car waits for
-- FTW. A stop the charger has not taken is published again after a minute.
local function stop_if_unplugged(now)
  if not reading or reading.connected ~= false or not left_on then
    unplug_try_ms = nil
    return
  end
  if unplug_try_ms and now - unplug_try_ms < RETRY_STOP_MS then return end
  unplug_try_ms = now
  if publish_set(0, now) then
    host.log("info", "home_assistant_charger: no car; stopped the charger FTW had left on")
  end
end

----------------------------------------------------------------------------
-- Driver interface
----------------------------------------------------------------------------

function driver_init(config)
  config = config or {}
  reading, reading_ms, readback_seen, warned_no_readback = nil, nil, false, false
  sent_a, sent_ms, sent_count, sent_first_ms, seq = nil, nil, 0, nil, 0
  refused_a, refused_ms = nil, nil
  order_a, order_ms, order_phases, cap_a, core_ms = nil, nil, nil, nil, nil
  resume_wait_logged = false
  ftw_wrote, left_on, stood_down = false, false, false
  stand_down_try_ms, unplug_try_ms = nil, nil
  topics_ok = false

  local has_state = type(config.state_topic) == "string" and config.state_topic ~= ""
  if has_state then
    state_topic = config.state_topic
  else
    host.log("error", "home_assistant_charger: config.state_topic required")
  end
  local has_command = type(config.command_topic) == "string" and config.command_topic ~= ""
    and config.command_topic ~= state_topic
  if has_command then
    command_topic = config.command_topic
  else
    host.log("error", "home_assistant_charger: config.command_topic required, and not the state topic")
  end
  topics_ok = has_state and has_command
  state_ok = has_state
  max_a_cfg = in_range(tonumber(config.max_a), MIN_A, MAX_A)
  if max_a_cfg then
    max_a_cfg = math.floor(max_a_cfg)
  else
    host.log("error", "home_assistant_charger: config.max_a required (6-80 A); FTW will not start the charger")
  end
  local min_a = in_range(tonumber(config.min_a), MIN_A, MAX_A)
  if min_a then min_a_cfg = math.floor(min_a + 0.999) else min_a_cfg = MIN_A end
  if max_a_cfg and min_a_cfg > max_a_cfg then min_a_cfg = max_a_cfg end
  local p = tonumber(config.phases)
  phases_cfg = (p == 1) and 1 or 3
  on_off = config.on_off == true
  own_balancing = on_off and config.own_load_balancing == true

  if type(config.make) == "string" and config.make ~= "" then
    host.set_make(config.make)
  end
  if type(config.model) == "string" and config.model ~= "" and host.set_model then
    host.set_model(config.model)
  end
  if type(config.serial) == "string" and config.serial ~= "" then
    host.set_sn(config.serial)
  end
  if host.set_watchdog_timeout_s then
    host.set_watchdog_timeout_s(WATCHDOG_TIMEOUT_S)
  end
  host.set_poll_interval(POLL_MS)
  if not state_ok then return end
  local err = host.mqtt_subscribe(state_topic)
  if type(err) == "string" and err ~= "" then
    host.log("error", "home_assistant_charger: subscribe failed: " .. err)
  else
    host.log("info", "home_assistant_charger: subscribed to " .. state_topic ..
      ", orders to " .. command_topic .. (own_balancing and " (on/off, own load balancing)" or on_off and " (on/off)" or ""))
  end
end

-- Unix seconds on the box, or nil when the host has no clock.
local function box_seconds()
  if not host.unix_ms then return nil end
  local ms = num(host.unix_ms())
  return ms and ms / 1000 or nil
end

function driver_poll()
  host.set_poll_interval(POLL_MS)
  if not state_ok then return POLL_MS end
  local now = host.millis()
  local box = box_seconds()
  local messages = host.mqtt_messages()
  if not messages then messages = {} end
  for _, msg in ipairs(messages) do
    if type(msg) == "table" and msg.topic == state_topic then
      local p = decode(msg.payload)
      local r = p and reading_from(p) or nil
      -- A reading the integration took too long ago is not live.
      if r and r.observed_at and box and box - r.observed_at > OBSERVED_MAX_S then
        r = nil
      end
      if r then
        reading, reading_ms = r, now
        if r.offered_a ~= nil then readback_seen = true end
      else
        -- Unavailable or unusable: the old reading must not stay live.
        reading, reading_ms = nil, nil
      end
    end
  end

  if not fresh(now) then
    reading, reading_ms = nil, nil
    return POLL_MS
  end

  if ftw_wrote and not readback_seen and not warned_no_readback then
    warned_no_readback = true
    host.log("warn", "home_assistant_charger: the state message has no offered_a, " ..
      "so FTW cannot see whether the charger took its order")
  end

  -- The charger holds the order: count resends and the stall from now.
  if taken(now) then
    sent_count, sent_first_ms, sent_ms = 1, now, now
  end
  resend_if_needed(now)
  stop_if_unplugged(now)

  local r = reading
  local measured = measured_phases()
  local data = {
    w               = r.w,
    connected       = r.connected,
    charging        = r.charging,
    session_wh      = r.session_wh,
    lifetime_wh     = r.lifetime_wh,
    max_a           = r.offered_a,
    dynamic_limit_a = r.offered_a,
    phases          = (measured and measured > 0) and measured or nil,
    l1_a            = r.l1_a,
    l2_a            = r.l2_a,
    l3_a            = r.l3_a,
    l1_v            = r.voltage,
    command_stalled = stalled(now),
  }
  if r.observed_at then
    local at = r.observed_at
    -- A Home Assistant clock a little ahead must not date power in the
    -- future, which Core refuses.
    if box and at > box then at = box end
    data.power_observed_at = rfc3339(at)
    data.power_max_age_s = OBSERVED_MAX_S
  end
  host.emit("ev", data)
  return POLL_MS
end

function driver_command(action, power_w, cmd)
  if action == "init" or action == "deinit" then return true end
  local now = host.millis()
  local ok
  if action == "ev_set_current" then
    core_ms = now
    local cap = order_cap(cmd)
    if cap then cap_a = cap end
    local amps = amps_for(power_w, cmd)
    order_a, order_ms = amps, now
    order_phases = phases_for(cmd)
    ok = apply(amps, now)
  elseif action == "ev_pause" then
    core_ms = now
    ok = apply(0, now)
  elseif action == "ev_resume" or action == "ev_start" then
    core_ms = now
    if not max_a_cfg then
      host.log("warn", "home_assistant_charger: no config.max_a; not starting")
      return false
    end
    local cap = order_cap(cmd)
    if cap then cap_a = cap end
    local amps
    if order_a and order_ms and now - order_ms <= ORDER_FRESH_MS then
      amps = order_a
    elseif cap_a == nil then
      -- No cap known, after a restart for example: nothing published, and
      -- Core's next order decides.
      if not resume_wait_logged then
        resume_wait_logged = true
        host.log("info", "home_assistant_charger: no fresh order and no known cap; the charger waits for Core's next order")
      end
      return true
    else
      amps = on_off and max_a_cfg or min_a_cfg
    end
    local allowed = within_cap(amps)
    if amps > 0 and allowed == 0 then
      host.log("warn", "home_assistant_charger: Core's last cap leaves no room to start; not starting")
      if sent_a and sent_a > 0 then apply(0, now) end
      return false
    end
    ok = apply(allowed, now)
  else
    host.log("warn", "home_assistant_charger: unknown action " .. tostring(action))
    return false
  end
  if ok then
    stood_down, stand_down_try_ms = false, nil
  end
  return ok
end

-- Stand down when FTW can no longer steer: stop the charger. True once the
-- charger reads back the stop, or when FTW never ordered it in this run. A
-- stop not yet taken is published again at most once a minute.
function driver_default_mode()
  if not ftw_wrote or stood_down then return true end
  local now = host.millis()
  if sent_a == 0 and taken(now) then
    stood_down, stand_down_try_ms = true, nil
    return true
  end
  if stand_down_try_ms and now - stand_down_try_ms < RETRY_STOP_MS then return false end
  stand_down_try_ms = now
  if not publish_set(0, now) then return false end
  if taken(now) then
    stood_down, stand_down_try_ms = true, nil
    return true
  end
  return false
end

-- The owner removed the driver: hand the charger back to their own setting.
function driver_release()
  -- A charger FTW never ordered in this run keeps whatever the owner set.
  if not ftw_wrote then return true end
  seq = seq + 1
  local ok, err = publish(string.format('{"command":"release","seq":%d}', seq))
  if not ok then
    host.log("warn", "home_assistant_charger: release failed: " .. tostring(err))
    return false
  end
  left_on = false
  return true
end

function driver_cleanup()
  reading, reading_ms = nil, nil
  sent_a, sent_ms = nil, nil
end
