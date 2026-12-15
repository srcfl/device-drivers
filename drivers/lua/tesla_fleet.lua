-- Tesla Vehicle Driver (Tesla Fleet API, with signed charge commands)
-- Emits: Vehicle (DerVehicle)
-- Protocol: HTTPS (Tesla Fleet API) + HTTP to a local command signer
--
-- Reads exactly as tesla_cloud does, and also starts, stops and limits the
-- car's charge. A current Tesla accepts a command only when it is signed
-- with a virtual key paired to that car. Signing takes a session handshake
-- and authenticated encryption that a sandboxed Lua driver cannot do, so
-- the driver posts its commands to a signer the owner runs on the same
-- machine: Tesla's vehicle-command proxy (pkg/proxy, or tesla-http-proxy),
-- set as command_url. The signer holds the private key; the driver never
-- sees it. Reads and token refresh go straight to Tesla, never through the
-- signer. Without command_url the driver reads and refuses every command.
--   https://github.com/teslamotors/vehicle-command
--   https://developer.tesla.com/docs/fleet-api/endpoints/vehicle-commands
--   https://developer.tesla.com/docs/fleet-api/billing-and-limits
--
-- Reading. GET /api/1/vehicles/{vin}/vehicle_data is a live call to the car
-- and a billed request; Tesla says not to poll it regularly. GET
-- /api/1/vehicles/{vin} returns the car's state without a live call and
-- is not billed. So the driver checks the state every 5 minutes and reads
-- charge_state only from a car that is already awake: every 4 minutes
-- while it charges, every 20 minutes otherwise, and not on the first check
-- after it wakes, so it does not stretch the car's own short wakes. The
-- host polls every minute; a poll between those checks sends nothing and
-- replays the last reading. A command the car took brings the next read
-- forward to READ_AFTER_COMMAND_MS, so FTW sees its effect.
--
-- Commands (driver_command):
--   charge_start / ev_start   signed charge_start. Core sends it to start a
--                             plugged-in car that waits on a live charger.
--   wake_up / ev_wake         POST /wake_up (not signed). Core asks for it
--                             when it needs a fresh reading. A wake is the
--                             dearest request Tesla bills, so it goes
--                             through host.reserve_vehicle_wake when the
--                             host has it, and at most once every
--                             WAKE_EVERY_MS otherwise.
--   charge_stop               signed charge_stop.
--   set_charging_amps         signed; cmd.amps (or cmd.charging_amps), a
--                             whole number of amps from 0 to 48. The car
--                             never draws more than its charger offers.
--   set_charge_limit          signed; cmd.percent, 50 to 100.
-- Core itself sends only charge_start and wake_up: a loadpoint's current is
-- the charger's to set. The others are for the owner and for tools that
-- call the driver directly. Every command answers true only when Tesla
-- reports result true, or when the car is already where the command would
-- put it (charge_start while charging, charge_stop while stopped). At most
-- COMMANDS_PER_HOUR commands go out in an hour; Tesla bills each one.
-- driver_default_mode writes nothing: the car keeps its own charge settings
-- and FTW holds nothing on it.
--
-- Auth is OAuth refresh_token against fleet-auth. Refresh tokens rotate and
-- are persisted via host.persist_secret. Scopes needed: openid,
-- offline_access, vehicle_device_data, vehicle_charging_cmds. The car must
-- also hold the app's virtual key: the owner opens
-- https://tesla.com/_ak/<app domain> on the phone and approves it with a key
-- card. Without it the car answers every command with an error, and the
-- driver reports false.
--
-- Which car is plugged in (FTW docs/cars.md, rule 2): as tesla_cloud. The
-- read says whether a cable is in; with the optional vehicle_location scope
-- and host.site_location it reports only the car's distance from the site,
-- never its coordinates.
--
-- Config:
--   drivers:
--     - name: tesla
--       lua: drivers/tesla_fleet.lua
--       capabilities:
--         http:
--           allowed_hosts:
--             - fleet-auth.prd.vn.cloud.tesla.com
--             - fleet-api.prd.eu.vn.cloud.tesla.com
--             - 127.0.0.1:4443          # the signer
--       config:
--         client_id: "..."
--         client_secret: "..."      # optional for some Tesla app types
--         refresh_token: "..."      # from the Fleet API auth-code exchange
--         vin: "5YJ3E1EA1KF000000"  # optional; first vehicle if omitted
--         region: eu                # na | eu | cn
--         command_url: "http://127.0.0.1:4443"  # the signer; omit to read only

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "tesla_fleet",
  name         = "Tesla Vehicle (Fleet API, signed commands)",
  manufacturer = "Tesla",
  version      = "0.1.0",
  protocols    = { "http" },
  capabilities = { "vehicle" },
  description  = "Reads a Tesla's charge level, limit, charging state and cable from Tesla's Fleet API, and starts, stops and limits its charge through Tesla's command signer (vehicle-command proxy) run on the same machine. Needs the vehicle_charging_cmds scope and the app's virtual key in the car.",
  homepage     = "https://developer.tesla.com/docs/fleet-api",
  http_hosts   = {
    "fleet-auth.prd.vn.cloud.tesla.com",
    "fleet-api.prd.na.vn.cloud.tesla.com",
    "fleet-api.prd.eu.vn.cloud.tesla.com",
    "fleet-api.prd.cn.vn.cloud.tesla.com.cn",
  },
  authors      = { "FTW contributors" },
  tested_models = { "Model Y", "Model 3" },
  verification_status = "experimental",
  config_secrets = { "client_secret", "refresh_token" },
}

PROTOCOL = "http"

-- Fixed: the POST that carries the refresh token and client secret only
-- ever goes to Tesla's auth host.
local AUTH_URL = "https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token"
local REGION_URL = {
  na = "https://fleet-api.prd.na.vn.cloud.tesla.com",
  eu = "https://fleet-api.prd.eu.vn.cloud.tesla.com",
  cn = "https://fleet-api.prd.cn.vn.cloud.tesla.com.cn",
}

-- Tesla VINs carry the model line in the fourth character.
local VIN_MODEL = {
  S = "Model S",
  ["3"] = "Model 3",
  X = "Model X",
  Y = "Model Y",
  C = "Cybertruck",
}

-- The host ignores driver_poll's return value and keeps the interval last
-- set with host.set_poll_interval, so every poll sets it. Requests to Tesla
-- are paced separately by next_request_ms.
local POLL_MS           = 60000
local CHARGING_EVERY_MS = 240000   -- charging: the car is awake anyway
local IDLE_EVERY_MS     = 1200000  -- awake, not charging: let it fall asleep
local ASLEEP_EVERY_MS   = 300000   -- state check only: free, wakes nothing
local ERROR_RETRY_MS    = 300000
local BACKOFF_MS        = 900000   -- failed token refresh or HTTP 429
-- Longer than IDLE_EVERY_MS, so an awake idle car stays listed between
-- reads. Core itself stops using a vehicle SoC 5 minutes after it was read.
local STALE_AFTER_MS    = 1500000
local WATCHDOG_TIMEOUT_S = 300

local client_id     = nil
local client_secret = nil
local refresh_token = nil
local access_token  = nil
local token_expires_at = 0
local vin           = nil
local base_url      = REGION_URL.eu
local next_request_ms = 0
-- Whether the car was online at the previous state check (nil: not
-- checked yet since start).
local was_online    = nil

-- Commands. command_url is the owner's signer; nil means read only.
local READ_AFTER_COMMAND_MS = 30000
local WAKE_EVERY_MS         = 1800000  -- without the host's wake budget
local COMMANDS_PER_HOUR     = 20
local HOUR_MS               = 3600000
local COMMAND_TIMEOUT_S     = 30       -- a signed command waits on the car
local command_url   = nil
local command_times = {}               -- host.millis() of recent commands
local wake_not_before_ms = 0

-- Logs get pasted into public issues, and a VIN identifies the owner's
-- car. Every log line therefore shows only the VIN's last four characters.
local function log(level, message)
  message = tostring(message)
  if type(vin) == "string" and #vin > 4 then
    local escaped = vin:gsub("%p", "%%%0")
    message = message:gsub(escaped, "****" .. vin:sub(-4))
  end
  host.log(level, message)
end

-- Last vendor observation. seen_ms is host.millis() of the last successful
-- charge_state read. Age is measured on that clock; Tesla's unix ms cannot
-- be compared to host.millis().
local last = {
  seen_ms                = 0,
  soc                    = nil,
  charge_limit           = nil,
  charging_state         = nil,
  time_to_full           = nil,
  charge_amps            = nil,
  charger_actual_current = nil,
  plugged                = nil,
  site_distance_m        = nil,
}
-- host.millis() before which the driver does not ask for location_data:
-- Tesla refused it (no vehicle_location scope). The owner may grant the
-- scope later, so it asks again after LOCATION_RETRY_MS.
local LOCATION_RETRY_MS = 86400000
local location_denied_until = 0

local function redact_http_err(err)
  if err == nil then return "ok" end
  return tostring(err):match("^(HTTP %d+)") or "request failed"
end

local function url_encode(s)
  return (tostring(s or ""):gsub("[^%w%-%.%_%~]", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

local function decode_json(raw)
  if raw == nil or raw == "" then return nil, "empty body" end
  local ok, data = pcall(host.json_decode, raw)
  if not ok then return nil, tostring(data) end
  if data == nil then return nil, "decode failed" end
  return data, nil
end

local function safe_http_get(url, headers)
  local ok, resp, err = pcall(host.http_get, url, headers)
  if not ok then return nil, tostring(resp) end
  return resp, err
end

local function safe_http_post(url, body, headers)
  local ok, resp, err = pcall(host.http_post, url, body, headers)
  if not ok then return nil, tostring(resp) end
  return resp, err
end

local function auth_headers()
  return {
    Authorization = "Bearer " .. (access_token or ""),
    Accept = "application/json",
  }
end

local function unwrap(decoded)
  if type(decoded) ~= "table" then return nil end
  if type(decoded.response) == "table" then
    if type(decoded.response.response) == "table" then
      return decoded.response.response
    end
    return decoded.response
  end
  return decoded
end

local function as_list(t)
  if type(t) ~= "table" then return {} end
  if t[1] ~= nil then return t end
  if type(t.vehicles) == "table" then return t.vehicles end
  return {}
end

local function persist_refresh(new_token)
  if not new_token or new_token == "" or new_token == refresh_token then
    return
  end
  refresh_token = new_token
  if not host.persist_secret then return end
  local ok, perr = host.persist_secret("refresh_token", refresh_token)
  if not ok then
    log("warn", "tesla_fleet: could not persist rotated refresh_token: " .. tostring(perr))
  end
end

local function fetch_token()
  if not refresh_token or refresh_token == "" then
    log("warn", "tesla_fleet: not connected — set refresh_token from a Tesla Fleet API auth-code exchange")
    return false
  end
  if not client_id or client_id == "" then
    log("error", "tesla_fleet: client_id required")
    return false
  end
  local body = "grant_type=refresh_token"
    .. "&client_id=" .. url_encode(client_id)
    .. "&refresh_token=" .. url_encode(refresh_token)
  if client_secret and client_secret ~= "" then
    body = body .. "&client_secret=" .. url_encode(client_secret)
  end
  local resp, err = safe_http_post(AUTH_URL, body, {
    ["Content-Type"] = "application/x-www-form-urlencoded",
    Accept = "application/json",
  })
  if err then
    log("error", "tesla_fleet: token refresh failed: " .. redact_http_err(err))
    return false
  end
  local data, derr = decode_json(resp)
  if derr or type(data) ~= "table" or not data.access_token then
    log("error", "tesla_fleet: no access_token in refresh response")
    return false
  end
  access_token = data.access_token
  local expires_in = tonumber(data.expires_in) or 28800
  token_expires_at = host.millis() + (expires_in * 1000) - 60000
  persist_refresh(data.refresh_token)
  return true
end

local function ensure_auth()
  if access_token and access_token ~= "" and host.millis() < token_expires_at then
    return true
  end
  return fetch_token()
end

-- The model comes from the VIN, not display_name: that is the name the
-- owner gave the car.
local function bind_identity(next_vin)
  if not next_vin or next_vin == "" then return end
  local s = tostring(next_vin)
  if s == vin then return end
  vin = s
  host.set_sn(vin)
  local model = VIN_MODEL[vin:sub(4, 4):upper()]
  if model and host.set_model then
    host.set_model(model)
  end
end

local function pick_vehicle(rows, want)
  if type(rows) ~= "table" then return nil end
  if want and want ~= "" then
    for i = 1, #rows do
      local row = rows[i]
      if type(row) == "table" and tostring(row.vin or "") == want then
        return row
      end
    end
    return nil
  end
  for i = 1, #rows do
    if type(rows[i]) == "table" and rows[i].vin then
      return rows[i]
    end
  end
  return nil
end

local function list_vehicles()
  local resp, err = safe_http_get(base_url .. "/api/1/vehicles", auth_headers())
  if err then return nil, err end
  local data, derr = decode_json(resp)
  if derr then return nil, derr end
  return as_list(unwrap(data)), nil
end

local function vehicle_row()
  if vin and vin ~= "" then
    local resp, err = safe_http_get(base_url .. "/api/1/vehicles/" .. vin, auth_headers())
    if not err then
      local data, derr = decode_json(resp)
      if not derr then
        local row = unwrap(data)
        if type(row) == "table" and (row.vin or row.state) then
          return row, nil
        end
      end
    end
    if err and tostring(err):match("HTTP 401") then
      return nil, err
    end
  end
  local rows, lerr = list_vehicles()
  if lerr then return nil, lerr end
  local row = pick_vehicle(rows, vin)
  if not row then
    return nil, "no matching vehicle"
  end
  return row, nil
end

local function charge_state_from(decoded)
  local root = unwrap(decoded)
  if type(root) ~= "table" then return nil end
  if type(root.charge_state) == "table" then
    return root.charge_state
  end
  if root.battery_level ~= nil then
    return root
  end
  return nil
end

local function finite(n)
  return type(n) == "number" and n == n and n > -math.huge and n < math.huge
end

-- The car's word on its cable: conn_charge_cable names the cable in the
-- port ("<invalid>" when there is none), else the charging state says it.
local function plugged_from(cs)
  local cable = cs.conn_charge_cable
  if type(cable) == "string" and cable ~= "" then
    return cable ~= "<invalid>"
  end
  if type(cs.charging_state) == "string" and cs.charging_state ~= "" then
    return cs.charging_state ~= "Disconnected"
  end
  return nil
end

-- Great-circle distance in metres.
local function distance_m(lat1, lon1, lat2, lon2)
  local r = math.pi / 180
  local dlat, dlon = (lat2 - lat1) * r, (lon2 - lon1) * r
  local a = math.sin(dlat / 2) ^ 2 +
    math.cos(lat1 * r) * math.cos(lat2 * r) * math.sin(dlon / 2) ^ 2
  return 2 * 6371000 * math.asin(math.min(1, math.sqrt(a)))
end

local function site()
  if not host.site_location then return nil end
  local lat, lon = host.site_location()
  if not finite(lat) or not finite(lon) then return nil end
  return lat, lon
end

-- The car's distance from the site, from location_data's drive_state.
local function site_distance_from(root)
  local ds = type(root) == "table" and root.drive_state
  if type(ds) ~= "table" then return nil end
  local lat, lon = tonumber(ds.latitude), tonumber(ds.longitude)
  local slat, slon = site()
  if not finite(lat) or not finite(lon) or not slat then return nil end
  if math.abs(lat) > 90 or math.abs(lon) > 180 or (lat == 0 and lon == 0) then return nil end
  return math.floor(distance_m(slat, slon, lat, lon) + 0.5)
end

-- FTW reads a vehicle soc of 1 or less as a fraction, and more as a
-- percent; FTW before 0.131 reads every value as a percent. A percent above
-- 1 means the same to both, so only 1 % or less goes as a fraction: 0.01 is
-- 1 % to a new FTW and 0.01 % to an old one, where a plain 1 would be 100 %.
local function soc_value(pct)
  if pct <= 1 then return pct / 100 end
  return pct
end

local function remember(cs, root)
  local soc = tonumber(cs.battery_level)
  if soc == nil then return false end
  last.plugged = plugged_from(cs)
  last.site_distance_m = site_distance_from(root)
  last.soc                    = soc
  last.charge_limit           = tonumber(cs.charge_limit_soc)
  last.charge_amps            = tonumber(cs.charge_amps)
  last.charger_actual_current = tonumber(cs.charger_actual_current)
  local cs_state = cs.charging_state
  if type(cs_state) ~= "string" then cs_state = nil end
  last.charging_state = cs_state
  local ttf_min = tonumber(cs.minutes_to_full_charge)
  if ttf_min == nil then
    local ttf_h = tonumber(cs.time_to_full_charge)
    if ttf_h ~= nil then ttf_min = math.floor(ttf_h * 60 + 0.5) end
  end
  last.time_to_full = ttf_min
  -- Successful vehicle_data is a new observation. Age is for failed or
  -- asleep polls that would otherwise replay this cache forever.
  last.seen_ms = host.millis()
  return true
end

-- A replay repeats the last observation with soc_fresh=false, so Core keeps
-- the time of that observation and ages it itself. Marking a replay stale
-- would drop the car from Core between two reads. After STALE_AFTER_MS the
-- driver stops emitting.
local function emit_vehicle(fresh)
  if last.soc == nil or last.seen_ms == 0 then return end
  local age = host.millis() - last.seen_ms
  if age > STALE_AFTER_MS then
    return
  end
  host.emit("vehicle", {
    soc                    = soc_value(last.soc),
    charge_limit_pct       = last.charge_limit,
    charging_state         = last.charging_state,
    time_to_full_min       = last.time_to_full,
    charge_amps            = last.charge_amps,
    charger_actual_current = last.charger_actual_current,
    plugged                = last.plugged,
    site_distance_m        = last.site_distance_m,
    stale                  = false,
    soc_fresh              = fresh,
  })
end

local function fetch_vehicle_data(with_location)
  local url = base_url .. "/api/1/vehicles/" .. vin
    .. "/vehicle_data?endpoints=charge_state"
  if with_location then
    url = url .. "%3Blocation_data"
  end
  local resp, err = safe_http_get(url, auth_headers())
  if err then return nil, nil, err end
  local decoded, derr = decode_json(resp)
  if derr then return nil, nil, derr end
  if type(decoded) == "table" and decoded.error then
    return nil, nil, tostring(decoded.error)
  end
  return charge_state_from(decoded), unwrap(decoded), nil
end

-- charge_state, with location_data when the site has a position and Tesla
-- has not refused it lately. One request either way, so the place costs
-- nothing.
local function fetch_charge_state()
  local with_location = host.millis() >= location_denied_until and site() ~= nil
  local cs, root, err = fetch_vehicle_data(with_location)
  if with_location and err and tostring(err):match("HTTP 403") then
    location_denied_until = host.millis() + LOCATION_RETRY_MS
    log("info", "tesla_fleet: no vehicle_location scope; reading charge_state alone for a day")
    cs, root, err = fetch_vehicle_data(false)
  end
  return cs, root, err
end

local function wait(ms)
  next_request_ms = host.millis() + ms
end

local function is_charging(state)
  return state == "Charging" or state == "Starting"
end

-- Commands -----------------------------------------------------------------

-- Tesla answers {"response":{"result":bool,"reason":"..."}}. The signer
-- answers the same shape, or {"error":"..."} when it could not reach or
-- authenticate to the car.
local function command_result(raw)
  local data = decode_json(raw)
  if type(data) ~= "table" then return nil, "unreadable reply" end
  local r = data.response
  if type(r) == "table" and type(r.response) == "table" then r = r.response end
  if type(r) == "table" and type(r.result) == "boolean" then
    return r.result, tostring(r.reason or "")
  end
  if data.error then return false, tostring(data.error) end
  return nil, "no result in reply"
end

-- The car already is where the command would put it.
local ALREADY = {
  charge_start = { is_charging = true },
  charge_stop  = { not_charging = true },
}

local function budget_left()
  local now = host.millis()
  local kept = {}
  for i = 1, #command_times do
    if now - command_times[i] < HOUR_MS then kept[#kept + 1] = command_times[i] end
  end
  command_times = kept
  return #command_times < COMMANDS_PER_HOUR
end

local function ready_to_command(name)
  if not vin or vin == "" then
    log("warn", "tesla_fleet: " .. name .. " before the car is known")
    return false
  end
  if not budget_left() then
    log("warn", "tesla_fleet: " .. name .. " refused: " .. COMMANDS_PER_HOUR .. " commands this hour")
    return false
  end
  if not ensure_auth() then
    log("warn", "tesla_fleet: " .. name .. " refused: no access token")
    return false
  end
  return true
end

local function signed_command(name, body)
  if not ready_to_command(name) then return false end
  command_times[#command_times + 1] = host.millis()
  local headers = auth_headers()
  headers["Content-Type"] = "application/json"
  local url = command_url .. "/api/1/vehicles/" .. vin .. "/command/" .. name
  local resp, err = safe_http_post(url, host.json_encode(body or {}), headers)
  if err then
    -- The signer answers a refusal from the car with an HTTP error and a
    -- JSON body; FTW hands it over as "HTTP <code>: <body>".
    local ok, reason = command_result(tostring(err):match("^HTTP %d+: (.*)$"))
    if ok == nil then reason = redact_http_err(err) end
    log("warn", "tesla_fleet: " .. name .. " failed: " .. tostring(reason))
    return false
  end
  local ok, reason = command_result(resp)
  if ok == false and ALREADY[name] and ALREADY[name][reason] then
    ok = true
  end
  if ok then
    log("info", "tesla_fleet: " .. name .. " accepted" .. (reason ~= "" and (" (" .. reason .. ")") or ""))
    next_request_ms = math.min(next_request_ms, host.millis() + READ_AFTER_COMMAND_MS)
    return true
  end
  log("warn", "tesla_fleet: " .. name .. " refused by the car: " .. tostring(reason))
  return false
end

local function wake()
  local now = host.millis()
  if not vin or vin == "" then return false end
  if now < wake_not_before_ms then return false end
  if host.reserve_vehicle_wake then
    local allowed, retry_ms = host.reserve_vehicle_wake()
    if not allowed then
      wake_not_before_ms = now + math.max(1000, tonumber(retry_ms) or WAKE_EVERY_MS)
      return false
    end
    wake_not_before_ms = now + math.max(1000, tonumber(retry_ms) or 90000)
  else
    wake_not_before_ms = now + WAKE_EVERY_MS
  end
  if not ensure_auth() then return false end
  local resp, err = safe_http_post(base_url .. "/api/1/vehicles/" .. vin .. "/wake_up", "",
    auth_headers())
  if err then
    log("warn", "tesla_fleet: wake_up failed: " .. redact_http_err(err))
    return false
  end
  local data = decode_json(resp)
  local row = unwrap(data)
  if type(row) ~= "table" or not row.state then
    log("warn", "tesla_fleet: wake_up: unreadable reply")
    return false
  end
  log("info", "tesla_fleet: wake_up sent; car is " .. tostring(row.state))
  -- The next state check sees the car online and reads it.
  was_online = nil
  next_request_ms = math.min(next_request_ms, now + READ_AFTER_COMMAND_MS)
  return true
end

local function whole(n, lo, hi)
  n = tonumber(n)
  if not finite(n) or n ~= math.floor(n) or n < lo or n > hi then return nil end
  return math.floor(n)
end

function driver_command(action, _, cmd)
  -- Wake goes straight to Tesla. Check read-only mode before either route
  -- can refresh a token or reserve a wake.
  if not command_url then
    log("warn", "tesla_fleet: read only. Set a valid command_url to enable commands.")
    return false
  end
  cmd = type(cmd) == "table" and cmd or {}
  if action == "wake_up" or action == "ev_wake" then
    return wake()
  end
  if action == "charge_start" or action == "ev_start" then
    return signed_command("charge_start")
  end
  if action == "charge_stop" then
    return signed_command("charge_stop")
  end
  if action == "set_charging_amps" then
    local amps = whole(cmd.amps or cmd.charging_amps, 0, 48)
    if not amps then
      log("warn", "tesla_fleet: set_charging_amps needs whole amps from 0 to 48")
      return false
    end
    return signed_command("set_charging_amps", { charging_amps = amps })
  end
  if action == "set_charge_limit" then
    local pct = whole(cmd.percent, 50, 100)
    if not pct then
      log("warn", "tesla_fleet: set_charge_limit needs a whole percent from 50 to 100")
      return false
    end
    return signed_command("set_charge_limit", { percent = pct })
  end
  log("debug", "tesla_fleet: command ignored: " .. tostring(action))
  return false
end

-- The car keeps its own settings; FTW holds nothing on it.
function driver_default_mode() end

-- Append command paths only to a base URL with a host and an optional port.
local function signer_base(url)
  if type(url) ~= "string" or url:find("[%s%c?#\\]") then return nil end
  if url:gsub("%%%x%x", ""):find("%%") then return nil end
  local authority = url:match("^https?://([^/]+)")
  if not authority then return nil end
  local name, port = authority:match("^(.+):(%d+)$")
  if port and not whole(port, 1, 65535) then return nil end
  name = name or authority
  if not name:match("^[%w_][%w_.%-]*$") and not name:match("^%[[%x.]*:[%x.:]+%]$") then
    return nil
  end
  return (url:gsub("/+$", ""))
end

function driver_init(config)
  host.set_make("Tesla")
  config = config or {}
  client_id     = config.client_id
  client_secret = config.client_secret
  refresh_token = config.refresh_token
  if config.vin and tostring(config.vin) ~= "" then
    bind_identity(config.vin)
  end
  local region = tostring(config.region or "eu"):lower()
  base_url = REGION_URL[region]
  if not base_url then
    log("warn", "tesla_fleet: unknown region " .. region .. ", using eu")
    region = "eu"
    base_url = REGION_URL.eu
  end
  next_request_ms = 0
  command_url = signer_base(config.command_url)
  if not command_url and config.command_url ~= nil and config.command_url ~= "" then
    log("error", "tesla_fleet: invalid command_url. Reading only.")
  end
  if command_url and host.set_command_timeout_s then
    host.set_command_timeout_s(COMMAND_TIMEOUT_S)
  end
  if host.set_watchdog_timeout_s then
    host.set_watchdog_timeout_s(WATCHDOG_TIMEOUT_S)
  end
  -- First poll soon; driver_poll sets POLL_MS on every path after that.
  host.set_poll_interval(500)
  if not client_id or client_id == "" or not refresh_token or refresh_token == "" then
    log("error", "tesla_fleet: client_id and refresh_token required (Fleet API auth-code exchange)")
  end
  log("info", "tesla_fleet: init region=" .. region ..
                   " vin=" .. tostring(vin or "(discover)") ..
                   (command_url and " commands via signer" or " read only (no command_url)"))
end

function driver_poll()
  host.set_poll_interval(POLL_MS)
  if not refresh_token or refresh_token == "" then
    return POLL_MS
  end
  if host.millis() < next_request_ms then
    emit_vehicle(false)
    return POLL_MS
  end

  if not ensure_auth() then
    wait(BACKOFF_MS)
    emit_vehicle(false)
    return POLL_MS
  end

  local row, err = vehicle_row()
  if err and tostring(err):match("HTTP 401") then
    token_expires_at = 0
    if ensure_auth() then
      row, err = vehicle_row()
    end
  end
  if err or type(row) ~= "table" then
    log("warn", "tesla_fleet: vehicle status: " .. redact_http_err(err))
    wait(ERROR_RETRY_MS)
    emit_vehicle(false)
    return POLL_MS
  end

  bind_identity(row.vin)
  if not vin or vin == "" then
    log("warn", "tesla_fleet: no VIN on account")
    wait(ERROR_RETRY_MS)
    return POLL_MS
  end

  local state = tostring(row.state or ""):lower()
  local online = state == "online"
  local woke_just_now = online and was_online == false
  was_online = online
  if not online then
    log("debug", "tesla_fleet: " .. vin .. " is " .. (state ~= "" and state or "unknown") ..
                      " — not calling vehicle_data")
    wait(ASLEEP_EVERY_MS)
    emit_vehicle(false)
    return POLL_MS
  end
  if woke_just_now then
    -- The car wakes briefly on its own. A live call now would keep it
    -- awake; if it is still online at the next check, it is in use.
    log("debug", "tesla_fleet: " .. vin .. " just woke — reading at the next check")
    wait(ASLEEP_EVERY_MS)
    emit_vehicle(false)
    return POLL_MS
  end

  local cs, root, ferr = fetch_charge_state()
  if ferr and tostring(ferr):match("HTTP 401") then
    token_expires_at = 0
    if ensure_auth() then
      cs, root, ferr = fetch_charge_state()
    end
  end
  if ferr then
    local es = tostring(ferr)
    if es:match("HTTP 408") or es:match("vehicle unavailable") then
      log("debug", "tesla_fleet: vehicle_data unavailable (asleep)")
      wait(ASLEEP_EVERY_MS)
    elseif es:match("HTTP 429") then
      log("warn", "tesla_fleet: rate limited")
      wait(BACKOFF_MS)
    else
      log("warn", "tesla_fleet: vehicle_data: " .. redact_http_err(ferr))
      wait(ERROR_RETRY_MS)
    end
    emit_vehicle(false)
    return POLL_MS
  end
  if type(cs) ~= "table" or not remember(cs, root) then
    log("debug", "tesla_fleet: no battery_level in charge_state")
    wait(IDLE_EVERY_MS)
    emit_vehicle(false)
    return POLL_MS
  end

  if is_charging(last.charging_state) then
    wait(CHARGING_EVERY_MS)
  else
    wait(IDLE_EVERY_MS)
  end
  log("info", "tesla_fleet: emit soc=" .. tostring(last.soc) ..
                   " limit=" .. tostring(last.charge_limit) ..
                   " state=" .. tostring(last.charging_state))
  emit_vehicle(true)
  return POLL_MS
end

function driver_cleanup()
  last.seen_ms                = 0
  last.soc                    = nil
  last.charge_limit           = nil
  last.charging_state         = nil
  last.time_to_full           = nil
  last.charge_amps            = nil
  last.charger_actual_current = nil
  last.plugged                = nil
  last.site_distance_m        = nil
  location_denied_until       = 0
  access_token                = nil
  token_expires_at            = 0
  next_request_ms             = 0
  was_online                  = nil
  vin                         = nil
  command_url                 = nil
  command_times               = {}
  wake_not_before_ms          = 0
end
