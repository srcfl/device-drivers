-- myenergi zappi, through myenergi's cloud API
-- Emits: EV
-- Protocol: HTTPS to myenergi's servers, HTTP Digest sign-in
--
-- A zappi has no local API. myenergi's app and every third-party tool talk
-- to it through myenergi's servers. myenergi gives each owner an API key and
-- says the API is not officially supported:
--   https://support.myenergi.com/hc/en-gb/articles/5069627351185
-- The paths and fields below were decoded by the community. The sources
-- are the MIT-licensed pymyenergi (https://github.com/CJNE/pymyenergi,
-- pymyenergi/connection.py and zappi.py, read at 0.2.3) and the notes in
-- https://github.com/twonk/MyEnergi-App-Api. Charge modes are explained in
--   https://support.myenergi.com/hc/en-gb/articles/360020720298
--
-- Sign-in. HTTP Digest (MD5, qop=auth). The user name is the hub serial; a
-- zappi with its own Wi-Fi is its own hub. The password is the API key from
-- myaccount.myenergi.com (Products, Advanced, Generate new API key). The
-- host has no MD5, so the driver carries one, on 16-bit halves so that the
-- same arithmetic is exact on FTW's 64-bit floats and on 32-bit Lua.
--
-- Server. The first request goes to director.myenergi.net. Its reply header
-- X_MYENERGI-asn names the server that holds this hub, such as
-- s18.myenergi.net; every later request goes there. FTW reaches only hosts
-- the driver or its config names: director.myenergi.net and
-- s18.myenergi.net are declared below, and a hub on another server needs
-- `host: sNN.myenergi.net` in the config. The driver logs that name when
-- it is missing.
--
-- Read: GET /cgi-jstatus-Z<serial> gives {"zappi":[{...}]}.
--   sno   serial              fwv  firmware
--   div   power to the car, W (the zappi's own CT)
--   pst   cable: A none, B1 car connected, B2 waiting for car, C1 ready,
--         C2 charging, F fault
--   sta   1 paused, 3 charging, 4 boosting, 5 complete
--   zmo   mode: 1 Fast, 2 Eco, 3 Eco+, 4 Stopped
--   che   energy this session, kWh
--   vol   supply voltage; pymyenergi divides by 10, other replies show
--         volts. Above 1000 the driver divides by 10.
--   dat, tim   the zappi's date and time in its last report to myenergi
-- The cloud keeps answering with the last report when a zappi drops off its
-- network. The driver emits only after it has seen dat and tim move, and
-- stops when they stay the same for 5 minutes, or when a reply has none.
-- That rests on the zappi reporting at least every few minutes, which the
-- sources do not state; a field run must confirm it.
--
-- Control. The API sets a mode, not a current:
--   GET /cgi-zappi-mode-Z<serial>-<mode>-0-0-0000, reply {"status":0} when
--   myenergi takes it.
-- Fast charges at the zappi's full current, which is max_a in the config
-- (32 A unless the installer set it lower). So the driver starts and stops:
-- Fast only when Core's order is at least max_a x 230 V x phases and
-- Core's caps allow max_a, and Stopped otherwise. The order is compared at
-- 230 V, not at the measured voltage, so a step does not fall short when
-- the supply runs high. Give the loadpoint the steps 0 and max_a x 240 V x
-- phases (7680 W for 32 A on one phase); Core then plans for the most the
-- zappi can draw.
-- A zappi with its own grid clamp and grid limit lowers its current by
-- itself when the house uses more. With own_load_balancing = true it starts
-- when the order and Core's caps leave at least 6 A per phase; Core's order
-- then means run. Core still reads the site meter and stops the zappi when
-- the fuse is over its limit. Set it only when the zappi's grid limit is at
-- least 1 A below FTW's main fuse. Eco and Eco+ follow the zappi's own grid
-- clamp, so FTW never uses them; it only hands them back.
--
-- ev_resume and ev_start carry no order. They repeat Core's last order
-- when it is at most 30 s old. Otherwise they start Fast when the last cap
-- Core named allows max_a (6 A with own_load_balancing), and write nothing when Core has named no cap in
-- this run; Core's next order then decides. Under a lower cap they
-- return false, and stop the zappi if FTW left it in Fast.
--
-- A changed order is written at once. While Core keeps ordering, the same
-- order is written again when zmo has not followed after 60 s, three times
-- at most, and the driver reports command_stalled after 120 s. The count
-- starts again whenever zmo follows. Once it is spent, the same order
-- returns false and writes nothing until zmo follows or the order changes.
-- A write myenergi refuses is tried again at most once a minute. The API's write
-- is a GET, so the driver writes only from Core's commands, its
-- stand-down, its release and the stop below, and never in a run where
-- FTW has not ordered the zappi.
-- When a car leaves and FTW's order has the zappi in Fast, the driver
-- stops it, so the next car waits for FTW.
-- driver_default_mode sets Stopped, but only after FTW has ordered the
-- zappi in this run. It returns true when myenergi takes the write, and
-- tries again at most once a minute. After it, the driver resends nothing
-- until Core orders again.
-- driver_release acts only after FTW has ordered the zappi in this run. It
-- puts back Eco or Eco+ when the zappi was in one of them at the start, and
-- release_mode otherwise: FTW itself writes Fast and Stopped, so either
-- mode at the start may be FTW's own from an earlier run.
--
-- Config example:
--   drivers:
--     - name: zappi
--       lua: drivers/myenergi_zappi.lua
--       capabilities:
--         http: {}
--       config:
--         hub_serial: "12345678"   # the hub's serial, or the zappi's own
--         api_key: "..."           # from myaccount.myenergi.com
--         serial: "16000000"       # optional; the zappi, when the hub has several
--         max_a: 32                # optional; the zappi's full current (default 32)
--         phases: 1                # optional; 3 for a three-phase zappi (default 1)
--         own_load_balancing: true # optional; the zappi has its own grid clamp
--                                  # and grid limit (default false)
--         release_mode: "Eco+"     # optional; Fast, Eco or Eco+ (default Eco+)
--         host: s18.myenergi.net   # only when the hub is on another server

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "myenergi_zappi",
  name         = "myenergi zappi",
  manufacturer = "myenergi",
  version      = "0.2.0",
  protocols    = { "http" },
  capabilities = { "ev" },
  description  = "myenergi zappi through myenergi's cloud API, with the hub serial and an API key. Reads power, cable, charging and session energy. myenergi's API sets a charge mode, not a current, so FTW starts the zappi in Fast at its full current and stops it.",
  homepage     = "https://myenergi.com",
  http_hosts   = { "director.myenergi.net", "s18.myenergi.net" },
  authors      = { "FTW contributors" },
  tested_models = { "zappi" },
  verification_status = "experimental",
  verification_notes = "Written from pymyenergi and myenergi's support pages and tested with the Lua harness; not yet run against a zappi.",
  config_secrets = { "api_key" },
}

PROTOCOL = "http"

-- The first server every request goes to.
local DIRECTOR_URL = "https://director.myenergi.net"
local POLL_MS = 15000
local RETRY_MS = 60000
local AUTH_RETRY_MS = 300000
-- dat and tim unchanged for this long: the zappi is lost.
local LOST_MS = 300000
local RESEND_MS = 60000
local RESEND_LIMIT = 3
local STALL_MS = 120000
local RETRY_STOP_MS = 60000
-- A resume repeats an order at most this old.
local ORDER_FRESH_MS = 30000
-- Resends only while Core has sent a command within this long.
local CORE_FRESH_MS = 120000
-- Fast needs an order of at least max_a (6 A when the zappi balances its own
-- load) x phases at this voltage.
local NOMINAL_V = 230

local MODE_FAST, MODE_ECO, MODE_ECO_PLUS, MODE_STOP = 1, 2, 3, 4
local MODE_NAMES = { [1] = "Fast", [2] = "Eco", [3] = "Eco+", [4] = "Stopped" }
local MODE_BY_NAME = { Fast = 1, Eco = 2, ["Eco+"] = 3 }

----------------------------------------------------------------------------
-- MD5 (RFC 1321) on 32-bit words held as two 16-bit halves
----------------------------------------------------------------------------

local NIB_AND, NIB_OR, NIB_XOR = {}, {}, {}
for a = 0, 15 do
  for b = 0, 15 do
    local r_and, r_or, r_xor, bit, x, y = 0, 0, 0, 1, a, b
    for _ = 1, 4 do
      local xb, yb = x % 2, y % 2
      if xb == 1 and yb == 1 then r_and = r_and + bit end
      if xb == 1 or yb == 1 then r_or = r_or + bit end
      if xb ~= yb then r_xor = r_xor + bit end
      x = math.floor(x / 2)
      y = math.floor(y / 2)
      bit = bit * 2
    end
    NIB_AND[a * 16 + b], NIB_OR[a * 16 + b], NIB_XOR[a * 16 + b] = r_and, r_or, r_xor
  end
end

local POW2 = {}
for i = 0, 16 do POW2[i] = math.floor(2 ^ i) end

local function op16(t, a, b)
  local r, m = 0, 1
  for _ = 1, 4 do
    r = r + t[(a % 16) * 16 + (b % 16)] * m
    -- One assignment per line: gopher-lua mixes up registers in a
    -- multiple assignment of calls to parameters inside a loop.
    a = math.floor(a / 16)
    b = math.floor(b / 16)
    m = m * 16
  end
  return r
end

local function add32(ah, al, bh, bl)
  local l = al + bl
  return (ah + bh + math.floor(l / 65536)) % 65536, l % 65536
end

-- gopher-lua (FTW's Lua) gets a swap such as h, l = l, h wrong, so every
-- exchange below goes through a temporary.
local function rotl32(h, l, s)
  if s >= 16 then
    local t = h
    h = l
    l = t
    s = s - 16
  end
  if s == 0 then return h, l end
  local p = POW2[s]
  local q = POW2[16 - s]
  local nh = (h % q) * p + math.floor(l / q)
  local nl = (l % q) * p + math.floor(h / q)
  return nh, nl
end

local K_HEX = "d76aa478e8c7b756242070dbc1bdceeef57c0faf4787c62aa8304613fd469501" ..
  "698098d88b44f7afffff5bb1895cd7be6b901122fd987193a679438e49b40821" ..
  "f61e2562c040b340265e5a51e9b6c7aad62f105d02441453d8a1e681e7d3fbc8" ..
  "21e1cde6c33707d6f4d50d87455a14eda9e3e905fcefa3f8676f02d98d2a4c8a" ..
  "fffa39428771f6816d9d6122fde5380ca4beea444bdecfa9f6bb4b60bebfbc70" ..
  "289b7ec6eaa127fad4ef308504881d05d9d4d039e6db99e51fa27cf8c4ac5665" ..
  "f4292244432aff97ab9423a7fc93a039655b59c38f0ccc92ffeff47d85845dd1" ..
  "6fa87e4ffe2ce6e0a30143144e0811a1f7537e82bd3af2352ad7d2bbeb86d391"
local KH, KL = {}, {}
for i = 0, 63 do
  KH[i] = tonumber(K_HEX:sub(i * 8 + 1, i * 8 + 4), 16)
  KL[i] = tonumber(K_HEX:sub(i * 8 + 5, i * 8 + 8), 16)
end
local SHIFT = { [0] = 7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21 }

local function md5(msg)
  local len = #msg
  local bits = len * 8
  local tail = { msg, string.char(128) }
  local pad = (55 - len) % 64
  tail[#tail + 1] = string.rep(string.char(0), pad)
  tail[#tail + 1] = string.char(bits % 256, math.floor(bits / 256) % 256,
    math.floor(bits / 65536) % 256, math.floor(bits / 16777216) % 256, 0, 0, 0, 0)
  local data = table.concat(tail)

  local h0h, h0l, h1h, h1l = 0x6745, 0x2301, 0xefcd, 0xab89
  local h2h, h2l, h3h, h3l = 0x98ba, 0xdcfe, 0x1032, 0x5476
  local MH, ML = {}, {}
  for block = 0, #data / 64 - 1 do
    for j = 0, 15 do
      local b0, b1, b2, b3 = data:byte(block * 64 + j * 4 + 1, block * 64 + j * 4 + 4)
      MH[j], ML[j] = b2 + b3 * 256, b0 + b1 * 256
    end
    local ah, al, bh, bl, ch, cl, dh, dl = h0h, h0l, h1h, h1l, h2h, h2l, h3h, h3l
    for i = 0, 63 do
      local fh, fl, g
      if i < 16 then
        fh = op16(NIB_OR, op16(NIB_AND, bh, ch), op16(NIB_AND, 65535 - bh, dh))
        fl = op16(NIB_OR, op16(NIB_AND, bl, cl), op16(NIB_AND, 65535 - bl, dl))
        g = i
      elseif i < 32 then
        fh = op16(NIB_OR, op16(NIB_AND, bh, dh), op16(NIB_AND, ch, 65535 - dh))
        fl = op16(NIB_OR, op16(NIB_AND, bl, dl), op16(NIB_AND, cl, 65535 - dl))
        g = (5 * i + 1) % 16
      elseif i < 48 then
        fh = op16(NIB_XOR, op16(NIB_XOR, bh, ch), dh)
        fl = op16(NIB_XOR, op16(NIB_XOR, bl, cl), dl)
        g = (3 * i + 5) % 16
      else
        fh = op16(NIB_XOR, ch, op16(NIB_OR, bh, 65535 - dh))
        fl = op16(NIB_XOR, cl, op16(NIB_OR, bl, 65535 - dl))
        g = (7 * i) % 16
      end
      local th, tl = add32(ah, al, fh, fl)
      th, tl = add32(th, tl, KH[i], KL[i])
      th, tl = add32(th, tl, MH[g], ML[g])
      th, tl = rotl32(th, tl, SHIFT[math.floor(i / 16) * 4 + i % 4])
      ah = dh
      al = dl
      dh = ch
      dl = cl
      ch = bh
      cl = bl
      bh, bl = add32(bh, bl, th, tl)
    end
    h0h, h0l = add32(h0h, h0l, ah, al)
    h1h, h1l = add32(h1h, h1l, bh, bl)
    h2h, h2l = add32(h2h, h2l, ch, cl)
    h3h, h3l = add32(h3h, h3l, dh, dl)
  end
  local out = {}
  for _, w in ipairs({ h0l, h0h, h1l, h1h, h2l, h2h, h3l, h3h }) do
    out[#out + 1] = string.format("%02x%02x", w % 256, math.floor(w / 256))
  end
  return table.concat(out)
end

----------------------------------------------------------------------------
-- State
----------------------------------------------------------------------------

local hub_serial, api_key = nil, nil
local serial = nil            -- the zappi's serial, from config or the first reply
local base_url = nil          -- https:// and the server that holds this hub
local configured_url = nil
local max_a = 32
local phases_cfg = 1
local own_balancing = false   -- the zappi lowers its own current for the fuse
local release_mode = MODE_ECO_PLUS

local challenge = nil         -- the server's last Digest challenge
local nc = 0
local cnonce_seq = 0
local wait_until_ms = 0       -- no request before this, after a failure

local status = nil            -- the last usable zappi status
local stamp, stamp_ms = nil, nil   -- dat .. tim and when it last changed
local owner_mode = nil        -- zmo when the driver started, before any write

local sent_mode, sent_ms, sent_count, sent_first_ms = nil, nil, 0, nil
-- A mode myenergi refused, and when.
local refused_mode, refused_ms = nil, nil
-- Core's last order (Fast or Stopped) and when; when Core last commanded.
local order_mode, order_ms, core_ms = nil, nil, nil
local resume_wait_logged = false
local warned_no_stamp = false
local ftw_wrote = false
local stood_down = false
local stand_down_try_ms = nil
local unplug_try_ms = nil
local identity_set = false

----------------------------------------------------------------------------
-- HTTP with Digest
----------------------------------------------------------------------------

local function num(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return nil
  end
  return v
end

-- A serial as digits, from a JSON number or a string.
local function sn_of(v)
  if type(v) == "string" and v:match("^%d+$") then return v end
  v = num(v)
  if v and v >= 0 and v == math.floor(v) then return string.format("%d", v) end
  return nil
end

local function parse_challenge(header)
  if type(header) ~= "string" then return nil end
  local digest = header:match("[Dd]igest%s+(.*)")
  if not digest then return nil end
  local c = {}
  for k, v in digest:gmatch('(%w+)%s*=%s*"([^"]*)"') do c[k:lower()] = v end
  for k, v in digest:gmatch('(%w+)%s*=%s*([^",%s]+)') do
    if c[k:lower()] == nil then c[k:lower()] = v end
  end
  if not c.nonce or not c.realm then return nil end
  return c
end

local function authorization(method, uri)
  local c = challenge
  local ha1 = md5(hub_serial .. ":" .. c.realm .. ":" .. api_key)
  local ha2 = md5(method .. ":" .. uri)
  local parts = {
    string.format('username="%s"', hub_serial),
    string.format('realm="%s"', c.realm),
    string.format('nonce="%s"', c.nonce),
    string.format('uri="%s"', uri),
  }
  local response
  if c.qop and c.qop:find("auth", 1, true) then
    nc = nc + 1
    cnonce_seq = cnonce_seq + 1
    local ncs = string.format("%08x", nc)
    local cnonce = md5(tostring(host.millis()) .. ":" .. cnonce_seq):sub(1, 16)
    response = md5(ha1 .. ":" .. c.nonce .. ":" .. ncs .. ":" .. cnonce .. ":auth:" .. ha2)
    parts[#parts + 1] = "qop=auth"
    parts[#parts + 1] = "nc=" .. ncs
    parts[#parts + 1] = string.format('cnonce="%s"', cnonce)
  else
    response = md5(ha1 .. ":" .. c.nonce .. ":" .. ha2)
  end
  parts[#parts + 1] = string.format('response="%s"', response)
  if c.opaque then parts[#parts + 1] = string.format('opaque="%s"', c.opaque) end
  parts[#parts + 1] = "algorithm=MD5"
  return "Digest " .. table.concat(parts, ", ")
end

-- GET a path on server. Answers a Digest challenge once. Returns the
-- reply table, or nil, a reason and the status.
local function get(base, path)
  for attempt = 1, 2 do
    local headers = { Accept = "application/json" }
    if challenge then headers.Authorization = authorization("GET", path) end
    local ok, res, err = pcall(host.http_request,
      { method = "GET", url = base .. path, headers = headers })
    if not ok then return nil, tostring(res) end
    if type(res) ~= "table" then return nil, tostring(err or "no reply") end
    local code = num(res.status) or 0
    if code == 401 then
      local fresh = parse_challenge(res.headers and res.headers["www-authenticate"])
      if not fresh or attempt == 2 then return nil, "sign-in refused", 401 end
      challenge, nc = fresh, 0
    elseif code >= 200 and code < 300 then
      return res
    else
      return nil, "HTTP " .. tostring(code), code
    end
  end
  return nil, "sign-in refused", 401
end

local function get_json(path)
  local res, err, code = get(base_url or DIRECTOR_URL, path)
  if not res then return nil, err, code end
  if not base_url then
    local asn = res.headers and res.headers["x_myenergi-asn"]
    if type(asn) == "string" and asn:match("^[%w%-%.]+$") and asn ~= "undefined" then
      base_url = "https://" .. asn
      host.log("info", "myenergi_zappi: this hub is on " .. asn)
    else
      base_url = DIRECTOR_URL
    end
  end
  local ok, data = pcall(host.json_decode, res.body or "")
  if not ok or type(data) ~= "table" then return nil, "reply is not JSON" end
  return data
end

local function note_failure(err, code, now)
  local text = tostring(err)
  if code == 401 then
    wait_until_ms = now + AUTH_RETRY_MS
    host.log("error", "myenergi_zappi: myenergi refused the hub serial and API key")
    return
  end
  local server = base_url and base_url:sub(9)
  if text:find("not in allowed_hosts", 1, true) and server then
    host.log("error", "myenergi_zappi: FTW may not reach " .. server ..
      "; add host: " .. server .. " to the driver config")
  else
    host.log("warn", "myenergi_zappi: " .. text)
  end
  -- The server may have moved: ask the director again.
  base_url = configured_url
  wait_until_ms = now + RETRY_MS
end

----------------------------------------------------------------------------
-- Control
----------------------------------------------------------------------------

local function set_mode(mode, now)
  if not serial then return false end
  -- A mode myenergi refused is tried again at most once a minute.
  if refused_mode == mode and refused_ms and now - refused_ms < RETRY_MS then
    return false
  end
  local data, err, code = get_json(string.format("/cgi-zappi-mode-Z%s-%d-0-0-0000", serial, mode))
  ftw_wrote = true
  if not data then
    note_failure(err, code, now)
    refused_mode, refused_ms = mode, now
    return false
  end
  if num(data.status) ~= 0 then
    host.log("warn", "myenergi_zappi: myenergi refused " .. MODE_NAMES[mode] ..
      ": status " .. tostring(data.status) .. " " .. tostring(data.statustext or ""))
    refused_mode, refused_ms = mode, now
    return false
  end
  refused_mode, refused_ms = nil, nil
  if sent_mode ~= mode then
    sent_count, sent_first_ms = 0, now
  end
  sent_mode, sent_ms = mode, now
  sent_count = sent_count + 1
  return true
end

local function taken()
  return sent_mode ~= nil and status ~= nil and status.zmo == sent_mode
end

local last_cap = nil

-- Core's per-phase cap in a command, or nil when it names none.
local function cap_of(cmd)
  if type(cmd) ~= "table" then return nil end
  local cap = nil
  local m = num(cmd.max_amps_per_phase)
  if m and m > 0 then cap = m end
  local c = num(cmd.cap_amps_per_phase)
  if c and c >= 0 and (not cap or c < cap) then cap = c end
  return cap
end

-- The least order and cap, in amps per phase, that start Fast.
local function start_a()
  return own_balancing and 6 or max_a
end

local function cap_allows_fast(cap)
  return cap == nil or cap + 0.001 >= start_a()
end

-- Fast when the order is at least start_a on every phase at 230 V and the
-- cap allows it; Stopped otherwise.
local function mode_for(power_w, cap)
  power_w = num(power_w)
  if power_w and power_w >= start_a() * NOMINAL_V * phases_cfg and cap_allows_fast(cap) then
    return MODE_FAST
  end
  return MODE_STOP
end

-- Order a mode. A changed mode is written at once; the poll resends the
-- same one while the count lasts. Once it is spent and zmo still has not
-- followed, say so.
local function apply(mode, now)
  if sent_mode ~= mode then return set_mode(mode, now) end
  return taken() or sent_count <= RESEND_LIMIT
end

----------------------------------------------------------------------------
-- Status
----------------------------------------------------------------------------

local CABLE = { A = false, B1 = true, B2 = true, C1 = true, C2 = true }

local function status_from(z)
  if type(z) ~= "table" then return nil end
  local div = num(z.div)
  if not div or div < 0 or div > 50000 then return nil end
  local s = {
    w = div,
    connected = CABLE[z.pst],
    zmo = num(z.zmo),
    sta = num(z.sta),
    pst = z.pst,
  }
  if s.sta then s.charging = s.sta == 3 or s.sta == 4 end
  local che = num(z.che)
  if che and che >= 0 then s.session_wh = che * 1000 end
  local vol = num(z.vol)
  if vol and vol > 1000 then vol = vol / 10 end
  if vol and vol >= 100 and vol <= 300 then s.v = vol end
  if type(z.dat) == "string" and type(z.tim) == "string" then
    s.stamp = z.dat .. " " .. z.tim
  end
  return s
end

local function read_status(now)
  local path = "/cgi-jstatus-Z" .. (serial or "")
  local data, err, code = get_json(path)
  if not data then
    note_failure(err, code, now)
    return nil
  end
  local list = data.zappi
  if type(list) ~= "table" then return nil end
  local z = nil
  for _, item in ipairs(list) do
    if type(item) == "table" and (serial == nil or sn_of(item.sno) == serial) then
      z = item
      break
    end
  end
  if not z then
    host.log("warn", "myenergi_zappi: no zappi " .. tostring(serial or "") .. " on this hub")
    return nil
  end
  if not serial then serial = sn_of(z.sno) end
  if not identity_set and serial then
    host.set_sn(serial)
    if type(z.fwv) == "string" and z.fwv ~= "" and host.set_model then
      host.set_model("zappi " .. z.fwv)
    end
    identity_set = true
  end
  return status_from(z)
end

----------------------------------------------------------------------------
-- Driver interface
----------------------------------------------------------------------------

function driver_init(config)
  config = config or {}
  hub_serial = sn_of(config.hub_serial)
  api_key = type(config.api_key) == "string" and config.api_key ~= "" and config.api_key or nil
  serial = sn_of(config.serial)
  local m = num(tonumber(config.max_a))
  max_a = (m and m >= 6 and m <= 32) and math.floor(m) or 32
  phases_cfg = (tonumber(config.phases) == 3) and 3 or 1
  own_balancing = config.own_load_balancing == true
  release_mode = MODE_BY_NAME[config.release_mode] or MODE_ECO_PLUS
  configured_url = nil
  if type(config.host) == "string" and config.host:match("^[%w%-]+%.myenergi%.net$") then
    configured_url = "https://" .. config.host
  end
  base_url = configured_url
  challenge, nc, wait_until_ms = nil, 0, 0
  status, stamp, stamp_ms, owner_mode = nil, nil, nil, nil
  sent_mode, sent_ms, sent_count, sent_first_ms = nil, nil, 0, nil
  refused_mode, refused_ms = nil, nil
  order_mode, order_ms, core_ms = nil, nil, nil
  resume_wait_logged, warned_no_stamp = false, false
  ftw_wrote, stood_down, stand_down_try_ms, unplug_try_ms = false, false, nil, nil
  identity_set, last_cap = false, nil

  host.set_make("myenergi")
  if host.set_command_timeout_s then host.set_command_timeout_s(20) end
  if not hub_serial or not api_key then
    host.log("error", "myenergi_zappi: config.hub_serial and config.api_key are required")
  end
end

function driver_poll()
  if not hub_serial or not api_key then return RETRY_MS end
  local now = host.millis()
  if now < wait_until_ms then return POLL_MS end
  local s = read_status(now)
  if not s then
    status = nil
    return POLL_MS
  end
  -- FTW writes only Fast and Stopped, so only Eco and Eco+ at the start are
  -- surely the owner's.
  if owner_mode == nil and not ftw_wrote and (s.zmo == MODE_ECO or s.zmo == MODE_ECO_PLUS) then
    owner_mode = s.zmo
  end
  -- Live only once dat and tim have moved in this run, and while they keep
  -- moving: the first reply may be a report hours old.
  if not s.stamp then
    if not warned_no_stamp then
      warned_no_stamp = true
      host.log("warn", "myenergi_zappi: the reply has no report time (dat, tim); not emitting")
    end
    status = nil
    return POLL_MS
  end
  if stamp == nil then
    stamp = s.stamp
  elseif s.stamp ~= stamp then
    stamp, stamp_ms = s.stamp, now
  end
  if not stamp_ms or now - stamp_ms > LOST_MS then
    if stamp_ms and status ~= nil then
      host.log("warn", "myenergi_zappi: the zappi has not reported to myenergi since " .. s.stamp)
    end
    status = nil
    return POLL_MS
  end
  status = s

  -- The zappi holds the order: count resends and the stall from now.
  if taken() then
    sent_count, sent_first_ms, sent_ms = 1, now, now
  end
  local steering = not stood_down and core_ms ~= nil and now - core_ms <= CORE_FRESH_MS

  if sent_mode == MODE_FAST and s.connected == false then
    -- A car left while FTW's order had the zappi in Fast.
    if not unplug_try_ms or now - unplug_try_ms >= RETRY_STOP_MS then
      unplug_try_ms = now
      if set_mode(MODE_STOP, now) then
        host.log("info", "myenergi_zappi: no car; stopped the zappi FTW had left in Fast")
      end
    end
  else
    unplug_try_ms = nil
    -- The same order again while zmo has not followed, bounded, and only
    -- while Core still steers.
    if steering and sent_mode and not taken() and sent_count <= RESEND_LIMIT
        and sent_ms and now - sent_ms >= RESEND_MS then
      set_mode(sent_mode, now)
    end
  end

  local offered = nil
  if s.zmo == MODE_FAST then offered = max_a elseif s.zmo == MODE_STOP then offered = 0 end
  local stalled = steering and sent_mode ~= nil and not taken() and sent_first_ms ~= nil
    and now - sent_first_ms >= STALL_MS
  -- Why a connected car gets nothing, when the mode says it.
  local reason = nil
  if s.connected and not s.charging and s.zmo and s.zmo ~= MODE_FAST and MODE_NAMES[s.zmo] then
    reason = "zappi in " .. MODE_NAMES[s.zmo]
  end

  host.emit("ev", {
    w                       = s.w,
    connected               = s.connected,
    charging                = s.charging,
    session_wh              = s.session_wh,
    max_a                   = offered,
    dynamic_limit_a         = offered,
    l1_v                    = s.v,
    reason_no_current_label = reason,
    command_stalled         = stalled,
  })
  return POLL_MS
end

function driver_command(action, power_w, cmd)
  if action == "init" or action == "deinit" then return true end
  if not hub_serial or not api_key or not serial then return false end
  local now = host.millis()
  local ok
  if action == "ev_set_current" then
    core_ms = now
    local cap = cap_of(cmd)
    if cap then last_cap = cap end
    local mode = mode_for(power_w, cap)
    order_mode, order_ms = mode, now
    ok = apply(mode, now)
  elseif action == "ev_pause" then
    core_ms = now
    ok = apply(MODE_STOP, now)
  elseif action == "ev_resume" or action == "ev_start" then
    core_ms = now
    local cap = cap_of(cmd)
    if cap then last_cap = cap end
    local mode = nil
    if order_mode and order_ms and now - order_ms <= ORDER_FRESH_MS then
      mode = order_mode
      if mode == MODE_FAST and not cap_allows_fast(last_cap) then mode = MODE_STOP end
    elseif last_cap == nil then
      -- No cap known, after a restart for example: nothing written, and
      -- Core's next order decides.
      if not resume_wait_logged then
        resume_wait_logged = true
        host.log("info", "myenergi_zappi: no fresh order and no known cap; the zappi waits for Core's next order")
      end
      return true
    elseif cap_allows_fast(last_cap) then
      mode = MODE_FAST
    else
      -- Never Fast under a cap that does not allow it: stop if FTW left it on.
      host.log("warn", "myenergi_zappi: Core's last cap leaves no room to start; not starting")
      if sent_mode == MODE_FAST then apply(MODE_STOP, now) end
      return false
    end
    ok = apply(mode, now)
  else
    host.log("warn", "myenergi_zappi: unknown action " .. tostring(action))
    return false
  end
  if ok then stood_down, stand_down_try_ms = false, nil end
  return ok
end

-- Stand down when FTW can no longer steer: Stopped. True when myenergi
-- takes the write, or when FTW never ordered the zappi in this run.
function driver_default_mode()
  if not ftw_wrote or stood_down then return true end
  local now = host.millis()
  if stand_down_try_ms and now - stand_down_try_ms < RETRY_STOP_MS then return false end
  stand_down_try_ms = now
  if set_mode(MODE_STOP, now) then
    stood_down, stand_down_try_ms = true, nil
    return true
  end
  return false
end

-- The owner removed the driver: put back Eco or Eco+ when the zappi was in
-- one of them at the start, or release_mode. A zappi FTW never ordered in
-- this run is left alone, even in Stopped: the owner may have chosen it.
function driver_release()
  if not hub_serial or not api_key or not serial then return true end
  if not ftw_wrote then return true end
  local mode = owner_mode or release_mode
  local ok = set_mode(mode, host.millis())
  if ok then host.log("info", "myenergi_zappi: handed the zappi back in " .. MODE_NAMES[mode]) end
  return ok
end

function driver_cleanup()
  challenge = nil
  api_key = nil
end
