-- Enphase IQ Gateway (Envoy) driver
-- Emits: PV, Meter. READ-ONLY.
-- Protocol: HTTPS on the local network, firmware 7 and later
--
-- The gateway asks for a token with every reading. The system's owner makes
-- one, valid for a year, at https://entrez.enphaseenergy.com (Enphase's
-- "Access local APIs"). The driver sends only GET requests. When the token
-- runs out the gateway answers 401 and the driver says so; it warns from 30
-- days before and reports the days left as `enphase_token_days_left`.
--
-- The gateway's certificate is its own, so Core is given its fingerprint and
-- accepts no other:
--   openssl s_client -connect <ip>:443 </dev/null | \
--     openssl x509 -noout -fingerprint -sha256
--
-- Config example (config.yaml):
--   drivers:
--     - name: enphase
--       lua: drivers/enphase.lua
--       config:
--         host: "192.168.1.60"
--         token: "<token from entrez.enphaseenergy.com>"  # masked
--       capabilities:
--         http:
--           allowed_hosts: ["192.168.1.60:443"]
--           tls_pin_sha256: "<64-hex-char certificate fingerprint>"
--
-- What is read:
--   /info                  serial number and model, without a token
--   /ivp/meters            which current transformers (CTs) are in use
--   /ivp/meters/readings   their readings, live
--   /production.json       the microinverters' own sum, for a gateway with no
--                          production CT. They report every 5 to 15 minutes.
--
-- The meter is emitted only from a CT that measures the grid connection
-- ("net-consumption"). One that measures the home's use
-- ("total-consumption") is not a grid meter. Enphase batteries are not read
-- yet; the grid meter still counts what they do.
--
-- Sign convention: a CT's activePower and actEnergyDlvd are what is
-- delivered towards the home, so the grid CT already has the site's signs.
-- For production they are what the panels make, which is turned here. At
-- night the microinverters draw a few watts, which is not generation and is
-- reported as 0.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "enphase",
  name         = "Enphase IQ Gateway",
  manufacturer = "Enphase",
  version      = "0.1.0",
  protocols    = { "http" },
  capabilities = { "pv", "meter", "apicreds" },
  read_only    = true,
  description  = "Enphase microinverters and grid meter through the IQ Gateway (Envoy) on the local network. Reads only: it has no commands for the inverters or an Enphase battery.",
  setup_hint   = "Sign in at entrez.enphaseenergy.com as the system's owner and create a token. It lasts one year.",
  homepage     = "https://enphase.com",
  authors      = { "Sourceful Labs AB" },
  verification_status = "experimental",
  verification_notes = "Identity, certificate pinning and a refused token are checked against real gateways on D8.3. Readings are checked against recorded D8.3 answers only.",
  config_secrets = { "token" },
  connection_defaults = { port = 443 },
}

PROTOCOL = "http"

local POLL_MS = 10000
-- The microinverters report at most every 5 minutes.
local SLOW_POLL_MS = 60000
-- CTs are set up by an installer and then stay as they are.
local METERS_EVERY_MS = 600000
local WARN_DAYS = 30

local base_url, headers, token_expires_s
local identified
local production_eid, grid_eid, phases
local meters_read_ms
local last_reading     -- eid or "inverters" -> time of the last reading sent
local warned_day

-- A token is three parts in URL-safe base64; the middle one is JSON with the
-- time it runs out.
local function token_expiry(token)
    local body = token:match("^[^.]+%.([^.]+)%.")
    if not body then return nil end
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    local out, bits, value = {}, 0, 0
    for c in body:gmatch("[%w%-_]") do
        value = value * 64 + (alphabet:find(c, 1, true) - 1)
        bits = bits + 6
        if bits >= 8 then
            bits = bits - 8
            out[#out + 1] = string.char(math.floor(value / 2 ^ bits))
            value = value % 2 ^ bits
        end
    end
    return tonumber(table.concat(out):match('"exp"%s*:%s*(%d+)'))
end

local function check_token()
    if not token_expires_s or not host.unix_ms then return end
    local days = (token_expires_s - host.unix_ms() / 1000) / 86400
    host.emit_metric("enphase_token_days_left", math.max(0, math.floor(days)))
    local today = math.floor(days)
    if days > 0 and days < WARN_DAYS and warned_day ~= today then
        warned_day = today
        host.log("warn", string.format(
            "Enphase: the token runs out in %d days; make a new one at " ..
            "entrez.enphaseenergy.com", today))
    end
end

local function http_get(path, request_headers)
    local ok, body, err = pcall(host.http_get, base_url .. path, request_headers)
    if not ok then return nil, body end
    return body, err
end

-- get returns the decoded answer. An error ends the poll with its reason,
-- which is what the owner sees on the device.
local function get(path)
    local body, err = http_get(path, headers)
    if not body then
        if tostring(err):find("^HTTP 401") then
            error("the gateway does not accept the token; make a new one at " ..
                "entrez.enphaseenergy.com", 0)
        end
        error("no answer from the gateway: " .. tostring(err):sub(1, 120), 0)
    end
    local ok, data = pcall(host.json_decode, body)
    if not ok or type(data) ~= "table" then
        error("the gateway's answer to " .. path .. " is not JSON", 0)
    end
    return data
end

local function identify()
    local body = http_get("/info")
    local sn = body and body:match("<sn>%s*(%w+)%s*</sn>")
    if not sn then return end
    identified = true
    host.set_sn(sn)
    local model = body:match("<pn>%s*([%w%-]+)%s*</pn>")
    if model then host.set_model(model) end
end

local function find_meters()
    production_eid, grid_eid, phases = nil, nil, 1
    for _, ct in ipairs(get("/ivp/meters")) do
        if ct.state == "enabled" and ct.meteringStatus ~= "not-metering" then
            if ct.measurementType == "production" then
                production_eid = ct.eid
            elseif ct.measurementType == "net-consumption" then
                grid_eid = ct.eid
                phases = tonumber(ct.phaseCount) or 1
            end
        end
    end
    meters_read_ms = host.now_ms()
end

-- is_new is false for a reading that was sent before: the gateway goes on
-- answering with its last one when it has no newer.
local function is_new(key, time)
    if time == nil or last_reading[key] == time then return false end
    last_reading[key] = time
    return true
end

local function emit_pv(w, lifetime_wh)
    if type(w) ~= "number" then return end
    local pv = {}
    pv.w = -math.max(0, w)
    if type(lifetime_wh) == "number" and lifetime_wh > 0 then
        pv.lifetime_wh = lifetime_wh
    end
    host.emit("pv", pv)
end

local function emit_grid(reading)
    if type(reading.activePower) ~= "number" then return end
    local meter = {
        w         = reading.activePower,
        hz        = reading.freq,
        import_wh = reading.actEnergyDlvd,
        export_wh = reading.actEnergyRcvd,
    }
    -- The top-level voltage and current of a home with several phases are
    -- sums, so the phases come from the channels. The gateway always lists
    -- three and leaves those not in use at zero.
    for phase = 1, math.min(phases, 3) do
        local channel = reading.channels and reading.channels[phase]
        if channel then
            meter["l" .. phase .. "_w"] = channel.activePower
            meter["l" .. phase .. "_v"] = channel.voltage
            meter["l" .. phase .. "_a"] = channel.current
        end
    end
    host.emit("meter", meter)
end

-- The microinverters' own sum, for a gateway with no production CT.
local function poll_inverters()
    local data = get("/production.json")
    for _, source in ipairs(data.production or {}) do
        if source.type == "inverters" and source.readingTime ~= 0 and
            is_new("inverters", source.readingTime) then
            emit_pv(source.wNow, source.whLifetime)
        end
    end
end

function driver_init(config)
    local address = config and config.host
    local token = config and config.token
    if type(address) ~= "string" or address == "" then
        error("host is missing: the IQ Gateway's address", 0)
    end
    if type(token) ~= "string" or token == "" then
        error("token is missing: make one at entrez.enphaseenergy.com", 0)
    end
    token = token:gsub("%s", "")
    local port = tonumber(config.port) or 443
    base_url = "https://" .. address .. (port == 443 and "" or ":" .. port)
    headers = { Authorization = "Bearer " .. token, Accept = "application/json" }
    token_expires_s = token_expiry(token)
    identified, meters_read_ms, warned_day = false, nil, nil
    last_reading = {}
    host.set_make("Enphase")
    host.set_poll_interval(POLL_MS)
end

function driver_poll()
    if not identified then identify() end
    check_token()
    if not meters_read_ms or host.now_ms() - meters_read_ms >= METERS_EVERY_MS then
        find_meters()
    end
    if production_eid or grid_eid then
        for _, reading in ipairs(get("/ivp/meters/readings")) do
            if reading.eid == production_eid and is_new(reading.eid, reading.timestamp) then
                emit_pv(reading.activePower, reading.actEnergyDlvd)
            elseif reading.eid == grid_eid and is_new(reading.eid, reading.timestamp) then
                emit_grid(reading)
            end
        end
    end
    if production_eid then return POLL_MS end
    poll_inverters()
    return grid_eid and POLL_MS or SLOW_POLL_MS
end

function driver_command(action, power_w, cmd)
    return false
end

function driver_default_mode()
    -- Read-only; there is nothing to hand back.
end

function driver_cleanup()
    headers = nil
end
