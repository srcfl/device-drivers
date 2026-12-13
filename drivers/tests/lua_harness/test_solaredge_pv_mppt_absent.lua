-- SolarEdge-PV: an MPPT register that does not answer gives no reading, not 0.
--
-- MPPT current and voltage live in SolarEdge's own block past Model 103
-- (scale factors at 40123, string 1 at 40140, string 2 at 40160), and many
-- inverters do not have it. Up to 1.2.3 a missing register, or a missing
-- scale factor, was sent as 0 V and 0 A, which reads as a string producing
-- nothing. Once given up, those registers were also never asked again.
--
-- Usage: lua55 test_solaredge_pv_mppt_absent.lua <driver-path>
local driver_path = arg[1]
assert(driver_path, "usage: test_solaredge_pv_mppt_absent.lua <driver-path>")

dofile("drivers/tests/lua_harness/host_mock.lua")

local POLL_MS = 5000
local RETRY_MS = 5 * 60 * 1000
local REFUSAL = "modbus exception function=0x03 code=0x02"
local MPPT_FIELDS = { "mppt1_v", "mppt1_a", "mppt2_v", "mppt2_a" }
local MPPT_METRICS = { "pv_mppt1_v", "pv_mppt1_a", "pv_mppt2_v", "pv_mppt2_a" }

local function fresh()
    host.reset()
    host._millis_step = 0
    host._millis_counter = 1000000
    local h = host._modbus_registers.holding
    h[40000], h[40001] = 0x5375, 0x6e53   -- SunSpec ID
    for i = 0, 15 do h[40052 + i] = 0x4142 end  -- serial "ABAB..."
    h[40069], h[40070] = 103, 50          -- Model 103 header
    h[40083], h[40084] = 1500, 0          -- AC power, SF 0
    h[40085], h[40086] = 5000, 0xFFFE     -- 50.00 Hz, SF -2
    h[40123], h[40124] = 0xFFFE, 0xFFFF   -- MPPT current SF -2, voltage SF -1
    h[40140], h[40141] = 512, 3805        -- string 1: 5.12 A, 380.5 V
    h[40160], h[40161] = 498, 3790        -- string 2: 4.98 A, 379.0 V
    driver_init, driver_poll, driver_command = nil, nil, nil
    driver_default_mode, driver_cleanup = nil, nil
    dofile(driver_path)
    driver_init({ host = "127.0.0.1", port = 502, unit_id = 1 })
end

local function poll(label)
    host._millis_counter = host._millis_counter + POLL_MS
    host._metrics = {}
    local before = #(host._emitted.pv or {})
    local ok, err = pcall(driver_poll)
    assert(ok, label .. ": driver_poll raised: " .. tostring(err))
    local pv = host._emitted.pv or {}
    assert(#pv > before, label .. ": no PV emitted")
    return pv[#pv]
end

local function assert_absent(pv, fields, label)
    for _, f in ipairs(fields) do
        assert(pv[f] == nil, label .. ": " .. f .. " = " .. tostring(pv[f])
            .. " from a register that did not answer")
    end
end

local function assert_no_metrics(names, label)
    for _, name in ipairs(names) do
        assert(host._metrics[name] == nil, label .. ": metric " .. name
            .. " sent from a register that did not answer")
    end
end

local function near(a, b) return a ~= nil and math.abs(a - b) < 1e-6 end

----------------------------------------------------------------------------
-- 1. A model without the MPPT block: nothing, before and after giving up.
----------------------------------------------------------------------------
fresh()
for _, addr in ipairs({ 40123, 40140, 40160 }) do
    host._modbus_read_fail_addresses[addr] = REFUSAL
end
for i = 1, 6 do
    local pv = poll("no MPPT block " .. i)
    assert(pv.w == -1500, "PV w " .. tostring(pv.w))
    assert_absent(pv, MPPT_FIELDS, "no MPPT block " .. i)
    assert_no_metrics(MPPT_METRICS, "no MPPT block " .. i)
end

----------------------------------------------------------------------------
-- 2. Scale factors refused, strings answer: no value can be scaled.
----------------------------------------------------------------------------
fresh()
host._modbus_read_fail_addresses[40123] = REFUSAL
local pv = poll("no scale factors")
assert_absent(pv, MPPT_FIELDS, "no scale factors")
assert_no_metrics(MPPT_METRICS, "no scale factors")

----------------------------------------------------------------------------
-- 3. String 2 refused: string 1 is reported, string 2 left out.
----------------------------------------------------------------------------
fresh()
host._modbus_read_fail_addresses[40160] = REFUSAL
pv = poll("string 2 refused")
assert(near(pv.mppt1_a, 5.12), "mppt1_a " .. tostring(pv.mppt1_a))
assert(near(pv.mppt1_v, 380.5), "mppt1_v " .. tostring(pv.mppt1_v))
assert_absent(pv, { "mppt2_v", "mppt2_a" }, "string 2 refused")

----------------------------------------------------------------------------
-- 4. Given up after three refusals, the block is asked again within five
--    minutes and reported once it answers.
----------------------------------------------------------------------------
fresh()
for _, addr in ipairs({ 40123, 40140, 40160 }) do
    host._modbus_read_fail_addresses[addr] = REFUSAL
end
for i = 1, 3 do poll("refused " .. i) end
host._modbus_read_fail_addresses = {}
local back = nil
for i = 1, RETRY_MS / POLL_MS + 1 do
    pv = poll("after giving up " .. i)
    if pv.mppt1_v ~= nil then back = pv break end
end
assert(back ~= nil, "the MPPT block was not asked again within five minutes")
assert(near(back.mppt2_v, 379.0), "mppt2_v " .. tostring(back.mppt2_v))

print("ok " .. driver_path)
