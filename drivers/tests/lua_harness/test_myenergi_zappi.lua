dofile("drivers/tests/lua_harness/host_mock.lua")

-- A myenergi server: Digest challenge, X_MYENERGI-asn, status and mode
-- writes, as pymyenergi 0.2.3 meets them.
local server
local requests

local function zappi(over)
  local z = {
    sno = 16000000, div = 0, pst = "A", sta = 1, zmo = 3, che = 1.5,
    vol = 2364, frq = 50.01, fwv = "3562S5.408", dat = "06-12-2026", tim = "10:00:00",
  }
  for k, v in pairs(over or {}) do
    if v == "nil" then z[k] = nil else z[k] = v end
  end
  return z
end

local function encode(v)
  if type(v) == "table" then
    if #v > 0 then
      local parts = {}
      for _, item in ipairs(v) do parts[#parts + 1] = encode(item) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = string.format("%q", k) .. ":" .. encode(v[k]) end
    return "{" .. table.concat(parts, ",") .. "}"
  elseif type(v) == "string" then
    return string.format("%q", v)
  end
  return tostring(v)
end

-- The zappi's report time follows the box clock unless the test freezes it.
local function clock_tim()
  local t = 36000 + math.floor(host._millis_counter / 1000)
  return string.format("%02d:%02d:%02d", math.floor(t / 3600) % 24, math.floor(t / 60) % 60, t % 60)
end

local function challenge_header()
  return 'Digest realm="MyEnergi Telemetry", qop="auth", nonce="' .. server.nonce ..
    '", algorithm="MD5", opaque="op1"'
end

local function install_server()
  server = {
    nonce = "n1", asn = "s18.myenergi.net", zappis = { zappi() },
    mode_status = 0, follow = true, reject = false, writes = {}, unreachable = {},
    frozen = false,
  }
  requests = {}
  host.http_request = function(opts)
    requests[#requests + 1] = opts
    local hostname, path = opts.url:match("^https://([^/]+)(/.*)$")
    if server.unreachable[hostname] then
      return nil, 'http: host "' .. hostname .. '" not in allowed_hosts'
    end
    local auth = opts.headers and opts.headers.Authorization
    if server.reject or not auth or not auth:find('nonce="' .. server.nonce .. '"', 1, true) then
      return { status = 401, headers = { ["www-authenticate"] = challenge_header() }, body = "" }
    end
    local headers = { ["x_myenergi-asn"] = server.asn }
    if path:match("^/cgi%-jstatus%-Z") then
      local want = path:match("^/cgi%-jstatus%-Z(%d+)$")
      local list = {}
      for _, z in ipairs(server.zappis) do
        if not want or string.format("%d", z.sno) == want then
          if z.dat and not server.frozen then z.tim = clock_tim() end
          list[#list + 1] = z
        end
      end
      return { status = 200, headers = headers, body = encode({ zappi = list }) }
    end
    local sn, mode = path:match("^/cgi%-zappi%-mode%-Z(%d+)%-(%d)%-0%-0%-0000$")
    if sn then
      server.writes[#server.writes + 1] = tonumber(mode)
      if server.mode_status == 0 and server.follow then
        for _, z in ipairs(server.zappis) do
          if string.format("%d", z.sno) == sn then z.zmo = tonumber(mode) end
        end
      end
      return { status = 200, headers = headers,
        body = '{"status":' .. server.mode_status .. ',"statustext":""}' }
    end
    return { status = 404, headers = {}, body = "" }
  end
end

local CFG = { hub_serial = "12345678", api_key = "secret-key", max_a = 32, phases = 1 }

local function boot(cfg)
  host.reset()
  install_server()
  dofile("drivers/lua/myenergi_zappi.lua")
  driver_init(cfg or CFG)
end

local function at(ms) host._millis_counter = ms end
local function last()
  local rows = host._emitted.ev
  if not rows or #rows == 0 then return nil end
  return rows[#rows]
end
local function emits() return host._emitted.ev and #host._emitted.ev or 0 end
local function writes() return #server.writes end
local function last_write() return server.writes[#server.writes] end
local function set(over)
  for k, v in pairs(over) do server.zappis[1][k] = v end
end
local function fast_order()
  return driver_command("ev_set_current", 7680, { voltage = 230 })
end
local function logged(text)
  for _, l in ipairs(host._logs) do
    if l:find(text, 1, true) then return true end
  end
  return false
end

-- Without the hub serial and API key nothing is asked.
boot({})
at(1000)
driver_poll()
assert(#requests == 0, "no credentials, no request")
assert(logged("hub_serial and config.api_key are required"), "says what is missing")

-- First poll: the director challenges, the driver signs in and moves to
-- the hub's server.
boot()
at(1000)
driver_poll()
assert(#requests == 2, "a challenge, then the signed request, got " .. #requests)
assert(requests[1].url == "https://director.myenergi.net/cgi-jstatus-Z", "starts at the director")
assert(requests[1].headers.Authorization == nil, "nothing to sign before the challenge")
local auth = requests[2].headers.Authorization
assert(auth:find('^Digest username="12345678", realm="MyEnergi Telemetry", nonce="n1", uri="/cgi%-jstatus%-Z"'), auth)
assert(auth:find("qop=auth, nc=00000001, cnonce=\"%x+\", response=\"%x+\", opaque=\"op1\", algorithm=MD5$"), auth)
assert(not auth:find("secret-key", 1, true), "the key never goes on the wire")
assert(emits() == 0, "the first report may be hours old: nothing until it moves")

-- Later polls go to the hub's server, reusing the challenge. The report
-- time has moved, so the status emits.
at(16000)
driver_poll()
assert(#requests == 3, "one request")
assert(requests[3].url == "https://s18.myenergi.net/cgi-jstatus-Z16000000", requests[3].url)
assert(requests[3].headers.Authorization:find("nc=00000002", 1, true), "nonce count goes up")
local r = last()
assert(r, "the status emits")
assert(r.w == 0 and r.connected == false and r.charging == false, "power, cable, charging")
assert(r.session_wh == 1500, "che kWh as Wh")
assert(math.abs(r.l1_v - 236.4) < 0.01, "vol in tenths, got " .. tostring(r.l1_v))
assert(r.max_a == nil and r.dynamic_limit_a == nil, "Eco+ offers no fixed current")
assert(r.phases == nil, "no phase count from config is reported as measured")
assert(host._make == "myenergi" and host._sn == "16000000" and host._model == "zappi 3562S5.408", "identity")

-- A new nonce: one more challenge, then signed again.
server.nonce = "n2"
at(31000)
driver_poll()
assert(#requests == 5 and requests[5].headers.Authorization:find('nonce="n2"', 1, true), "signs with the new nonce")
assert(requests[5].headers.Authorization:find("nc=00000001", 1, true), "count starts again")

-- Volts already in volts stay volts; a cable in shows connected.
set({ vol = 231, pst = "B1" })
at(46000)
driver_poll()
r = last()
assert(r.l1_v == 231 and r.connected == true, "volts, cable in")
assert(r.reason_no_current_label == "zappi in Eco+", "says why the car gets nothing")
set({ pst = "F" })
at(61000)
driver_poll()
assert(last().connected == nil, "a fault says nothing about the cable")

-- A wrong key: the driver waits five minutes before trying again.
boot()
server.reject = true
at(1000)
driver_poll()
assert(logged("refused the hub serial and API key"), "says the key was refused")
local n = #requests
for t = 16000, 290000, 15000 do
  at(t)
  driver_poll()
end
assert(#requests == n, "no request within five minutes")
server.reject = false
at(302000)
driver_poll()
assert(#requests > n, "tries again after five minutes")

-- A hub on a server FTW may not reach: the log names it.
boot()
server.asn = "s9.myenergi.net"
server.unreachable["s9.myenergi.net"] = true
at(1000)
driver_poll()
at(16000)
driver_poll()
assert(logged("add host: s9.myenergi.net"), "names the host to add")

-- With host: in the config the driver starts there.
boot({ hub_serial = "12345678", api_key = "k", host = "s9.myenergi.net" })
server.asn = "s9.myenergi.net"
at(1000)
driver_poll()
assert(requests[1].url == "https://s9.myenergi.net/cgi-jstatus-Z", requests[1].url)
boot({ hub_serial = "12345678", api_key = "k", host = "evil.example.com" })
at(1000)
driver_poll()
assert(requests[1].url:find("^https://director%.myenergi%.net/"), "host outside myenergi.net is ignored")

-- Two zappis on one hub: the configured one is read.
boot({ hub_serial = "12345678", api_key = "k", serial = "16000002" })
server.zappis[2] = zappi({ sno = 16000002, div = 7100, pst = "C2", sta = 3, zmo = 1 })
at(1000)
driver_poll()
at(16000)
driver_poll()
r = last()
assert(requests[1].url:find("/cgi%-jstatus%-Z16000002$"), requests[1].url)
assert(r.w == 7100 and r.charging == true and r.max_a == 32, "the second zappi")

-- A zappi that stops reporting: the same dat and tim for five minutes.
boot()
at(1000)
driver_poll()
at(16000)
driver_poll()
server.frozen = true
n = emits()
for t = 31000, 301000, 15000 do
  at(t)
  driver_poll()
end
assert(emits() > n, "still emits inside five minutes")
n = emits()
at(331000)
driver_poll()
assert(emits() == n, "five minutes without a new report: no emit")
assert(logged("has not reported to myenergi since"), "says so")
server.frozen = false
at(346000)
driver_poll()
assert(emits() == n + 1, "a new report emits again")

-- A reply without dat and tim: nothing emitted.
boot()
server.zappis[1].dat = nil
server.zappis[1].tim = nil
at(1000)
driver_poll()
at(16000)
driver_poll()
assert(emits() == 0 and logged("has no report time"), "no report time: nothing emitted")

-- Control: Fast only for all of max_a, Stopped otherwise.
boot()
set({ pst = "B1" })
at(1000)
driver_poll()
assert(fast_order() == true, "order taken")
assert(writes() == 1 and last_write() == 1, "Fast")
assert(requests[#requests].url == "https://s18.myenergi.net/cgi-zappi-mode-Z16000000-1-0-0-0000", requests[#requests].url)
driver_command("ev_set_current", 7680, { voltage = 250 })
assert(writes() == 1, "the same order is not written again; a high supply does not stop it")
driver_command("ev_set_current", 7000, { voltage = 230 })
assert(writes() == 2 and last_write() == 4, "less than max_a at 230 V: Stopped")
driver_command("ev_set_current", 7680, { voltage = 230, max_amps_per_phase = 25 })
assert(writes() == 2, "a cap below max_a keeps it stopped")
assert(driver_command("ev_resume", 0, {}) == true and writes() == 2, "resume repeats a fresh Stopped order")
at(40000)
assert(driver_command("ev_resume", 0, {}) == false and writes() == 2, "no fresh order: no start under a 25 A cap")
driver_command("ev_set_current", 7680, { voltage = 230, cap_amps_per_phase = 32 })
assert(writes() == 3 and last_write() == 1, "cap lifted: Fast")
assert(driver_command("ev_pause", 0, {}) and last_write() == 4, "pause: Stopped")
assert(driver_command("ev_resume", 0, {}) and last_write() == 1, "resume: the fresh Fast order")
at(55000)
driver_poll()
r = last()
assert(r.max_a == 32 and r.command_stalled == false, "read back Fast at max_a")

-- Three phases: max_a on every phase.
boot({ hub_serial = "12345678", api_key = "k", max_a = 16, phases = 3 })
set({ pst = "B1" })
at(1000)
driver_poll()
driver_command("ev_set_current", 11040, { voltage = 230 })
assert(last_write() == 1, "11.04 kW is 16 A on three phases")
driver_command("ev_set_current", 10000, { voltage = 230 })
assert(last_write() == 4, "14 A on three phases is not all of 16 A")

-- Own load balancing: Fast from 6 A per phase; the zappi sets its current.
boot({ hub_serial = "12345678", api_key = "k", max_a = 16, phases = 3, own_load_balancing = true })
set({ pst = "B1" })
at(1000)
driver_poll()
driver_command("ev_set_current", 11040, { voltage = 230, max_amps_per_phase = 20, cap_amps_per_phase = 6 })
assert(last_write() == 1, "room for 6 A per phase starts it")
driver_command("ev_set_current", 11040, { voltage = 230, cap_amps_per_phase = 5.9 })
assert(last_write() == 4, "less than 6 A per phase stops it")
driver_command("ev_set_current", 4140, { voltage = 230 })
assert(last_write() == 1, "4140 W is 6 A on three phases")
driver_command("ev_set_current", 4000, { voltage = 230 })
assert(last_write() == 4, "a lower order stops it")
at(40000)
assert(driver_command("ev_start", 0, { cap_amps_per_phase = 6 }) == true and last_write() == 1, "a start under a 6 A cap")
assert(driver_command("ev_start", 0, { cap_amps_per_phase = 5 }) == false and last_write() == 4, "a 5 A cap stops it")

-- Resume without a fresh order: nothing when no cap is known, else Fast
-- when the last cap allows max_a.
boot()
at(1000)
driver_poll()
assert(driver_command("ev_resume", 0, {}) == true and writes() == 0, "no order, no cap: nothing written")
assert(logged("waits for Core's next order"), "says so")
driver_command("ev_set_current", 1200, { voltage = 230, max_amps_per_phase = 32 })
assert(last_write() == 4, "a small order: Stopped")
at(40000)
assert(driver_command("ev_resume", 0, {}) == true and last_write() == 1, "an old order, a cap that allows 32 A: Fast")
assert(driver_command("ev_start", 0, { max_amps_per_phase = 20 }) == false and last_write() == 4,
  "a cap in the command below max_a: false, and FTW's Fast stops")

-- myenergi refuses: false, and the same write at most once a minute.
boot()
at(1000)
driver_poll()
server.mode_status = -14
assert(fast_order() == false, "refused write is false")
assert(writes() == 1, "tried once")
at(6000)
assert(fast_order() == false and writes() == 1, "not again within a minute")
at(62000)
assert(fast_order() == false and writes() == 2, "again after a minute")
server.mode_status = 0
at(63000)
assert(driver_command("ev_pause", 0, {}) == true and last_write() == 4, "another mode is not held back")

-- zmo does not follow while Core keeps ordering: again after 60 s, three
-- times at most, stalled at 120 s; then the order says false.
boot()
set({ pst = "B1" })
server.follow = false
at(1000)
driver_poll()
fast_order()
assert(writes() == 1, "first write")
at(31000) fast_order() driver_poll()
assert(writes() == 1, "not again within 60 s")
at(62000) fast_order() driver_poll()
assert(writes() == 2, "again after 60 s")
at(123000) fast_order() driver_poll()
assert(writes() == 3 and last().command_stalled == true, "stalled after 120 s")
at(184000) fast_order() driver_poll()
at(245000)
assert(fast_order() == false, "the count spent and zmo not following: false")
driver_poll()
at(306000) driver_poll()
assert(writes() == 4, "three resends at most, got " .. writes())
set({ zmo = 1 })
at(321000) driver_poll()
assert(fast_order() == true and last().command_stalled == false, "zmo follows: taken again")

-- Core stops ordering: no more resends.
boot()
set({ pst = "B1" })
server.follow = false
at(1000)
driver_poll()
fast_order()
for t = 16000, 600000, 15000 do at(t) driver_poll() end
assert(writes() == 2 and last().command_stalled == false, "one resend while Core steered, then quiet")

-- An order the zappi held for long, then the owner changes the mode: no
-- stall at once, and FTW's order again after 60 s.
boot()
set({ pst = "B1" })
at(1000)
driver_poll()
fast_order()
for t = 16000, 601000, 15000 do at(t) fast_order() driver_poll() end
assert(writes() == 1 and last().command_stalled == false, "held")
set({ zmo = 3 })
at(616000) fast_order() driver_poll()
assert(writes() == 1 and last().command_stalled == false, "changed: no stall, no write at once")
at(661000) fast_order() driver_poll()
assert(writes() == 2 and last_write() == 1, "Fast again after 60 s")

-- After a stand-down the owner may change the mode: nothing is resent.
boot()
set({ pst = "B1" })
at(1000)
driver_poll()
fast_order()
assert(driver_default_mode() == true and last_write() == 4, "stood down")
set({ zmo = 1 })
for t = 16000, 300000, 15000 do at(t) driver_poll() end
assert(writes() == 2 and last().command_stalled == false, "the owner's Fast stays")

-- A car leaves while FTW has the zappi in Fast: Stopped.
boot()
set({ pst = "C2", sta = 3, div = 7200 })
at(1000)
driver_poll()
driver_command("ev_set_current", 7680, { voltage = 230 })
set({ pst = "A", sta = 1, div = 0 })
at(16000)
driver_poll()
assert(last_write() == 4, "unplugged: Stopped")
at(31000)
driver_poll()
assert(writes() == 2, "once")

-- Stand-down: nothing for a zappi FTW never ordered; Stopped after an order.
boot()
at(1000)
driver_poll()
assert(driver_default_mode() == true and writes() == 0, "never ordered: left alone")
driver_command("ev_set_current", 7680, { voltage = 230 })
assert(driver_default_mode() == true and last_write() == 4, "Stopped, taken")
assert(driver_default_mode() == true and writes() == 2, "stood down: quiet")

-- A refused stand-down: false, at most once a minute.
boot()
at(1000)
driver_poll()
driver_command("ev_set_current", 7680, { voltage = 230 })
server.mode_status = -14
at(2000)
assert(driver_default_mode() == false, "refused")
local w = writes()
at(30000)
assert(driver_default_mode() == false and writes() == w, "not again within a minute")
at(63000)
assert(driver_default_mode() == false and writes() == w + 1, "again after a minute")
server.mode_status = 0
at(124000)
assert(driver_default_mode() == true, "true once taken")

-- Release: back to the owner's Eco or Eco+, or release_mode.
boot()
set({ zmo = 2 })
at(1000)
driver_poll()
fast_order()
assert(driver_release() == true and last_write() == 2, "back to Eco")
boot({ hub_serial = "12345678", api_key = "k", release_mode = "Fast" })
set({ zmo = 4 })
at(1000)
driver_poll()
assert(driver_release() == true and writes() == 0, "never ordered, even Stopped: left alone")
driver_command("ev_set_current", 1200, { voltage = 230 })
assert(driver_release() == true and last_write() == 1, "Stopped at start: release_mode")
boot()
set({ zmo = 1 })
at(1000)
driver_poll()
fast_order()
driver_command("ev_pause", 0, {})
assert(driver_release() == true and last_write() == 3, "Fast at start may be FTW's own: release_mode Eco+")
boot()
at(1000)
driver_poll()
assert(driver_release() == true and writes() == 0, "never ordered: left alone")

-- A network failure: the next request asks the director again.
boot()
at(1000)
driver_poll()
local saved = host.http_request
host.http_request = function() return nil, "dial tcp: i/o timeout" end
at(16000)
driver_poll()
host.http_request = saved
n = #requests
at(80000)
driver_poll()
assert(requests[n + 1].url:find("^https://director%.myenergi%.net/"), "back to the director")

print("myenergi_zappi: ok")
