-- Local FTW vehicle telemetry. Tested against reduced tesla-key-esp32
-- v1.6.16 snapshots. No vehicle commands or live vehicle-data requests.
-- https://github.com/0Bu/tesla-key-esp32/blob/v1.6.16/docs/API.md
DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id = "tesla_ble_esp32",
  version = "0.1.1",
  name = "Tesla BLE (tesla-key-esp32)",
  manufacturer = "Tesla",
  authors = { "FTW-Tesla-BLE-ESP32 contributors" },
  protocols = { "http" },
  capabilities = { "vehicle" },
  read_only = true,
  verification_status = "experimental",
  homepage = "https://github.com/0Bu/tesla-key-esp32",
  description = "Read-only Tesla SoC and charge limit from the ESP32 cache. The charger controls charging. This driver cannot wake the car.",
}
PROTOCOL = "http"

local ACTIVE, IDLE, RETRY = 15000, 30000, 60000
local MAX_AGE_MS = 300000
local endpoint, previous, problem
local cable = {
  Charging = true, Starting = true, Complete = true, Stopped = true,
  NoPower = true, Disconnected = false,
}

local function delay(ms)
  host.set_poll_interval(ms)
  return ms
end

-- Log state transitions only. Never log the body, serial, URL or HTTP errors.
local function skip(reason, ms)
  if problem ~= reason then host.log("warn", "tesla_ble_esp32: " .. reason) end
  problem = reason
  return delay(ms or RETRY)
end

local function uint(v, max)
  return type(v) == "number" and v >= 0 and v <= max and math.floor(v) == v
end

local function address(ip)
  if type(ip) ~= "string" then return nil end
  local name, port = ip:match("^([%w%.%-]+):(%d+)$")
  if not name then name, port = ip, "80" end
  if not name:match("^[%w%.%-]+$") or not name:match("^%w") or
     not name:match("%w$") or name:find("..", 1, true) or
     #name > 253 or #port > 5 or tonumber(port) < 1 or tonumber(port) > 65535 then
    return nil
  end
  return "http://" .. name .. ":" .. port .. "/status?redact=1"
end

function driver_cleanup()
  endpoint, previous, problem = nil, nil, nil
end

function driver_init(config)
  driver_cleanup()
  config = config or {}
  local url = address(config.ip)
  local vin = type(config.vin) == "string" and config.vin:upper() or ""
  if not url or #vin ~= 17 or not vin:match("^[A-HJ-NPR-Z0-9]+$") then
    return skip("configure gateway host and vehicle VIN")
  end
  if type(host.unix_ms) ~= "function" then return skip("host.unix_ms required") end
  endpoint = url
  host.set_make("Tesla")
  host.set_sn(vin)
  if host.set_watchdog_timeout_s then host.set_watchdog_timeout_s(300) end
  delay(1000)
end

local function snapshot()
  local ok, body, err = pcall(host.http_get, endpoint)
  if not ok or err or type(body) ~= "string" or #body == 0 then return nil end
  local decoded, data = pcall(host.json_decode, body)
  if decoded and type(data) == "table" then return data end
end

-- The gateway reports age in whole seconds. Anchor a sequence once. A
-- repeated response must not slide forward with polling or rounding jitter.
local function observe(d, soc, now)
  local seq, age, up = d.charge_seq, d.charge_age_s, d.sys.uptime_s
  if not uint(up, 4294967295) or not uint(age, up) or
     not uint(seq, 4294967295) then return nil end
  local ts = now - age * 1000
  if ts <= 0 then return nil end
  local prev = previous
  if prev and up < prev.up then
    -- A real new boot cannot be older than the gap between polls.
    -- Allow two seconds for transport and whole-second rounding.
    if up * 1000 > now - prev.now + 2000 then return nil end
    prev = nil
  end
  if prev then
    if seq < prev.seq or now < prev.ts then return nil end
    if seq == prev.seq then
      if soc ~= prev.soc or age < prev.age then return nil end
      ts = math.min(prev.ts, ts)
      -- Preserve one stable timestamp across ordinary sub-second jitter.
      if prev.ts - ts <= 1000 then ts = prev.ts end
    elseif ts < prev.ts - 1000 then
      return nil
    end
  end
  local changed = not prev or seq ~= prev.seq
  previous = { now = now, seq = seq, up = up, soc = soc, ts = ts, age = age }
  return ts, changed
end

function driver_poll()
  if not endpoint then return delay(RETRY) end
  local now = host.unix_ms()
  if not uint(now, 9007199254740991) or now < 1000000000000 then
    return skip("wall clock unavailable")
  end
  local d = snapshot()
  if not d then return skip("status read failed") end
  if d.paired ~= true or d.identity_state ~= "ok" or type(d.sys) ~= "table"
      or d.sys.safe_mode == true or d.sys.runtime_state ~= "ready" then
    previous = nil
    return skip("gateway not ready or not paired")
  end
  local awake = d.link == "awake"
  local unreachable = d.link == "unreachable"
  if not unreachable and not awake and d.link ~= "asleep" and d.link ~= "idle" then
    return skip("vehicle link unavailable", IDLE)
  end
  local interval = awake and ACTIVE or IDLE
  local car = awake and type(d.vehicle) == "table" and d.vehicle or nil
  local last = type(d.last) == "table" and d.last or nil
  local soc = car and car.soc or nil
  if soc == nil and last then soc = last.soc end
  if not uint(soc, 100) or (last and last.soc ~= nil and last.soc ~= soc) then
    return skip("missing or inconsistent charge level", interval)
  end
  -- FTW can also reconstruct a cached sample from the metric timestamp.
  -- Include HTTP latency in that age, but never move the observation ahead.
  local received = host.unix_ms()
  if not uint(received, 9007199254740991) or received < now then
    return skip("wall clock changed during request")
  end
  local ts, changed = observe(d, soc, now)
  if not ts then return skip("invalid sample metadata", interval) end
  local elapsed = math.max(received - ts, d.charge_age_s * 1000)
  local live = car and car.soc == soc and elapsed <= 30000
  local out = {
    -- FTW interprets values <= 1 as fractions.
    soc = soc <= 1 and soc / 100 or soc,
    soc_observed_at_ms = ts,
    soc_fresh = live == true and changed,
    stale = unreachable or elapsed > MAX_AGE_MS,
  }
  -- Never carry the last cable, limit or current into a sleeping snapshot.
  if live then
    out.at_site = true -- fixed gateway at the charging site
    if uint(car.charge_limit, 100) and car.charge_limit > 0 then
      out.charge_limit_pct = car.charge_limit
    end
    if type(car.status) == "string" and cable[car.status] ~= nil then
      out.charging_state, out.plugged = car.status, cable[car.status]
    end
    if uint(car.amps, 1000) then out.charge_amps = car.amps end
    if uint(car.actual_amps, 1000) then out.charger_actual_current = car.actual_amps end
  end
  if host.emit_metric then host.emit_metric("vehicle_soc_age_s", elapsed / 1000, "s") end
  host.emit("vehicle", out)
  -- Gateway health and BLE reachability are independent. Never infer location.
  if unreachable then
    if problem ~= "unreachable" then
      host.log("info", "tesla_ble_esp32: vehicle unreachable, gateway online")
    end
    problem = "unreachable"
    return delay(interval)
  end
  if problem then host.log("info", "tesla_ble_esp32: status available") end
  problem = nil
  return delay(interval)
end

function driver_default_mode() end
