-- enphase: signs, which CT is the grid meter, gateways without CTs, stale
-- readings and the token. Bodies have the shape of recorded answers from
-- firmware D8.3 (pyenphase's test fixtures).

dofile("drivers/tests/lua_harness/host_mock.lua")

local BASE = "https://192.0.2.20"
-- A float: Lua is built with 32-bit integers here, and this is in ms below.
local NOW_S = 1800000000.0
-- {"aud":"1","iss":"Entrez","enphaseUser":"owner","exp":1801728000}: 20 days on
local TOKEN = "eyJhbGciOiJFUzI1NiJ9." ..
    "eyJhdWQiOiIxIiwiaXNzIjoiRW50cmV6IiwiZW5waGFzZVVzZXIiOiJvd25lciIsImV4cCI6MTgwMTcyODAwMH0" ..
    ".c2lnbmF0dXJl"

local sent = {}

local function meter(eid, kind, state, phase_count, status)
    return string.format('{"eid":%d,"state":"%s","measurementType":"%s",' ..
        '"phaseMode":"three","phaseCount":%d,"meteringStatus":"%s","statusFlags":[]}',
        eid, state or "enabled", kind, phase_count or 1, status or "normal")
end

local function reading(eid, time, w, delivered, received, channels)
    local list = {}
    for phase = 1, 3 do
        local c = channels[phase] or { 0, 0, 0 }
        list[phase] = string.format(
            '{"eid":1,"timestamp":%d,"activePower":%s,"voltage":%s,"current":%s}',
            time, c[1], c[2], c[3])
    end
    return string.format('{"eid":%d,"timestamp":%d,"actEnergyDlvd":%s,' ..
        '"actEnergyRcvd":%s,"activePower":%s,"voltage":693.1,"current":9.9,' ..
        '"freq":50.0,"channels":[%s]}',
        eid, time, delivered, received, w, table.concat(list, ","))
end

local function start(responses)
    host.reset()
    dofile("drivers/lua/enphase.lua")
    sent = {}
    host.unix_ms = function() return NOW_S * 1000 end
    host.http_get = function(url, headers)
        local path = url:sub(#BASE + 1)
        if url:sub(1, #BASE) ~= BASE then error("asked another address: " .. url) end
        sent[#sent + 1] = { path = path, auth = headers and headers.Authorization }
        local answer = responses[path]
        if answer == nil then return nil, "HTTP 404: not found" end
        if type(answer) == "number" then return nil, "HTTP " .. answer .. ": no" end
        return answer
    end
    responses["/info"] = responses["/info"] or
        "<envoy_info><device><sn>123456789012</sn><pn>800-00654-r08</pn>" ..
        "<software>D8.3.6022</software></device></envoy_info>"
    driver_init({ host = "192.0.2.20", token = TOKEN .. "\n" })
end

local function last(kind)
    local list = host._emitted[kind]
    return list and list[#list], list and #list or 0
end

local function same(got, want, what)
    if type(got) ~= "number" or math.abs(got - want) > 1e-6 then
        error(what .. ": got " .. tostring(got) .. ", want " .. tostring(want))
    end
end

-- Three phases, panels on, the home selling.
local answers = {
    ["/ivp/meters"] = "[" .. meter(11, "production", nil, 3) .. "," ..
        meter(12, "net-consumption", nil, 3) .. "," ..
        meter(13, "storage", "disabled", 3) .. "]",
    ["/ivp/meters/readings"] = "[" ..
        reading(11, 100, 2891.8, 11567966.1, 12.9, { { 960, 231, 4 }, { 961, 230, 4 }, { 970.8, 232, 4 } }) .. "," ..
        reading(12, 100, -1500.5, 5000.5, 7000.25, { { -900, 231, 4 }, { -700.5, 230, 3 }, { 100, 232, 1 } }) .. "," ..
        -- An entry no meter is set up for, as D8.3 sends.
        reading(99, 100, 0, 0, 0, {}) .. "]",
}
start(answers)
driver_poll()
local pv, grid = last("pv"), last("meter")
same(pv.w, -2891.8, "generation is negative")
same(pv.lifetime_wh, 11567966.1, "energy made")
same(grid.w, -1500.5, "selling is negative")
same(grid.import_wh, 5000.5, "bought")
same(grid.export_wh, 7000.25, "sold")
same(grid.l1_w, -900, "phase 1")
same(grid.l3_v, 232, "phase 3 voltage")
for _, request in ipairs(sent) do
    if request.path == "/info" then
        if request.auth then error("/info needs no token and got one") end
    elseif request.auth ~= "Bearer " .. TOKEN then
        error("the token was not sent as pasted, without the line break")
    end
    if request.path == "/production.json" then
        error("the microinverters were asked although a CT measures them")
    end
end

-- The gateway repeats its last reading when it has no newer: not fresh.
driver_poll()
local _, pv_count = last("pv")
local _, grid_count = last("meter")
if pv_count ~= 1 or grid_count ~= 1 then error("an old reading was sent as new") end

-- One phase: the two channels not in use are left out. At night the
-- microinverters draw power, which is not generation.
answers = {
    ["/ivp/meters"] = "[" .. meter(11, "production") .. "," .. meter(12, "net-consumption") .. "]",
    ["/ivp/meters/readings"] = "[" ..
        reading(11, 200, -3.2, 100, 1, { { -3.2, 231, 0.1 } }) .. "," ..
        reading(12, 200, 640, 10, 20, { { 640, 231, 2.8 } }) .. "]",
}
start(answers)
driver_poll()
same(last("pv").w, 0, "no generation at night")
grid = last("meter")
same(grid.l1_a, 2.8, "phase 1 current")
if grid.l2_v ~= nil then error("a phase the home lacks was reported") end

-- A CT on the home's use is not a grid meter, nor is one that does not meter.
for _, other in ipairs({ meter(12, "total-consumption"), meter(12, "net-consumption", nil, 1, "not-metering") }) do
    answers["/ivp/meters"] = "[" .. meter(11, "production") .. "," .. other .. "]"
    start(answers)
    driver_poll()
    if last("meter") then error("reported a grid meter from another CT") end
    if not last("pv") then error("lost the panels") end
end

-- No CTs: the microinverters' own sum, once per reading.
answers = {
    ["/ivp/meters"] = "[" .. meter(11, "production", "disabled") .. "]",
    ["/production.json"] = '{"production":[{"type":"inverters","activeCount":12,' ..
        '"readingTime":1786733717,"wNow":51,"whLifetime":651725}],"storage":[]}',
}
start(answers)
driver_poll()
same(last("pv").w, -51, "the microinverters' sum")
same(last("pv").lifetime_wh, 651725, "their energy")
driver_poll()
_, pv_count = last("pv")
if pv_count ~= 1 then error("an old sum was sent as new") end
for _, request in ipairs(sent) do
    if request.path == "/ivp/meters/readings" then error("asked for readings of no CT") end
end

-- A refused token ends the poll with words the owner can act on, and
-- nothing is reported. The gateway is still identified.
start({ ["/ivp/meters"] = 401 })
local ok, err = pcall(driver_poll)
if ok or not tostring(err):find("make a new one at entrez.enphaseenergy.com", 1, true) then
    error("a refused token says: " .. tostring(err))
end
if last("pv") or last("meter") then error("reported without a token") end
if sent[1].path ~= "/info" then error("the gateway was not identified first") end

-- The days left of the token, from the token itself.
local days
for _, call in ipairs(host._calls) do
    local args = call.args or call
    for i, value in ipairs(args) do
        if value == "enphase_token_days_left" then days = args[i + 1] end
    end
end
if days ~= 20 then error("days left: " .. tostring(days)) end

-- Both settings are asked for by name.
for _, config in ipairs({ { token = "a" }, { host = "192.0.2.20" } }) do
    if pcall(driver_init, config) then error("started without a setting") end
end
if driver_command("pv", 0, {}) ~= false then error("a command was taken") end
print("OK")
