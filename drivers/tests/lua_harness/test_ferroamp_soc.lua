-- Ferroamp sends every SoC in percent, so a nearly empty pack must not read
-- as a nearly full one. Covers the hub's system SoC and the per-ESO one.
dofile("drivers/tests/lua_harness/host_mock.lua")

local function check(cond, msg)
    if not cond then error(msg, 2) end
end

local function poll(config, ehub_soc, eso_soc)
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000
    DRIVER = nil
    dofile("drivers/lua/ferroamp.lua")
    driver_init(config or {})
    local ehub = ehub_soc and string.format(',"soc":{"val":"%s"}', ehub_soc) or ""
    host._mqtt_buffer = {
        { topic = "extapi/data/ehub",
          payload = '{"pext":{"L1":0,"L2":0,"L3":0},"ppv":{"val":0}' .. ehub .. '}' },
        { topic = "extapi/data/eso",
          payload = string.format(
              '{"id":{"val":"A"},"soc":{"val":"%s"},"ubat":{"val":400},"ibat":{"val":0},"faultcode":{"val":0}}',
              eso_soc) },
    }
    driver_poll()
    return host._emitted.battery[#host._emitted.battery]
end

for _, c in ipairs({ { "0.00", 0 }, { "0.92", 0.0092 }, { "1.00", 0.01 }, { "1.01", 0.0101 },
                     { "41.04", 0.4104 }, { "100.0", 1 } }) do
    local text, want = c[1], c[2]
    local got = poll(nil, nil, text).soc
    check(math.abs(got - want) < 1e-9, "ESO SoC " .. text .. " % read as " .. tostring(got))
    got = poll(nil, text, "50").soc
    check(math.abs(got - want) < 1e-9, "hub SoC " .. text .. " % read as " .. tostring(got))
end

-- A pack under 1 % may charge but not discharge at the driver's own floor,
-- and with that floor at 0 it may do both.
local b = poll(nil, nil, "0.92")
check(b.discharge_capable == false and b.charge_capable == true,
    "a pack at 0.92 % should charge and not discharge")
b = poll({ discharge_floor_soc = 0 }, nil, "0.92")
check(b.discharge_capable == true and b.charge_capable == true,
    "a pack at 0.92 % over a 0 % floor should do both")

print("ferroamp SoC tests passed")
