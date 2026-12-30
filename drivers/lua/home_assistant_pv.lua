-- Solar from Home Assistant (telemetry-only, via MQTT)
-- Emits: PV
-- Protocol: MQTT (a JSON message a Home Assistant automation publishes)
--
-- For an inverter whose production Home Assistant already reads, through
-- Solarman, Modbus, SolarEdge, Fronius or any other integration. An
-- automation in Home Assistant publishes one JSON message to a topic the
-- owner picks, every 10 seconds. This driver only subscribes: FTW holds no
-- Home Assistant token, calls no Home Assistant API and sends nothing back.
-- It never commands the inverter.
--
-- The message. read_at is Unix seconds, as Home Assistant's as_timestamp
-- gives them. Send null for what Home Assistant does not know.
--   pv_w        watts the panels produce now, 0 or more. 0 when the inverter
--               is asleep at night (the sun is below the horizon); null when
--               Home Assistant has no value and the sun is up
--   read_at     when the integration last read the inverter (the sensor's
--               last_reported); null when the sensor has no value
--   total_kwh   lifetime production in kWh; null when the sensor has none
--
-- No value, not 0. A pv_w that is missing, null, negative or not a number
-- makes the driver emit nothing: a zero there would be a made-up zero.
--
-- Time of reading. The driver compares read_at with the box's clock
-- (host.unix_ms) and emits nothing for a reading older than 3 minutes. A
-- repeat of the same read_at never makes an old reading fresh, and a message
-- with an older read_at than the last one is ignored. A read_at ahead of the
-- box's clock counts as just read.
--
-- Night. An inverter that is off has no read_at. The automation then sends
-- pv_w 0 with read_at null, and the driver takes that 0 as a real zero for 3
-- minutes from the message. Every message extends it, so the automation's
-- 10 second rhythm keeps it alive and the driver stops emitting 3 minutes
-- after the last message. A pv_w above 0 with no read_at has no age and is
-- not emitted.
--
-- Sign. Home Assistant gives the production as a positive number. FTW's
-- convention is that generation is negative, so the driver emits
-- w = -pv_w. This is the one place the sign is turned.
--
-- Config (MQTT host/port/user live on the capability grant, not here):
--
--   drivers:
--     - name: sofar-ha
--       lua: drivers/home_assistant_pv.lua
--       capabilities:
--         mqtt:
--           host: 192.168.1.10   # the broker Home Assistant publishes to
--           port: 1883
--       config:
--         topic: ftw/pv/state      # optional, this is the default
--         make: SOFAR              # optional
--         model: 11KTL-X           # optional
--         serial: "SN12345678"     # optional
--
-- An example automation is in docs/home-assistant-pv.md. Publish it
-- non-retained: a retained message would replay an old reading at every
-- reconnect.
--
-- Why there is no control. This driver listens and nothing more. Curtailing
-- or throttling an inverter through Home Assistant needs a token or a second
-- automation the owner writes, and the entities differ by integration.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "home_assistant_pv",
  name         = "PV (Home Assistant MQTT)",
  manufacturer = "Home Assistant",
  version      = "0.1.0",
  protocols    = { "mqtt" },
  capabilities = { "pv" },
  read_only    = true,
  description  = "Reads a solar inverter's production from a message a Home Assistant automation publishes over MQTT. Read-only: the driver only listens and sends nothing back, so FTW cannot curtail or command the inverter through it.",
  homepage     = "https://www.home-assistant.io/integrations/mqtt/",
  authors      = { "FTW contributors" },
  tested_models = {},
  verification_status = "experimental",
}

PROTOCOL = "mqtt"

local DEFAULT_TOPIC = "ftw/pv/state"
-- File-local so host.mqtt_subscribe(topic) stays a static topic expression
-- for the MQTT contract tests.
local topic = "ftw/pv/state"

local POLL_MS            = 5000
local WATCHDOG_TIMEOUT_S = 60
-- A reading older than this is not fresh. The automation publishes every
-- 10 seconds and a Solarman sensor refreshes about every 5, with gaps of up
-- to a minute; 3 minutes covers those and still drops a stuck inverter.
local MAX_AGE_MS         = 180000

-- The last accepted message, as it will be emitted.
local last = nil
-- read_at (Unix seconds) of the last accepted message that had one.
local read_at = nil
-- host.millis() after which the last reading is older than MAX_AGE_MS.
local expires_ms = 0

local function finite(n)
  return type(n) == "number" and n == n and n > -math.huge and n < math.huge
end

local function decode(payload)
  local ok, p = pcall(host.json_decode, payload)
  if ok and type(p) == "table" then return p end
  return nil
end

-- How old a reading is on the box's clock, in ms. A clock that is behind
-- Home Assistant's must not make a reading negative-aged: it is just read.
local function age_ms(ra)
  if not host.unix_ms then return 0 end
  local box = host.unix_ms()
  if not finite(box) then return 0 end
  local age = box - ra * 1000
  if age < 0 then return 0 end
  return age
end

local function apply(p, now)
  local w = p.pv_w
  if not (finite(w) and w >= 0) then
    -- Missing, null, negative or not a number: the old value must not stay live.
    expires_ms = 0
    return
  end
  local deadline
  if finite(p.read_at) and p.read_at > 0 then
    if read_at ~= nil and p.read_at < read_at then
      return
    end
    deadline = now + MAX_AGE_MS - age_ms(p.read_at)
    if read_at ~= nil and p.read_at == read_at then
      -- A repeat of the same reading may say it is older, never younger.
      deadline = math.min(expires_ms, deadline)
    end
    read_at = p.read_at
  elseif w == 0 then
    -- The inverter is asleep and Home Assistant says 0: a real zero, with
    -- no read time to judge it by, so it lives from the message.
    deadline = now + MAX_AGE_MS
  else
    -- Production with no read time has no age.
    expires_ms = 0
    return
  end
  expires_ms = deadline
  last = { pv_w = w }
  -- A lifetime total that is missing, negative or not a number is left out.
  if finite(p.total_kwh) and p.total_kwh >= 0 then
    last.lifetime_wh = p.total_kwh * 1000
  end
end

function driver_init(config)
  config = config or {}
  last, read_at, expires_ms = nil, nil, 0
  topic = DEFAULT_TOPIC
  -- Home Assistant does not say the make; a wrong one is worse than none.
  if type(config.make) == "string" and config.make ~= "" then
    host.set_make(config.make)
  end
  if type(config.model) == "string" and config.model ~= "" and host.set_model then
    host.set_model(config.model)
  end
  if type(config.serial) == "string" and config.serial ~= "" then
    host.set_sn(config.serial)
  end
  if type(config.topic) == "string" and config.topic ~= "" then
    topic = config.topic
  end
  if host.set_watchdog_timeout_s then
    host.set_watchdog_timeout_s(WATCHDOG_TIMEOUT_S)
  end
  host.set_poll_interval(POLL_MS)
  local err = host.mqtt_subscribe(topic)
  if type(err) == "string" and err ~= "" then
    host.log("error", "home_assistant_pv: subscribe failed: " .. err)
  else
    host.log("info", "home_assistant_pv: subscribed to " .. topic .. " telemetry-only")
  end
end

function driver_poll()
  host.set_poll_interval(POLL_MS)
  local now = host.millis()
  local messages = host.mqtt_messages()
  if not messages then messages = {} end
  for _, msg in ipairs(messages) do
    if type(msg) == "table" and msg.topic == topic then
      local p = decode(msg.payload)
      if p then
        apply(p, now)
      else
        expires_ms = 0
      end
    end
  end
  -- Nothing accepted yet, or a reading past its age: emit nothing.
  if not last or now >= expires_ms then
    return POLL_MS
  end
  local out = {}
  -- Generation is negative. "+ 0" keeps a production of 0.0 from becoming
  -- negative zero.
  out.w = -last.pv_w + 0
  if last.lifetime_wh ~= nil then out.lifetime_wh = last.lifetime_wh end
  host.emit("pv", out)
  return POLL_MS
end

function driver_command()
  return false
end

function driver_default_mode()
  return true
end

function driver_cleanup()
  last, read_at, expires_ms = nil, nil, 0
  topic = DEFAULT_TOPIC
end
