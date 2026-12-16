-- wiser_room: a setpoint override that the hub ends by itself, and that only
-- this driver's own release drops.
--
-- Usage: lua55 test_wiser_room_control.lua

local script_dir = arg[0]:match("(.*/)") or "./"
dofile(script_dir .. "host_mock.lua")

local ROOT = script_dir .. "../../../"
local failed = 0

local function eq(what, got, want)
    if got ~= want then
        failed = failed + 1
        io.stderr:write(string.format("FAIL %s: got %s, want %s\n", what, tostring(got), tostring(want)))
    end
end

local function start(config)
    host.reset()
    dofile(ROOT .. "drivers/lua/wiser_room.lua")
    driver_init(config or { host = "hub.test", secret = "s", room = 7 })
end

local function set(v) return driver_command("set_setpoint", 0, { action = "set_setpoint", value = v }) end
local function release() return driver_command("set_setpoint", 0, { action = "set_setpoint", release = true }) end

-- The last override written, and how many there were since the last call.
local function written()
    local n = #host._http_patches
    local p = host._http_patches[n]
    host._http_patches = {}
    return p and host.json_decode(p.body).RequestOverride, n, p
end

start()
eq("set", set(22.3), true)
local o, n, p = written()
eq("url", p.url, "https://hub.test/data/domain/Room/7")
eq("secret", p.headers.SECRET, "s")
eq("type", o.Type, "Manual")
eq("half degrees", o.SetPoint, 225)
eq("minutes", o.DurationMinutes, 30)
eq("release", release(), true)
o = written()
eq("released", o.Type, "None")

-- An override that is not this driver's is left alone.
for _, f in ipairs({ "driver_default_mode", "driver_cleanup" }) do
    start()
    _G[f]()
    o, n = written()
    eq(f .. " without an override of ours", n, 0)
    set(20)
    written()
    _G[f]()
    o, n = written()
    eq(f .. " drops ours", o and o.Type, "None")
    _G[f]()
    o, n = written()
    eq(f .. " once", n, 0)
end

-- A failed release is reported and can be tried again.
start()
set(20)
host._http_patch_error = "timeout"
eq("refused release", release(), false)
eq("refused default", driver_default_mode(), false)
host._http_patch_error = nil
written()
eq("again", release(), true)
eq("dropped", written().Type, "None")

-- The hub may have taken an override whose answer was lost.
start()
host._http_patch_error = "timeout"
eq("refused set", set(20), false)
host._http_patch_error = nil
written()
driver_default_mode()
eq("dropped after a lost answer", written().Type, "None")

start()
for _, v in ipairs({ 4.9, 30.1, 0 / 0, "x" }) do eq("refuses " .. tostring(v), set(v), false) end
eq("refuses nothing", set(nil), false)
eq("refuses another control", driver_command("boost", 0, { value = 20 }), false)
o, n = written()
eq("nothing written", n, 0)
start({})
eq("not configured", set(20), false)

if failed > 0 then
    print("FAILED " .. failed)
    os.exit(1)
end
print("PASS")
