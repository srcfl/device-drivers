-- solaredge_pv.lua
-- SolarEdge inverter driver, PV-only variant (SunSpec over Modbus TCP).
-- Emits: PV. READ-ONLY.
--
-- Clone of drivers/solaredge.lua with the SunSpec Model 203 meter block
-- stripped out — use this when the grid meter comes from a different
-- driver (e.g. the Pixii PowerShaper via its Model 203 chain) and you
-- only want PV generation from the SolarEdge inverter.

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "solaredge_pv",
  name         = "SolarEdge inverter (PV only)",
  manufacturer = "SolarEdge",
  version      = "1.3.2",
  protocols    = { "modbus" },
  ports        = { 502, 1502 },
  capabilities = { "pv", "pv-curtail" },
  description  = "SolarEdge HD-Wave / StorEdge PV-only via Modbus TCP (SunSpec) with PV active-power-limit curtail.",
  homepage     = "https://www.solaredge.com",
  authors      = { "FTW contributors" },
  tested_models = { "HD-Wave", "StorEdge" },
  verification_status = "experimental",
  verification_notes = "Ported from a reference implementation. Curtail path (F000/F001 registers) not yet verified against live hardware on a FTW site.",
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}
--
-- PV curtail — see drivers/solaredge.lua header comment. Uses the same
-- SolarEdge proprietary registers (0xF000 enable + 0xF001 percent
-- 0..100). nominal_w must be set in the YAML driver config block for
-- curtail to function; without it the driver still emits PV readings
-- but rejects curtail commands with a logged warning.
--
-- SunSpec register map. This SolarEdge gateway serves FC 0x03 (holding)
-- only; FC 0x04 (input) times out, so every read uses "holding".
--
--   Common block (device identity):
--     40052-40067  SN (16 regs, ASCII, null-padded)
--
--   Inverter model (101/102/103):
--     40083        AC power (I16)        * 10^ac_power_sf
--     40084        AC power SF (I16)
--     40085        Frequency (U16)       * 10^hz_sf
--     40086        Frequency SF (I16)
--     40093-40094  Lifetime Wh (U32 BE)  * 10^energy_sf
--     40095        Energy SF (I16)
--     40103        Heat-sink °C (I16)    * 10^temp_sf
--     40106        Temp SF (I16)
--     40123        MPPT current SF (I16)
--     40124        MPPT voltage SF (I16)
--     40140-40141  MPPT1 A/V (U16 each)
--     40160-40161  MPPT2 A/V (U16 each)
--
-- Sign translation to site convention (positive = into site):
--   AC power out of the inverter = generation → PV w = -ac_w.

PROTOCOL = "modbus"

-- Per-device identity is read once; SunSpec scale factors however are
-- DYNAMIC (the spec explicitly says they can change at runtime for
-- optimal resolution) so they must be read together with the values
-- they scale — never cached. We do one big batch read of the Model 103
-- block every poll so values + SFs come from a consistent snapshot.
local sn_read = false

-- Curtail state — see solaredge.lua header for the protocol.
local nominal_w = 0
local curtail_active = false
-- When the inverter last answered a release in driver_default_mode, so that
-- it is written at most once a minute.
local RELEASE_RETRY_MS = 60000
local release_try_ms = nil
-- Whether the last write failed on the link rather than at the inverter.
local link_failed = false
local REG_APC_ENABLE = 61440  -- 0xF000
local REG_APC_LIMIT  = 61441  -- 0xF001

----------------------------------------------------------------------------
-- SunSpec helpers
----------------------------------------------------------------------------

local POW10 = {
    [-6] = 1e-6, [-5] = 1e-5, [-4] = 1e-4, [-3] = 1e-3,
    [-2] = 1e-2, [-1] = 1e-1, [0] = 1,
    [1] = 10, [2] = 100, [3] = 1000, [4] = 10000, [5] = 100000, [6] = 1e6,
}

-- SunSpec scale factors use 0x8000 (= -32768 after i16 decode) as a
-- "not implemented" sentinel. Treat that as 0 (don't scale).
local function pow10(sf)
    if sf == -32768 then return 1 end
    local p = POW10[sf]
    if p ~= nil then return p end
    return 1
end

-- A value or scale factor that did not answer gives no reading, never 0.
local function scale(value, sf)
    if value == nil or sf == nil then return nil end
    return value * pow10(sf)
end

-- A register the inverter never answers costs a failed read on every poll for
-- as long as the driver keeps asking. The host counts those failures against
-- the poll whether or not the pcall caught them, so a driver that keeps
-- reporting telemetry while permanently failing one read gets the whole site
-- marked offline. Give a register three chances, then ask it again every
-- five minutes rather than never. Three rather than one: a single failure is
-- not proof, the link may just have been slow. Core keeps a poll fresh when
-- the device refuses one read and others answer, so one refused read in sixty
-- polls is cheap, and a register that answers again is back within minutes
-- instead of after a restart.
--
-- The Model 103 block read below is deliberately left out of this: when it
-- fails the driver emits nothing at all, which is the honest outcome and costs
-- no false "device is fine" claim. Bounding it would silence the driver
-- permanently after three transient blips instead of letting it recover.
--
-- FTW Core keys the device on the serial number, and its saved forecast
-- receipt holds it, so read_serial asks only in a poll whose Model 103 read
-- answered: an inverter asleep at start-up does not use up its tries. The
-- MPPT reads are asked only in such a poll too.
local GIVE_UP_AFTER = 3
local RETRY_EVERY_MS = 5 * 60 * 1000
local read_failures = {}
local last_try_ms = {}

local REG_SN = 40052

-- Every register asked for, not just the first. A short reply leaves the rest
-- nil, and a value without its scale factor is not a reading.
local function complete(regs, count)
    if regs == nil then return false end
    for i = 1, count do
        if regs[i] == nil then return false end
    end
    return true
end

local function probe_read(addr, count, kind)
    local failures = read_failures[addr] or 0
    local now_ms = host.millis()
    if failures >= GIVE_UP_AFTER
        and now_ms - last_try_ms[addr] < RETRY_EVERY_MS then
        return nil
    end
    last_try_ms[addr] = now_ms
    local ok, regs = pcall(host.modbus_read, addr, count, kind)
    if ok and complete(regs, count) then
        if failures >= GIVE_UP_AFTER then
            host.log("info", string.format(
                "SolarEdge-PV: register %d answers again", addr))
        end
        read_failures[addr] = nil
        return regs
    end
    failures = failures + 1
    read_failures[addr] = failures
    if failures == GIVE_UP_AFTER then
        host.log("info", string.format(
            "SolarEdge-PV: register %d did not answer %d times; asking again "
            .. "every %d minutes", addr, GIVE_UP_AFTER,
            math.floor(RETRY_EVERY_MS / 60000)))
    end
    return nil
end

-- Read a contiguous Model 103 block starting at 40069 so every value
-- and every paired scale factor come from the same Modbus transaction.
-- Returns the raw register slice, or nil on error.
--
-- NOT bounded by probe_read on purpose. This is the driver's whole data
-- block: when it does not answer, driver_poll returns without emitting, so the
-- failing read is already the honest report that the device is unreadable, not
-- a claim that everything is fine. A device that recovers must be able to come
-- back on the next poll.
local function read_inverter_block()
    -- 40069..40120 covers the header (id + len) + everything we care
    -- about: AC V/A/W + SFs, DC V/A/W + SFs, temperatures + SF, state.
    local ok, regs = pcall(host.modbus_read, 40069, 52, "holding")
    if not ok or not complete(regs, 52) then return nil end
    return regs
end

-- Offset helper: Model 103 data starts at doc offset 40069 → Lua index 1.
-- reg(40083) -> regs[40083 - 40069 + 1] = regs[15]
local function reg(regs, addr)
    return regs[addr - 40069 + 1]
end

local function decode_ascii(regs, n)
    local s = ""
    for i = 1, n do
        local r = regs[i] or 0
        local hi = math.floor(r / 256)
        local lo = r % 256
        if hi > 32 and hi < 127 then s = s .. string.char(hi) end
        if lo > 32 and lo < 127 then s = s .. string.char(lo) end
    end
    return s
end

-- Serial number (SunSpec common block, 40052-40067). Called only after the
-- Model 103 block has answered in this poll, so an inverter that is asleep or
-- held by another Modbus client does not use up the serial's three chances;
-- they go on reads the inverter is answering.
local function read_serial()
    if sn_read then return end
    local sn_regs = probe_read(REG_SN, 16, "holding")
    if sn_regs then
        local sn = decode_ascii(sn_regs, 16)
        if #sn > 0 then
            host.set_sn(sn)
            sn_read = true
        end
    end
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

----------------------------------------------------------------------------
-- Discovery (driver_fingerprint, read-only)
----------------------------------------------------------------------------
-- A SolarEdge names itself in the SunSpec common block: the maker at 40004
-- and the serial number at 40052. With a grid meter where the solaredge
-- driver reads it, that driver is the better one, and this one says it is
-- less sure. It still answers: an older inverter refuses the input registers
-- solaredge reads, and this driver reads it.
--
-- These reads do not go through probe_read, which counts misses for
-- driver_poll.
local function fingerprint_read(addr, count)
    local ok, regs = pcall(host.modbus_read, addr, count, "holding")
    if ok and complete(regs, count) then return regs end
    return nil
end

-- A SunSpec device starts with "SunS" at 40000 and its common block: the
-- block's id and length at 40002, the maker at 40004, the serial number at
-- 40052. One read takes all of it, as SolarEdge's own tools read it.
local SUNSPEC_AT = 40000
local SUNSPEC_COMMON_REGS = 69

-- from_common picks count registers at addr out of that one read.
local function from_common(common, addr, count)
    local out = {}
    for i = 1, count do out[i] = common[addr - SUNSPEC_AT + i] end
    return out
end

-- SunSpec lays a device's models end to end. Each starts with its id and its
-- length, and the next starts where it ends: the common block first, at
-- 40002, and 0xFFFF after the last. What sits before the grid meter differs
-- between inverters, so the chain is followed to it, not counted on.
--
-- id and length are the common block's own, already read. Returns the address
-- of the first meter model in the form the solaredge driver reads (201-204,
-- integers with scale factors), false when the chain ends without one, and
-- nil when a read failed before either was known.
local SUNSPEC_FIRST_MODEL = 40002
local SUNSPEC_END = 0xFFFF
local SUNSPEC_MODELS_AT_MOST = 16

local function sunspec_meter_model(read, id, length)
    local addr = SUNSPEC_FIRST_MODEL
    for _ = 1, SUNSPEC_MODELS_AT_MOST do
        if id == SUNSPEC_END or id == 0 or length == 0 then return false end
        if id >= 201 and id <= 204 then return addr end
        addr = addr + 2 + length
        if addr > 65534 then return false end
        local head = read(addr, 2)
        if head == nil then return nil end
        id, length = head[1], head[2]
    end
    return false
end

-- The solaredge driver reads the grid meter's model here and nowhere else:
-- the first meter of an inverter whose own model is followed by the meter's
-- common block (40121).
local SOLAREDGE_METER_MODEL_ADDR = 40188

function driver_fingerprint()
    local common = fingerprint_read(SUNSPEC_AT, SUNSPEC_COMMON_REGS)
    if common == nil then return nil end
    if common[1] ~= 0x5375 or common[2] ~= 0x6E53 then return false end -- "SunS"
    if decode_ascii(from_common(common, 40004, 16), 16):sub(1, 9) ~= "SolarEdge" then return false end
    -- A meter anywhere else, none, or a chain that could not be read: this
    -- driver reads what there is to read.
    local meter = sunspec_meter_model(fingerprint_read, common[3], common[4]) == SOLAREDGE_METER_MODEL_ADDR
    return true, {
        make = "SolarEdge",
        serial = decode_ascii(from_common(common, 40052, 16), 16),
        confidence = meter and 0.6 or 0.95,
    }
end

function driver_init(config)
    host.set_make("SolarEdge")
    if type(config) == "table" then
        local n = tonumber(config.nominal_w)
        if n and n > 0 then
            nominal_w = n
            host.log("info", "SolarEdge-PV: nominal_w = " .. tostring(nominal_w) .. " W (curtail enabled)")
        end
    end
    if nominal_w <= 0 then
        host.log("info", "SolarEdge-PV: nominal_w not set in config — curtail action will be unavailable")
    end
end

function driver_poll()
    -- ---- Model 103 in one shot: value + SF reads are atomic ----
    local regs = read_inverter_block()
    if regs == nil then
        host.log("warn", "SolarEdge: inverter block read failed")
        return 5000
    end

    -- AC power: 40083 I16, SF at 40084 — read from the same snapshot.
    local ac_w_sf = host.decode_i16(reg(regs, 40084))
    local ac_w    = scale(host.decode_i16(reg(regs, 40083)), ac_w_sf)

    -- Frequency: 40085 U16, SF at 40086
    local hz_sf = host.decode_i16(reg(regs, 40086))
    local hz    = scale(reg(regs, 40085), hz_sf)

    -- Lifetime Wh: 40093-40094 U32 BE, SF at 40095
    local energy_sf  = host.decode_i16(reg(regs, 40095))
    local lifetime_wh = scale(host.decode_u32_be(reg(regs, 40093), reg(regs, 40094)), energy_sf)

    -- Heat-sink temperature: 40103 I16, SF at 40106
    local temp_sf = host.decode_i16(reg(regs, 40106))
    local temp_c  = scale(host.decode_i16(reg(regs, 40103)), temp_sf)

    -- MPPT readings live outside Model 103 (in SolarEdge's proprietary
    -- block past the standard inverter model), so they need their own
    -- reads. Many models do not have them. A value whose register, or whose
    -- scale factor, did not answer is left out: 0 V would read as a string
    -- that produces nothing, which is a claim, not an absence.
    local mppt_a_sf, mppt_v_sf = nil, nil
    local mppt_sf_regs = probe_read(40123, 2, "holding")
    if mppt_sf_regs then
        mppt_a_sf = host.decode_i16(mppt_sf_regs[1])
        mppt_v_sf = host.decode_i16(mppt_sf_regs[2])
    end
    local mppt1_a, mppt1_v = nil, nil
    local m1_regs = probe_read(40140, 2, "holding")
    if m1_regs then
        mppt1_a = scale(m1_regs[1], mppt_a_sf)
        mppt1_v = scale(m1_regs[2], mppt_v_sf)
    end
    local mppt2_a, mppt2_v = nil, nil
    local m2_regs = probe_read(40160, 2, "holding")
    if m2_regs then
        mppt2_a = scale(m2_regs[1], mppt_a_sf)
        mppt2_v = scale(m2_regs[2], mppt_v_sf)
    end

    -- Read last: a serial read that times out starts the host's reconnect
    -- backoff, which would skip any read after it.
    read_serial()

    -- Emit PV (site convention: generation is negative W)
    host.emit("pv", {
        w           = -ac_w,
        mppt1_v     = mppt1_v,
        mppt1_a     = mppt1_a,
        mppt2_v     = mppt2_v,
        mppt2_a     = mppt2_a,
        lifetime_wh = lifetime_wh,
        temp_c      = temp_c,
    })
    local function metric(name, value)
        if value ~= nil then host.emit_metric(name, value) end
    end
    metric("pv_mppt1_v",      mppt1_v)
    metric("pv_mppt1_a",      mppt1_a)
    metric("pv_mppt2_v",      mppt2_v)
    metric("pv_mppt2_a",      mppt2_a)
    metric("inverter_temp_c", temp_c)
    metric("grid_hz",         hz)

    return 5000
end

----------------------------------------------------------------------------
-- Control (PV curtail only — PV emission is read-only)
----------------------------------------------------------------------------

-- Whether a failed write is the device's own answer: a Modbus exception other
-- than busy (0x06) or a gateway that could not reach it (0x0A, 0x0B). Anything
-- else, such as a timeout or a refused connection, says only that the link is
-- down, and nothing about what the device holds.
local LINK_EXCEPTION_CODES = { [0x06] = true, [0x0A] = true, [0x0B] = true }

local function device_refused(why)
    local text = string.lower(tostring(why))
    if string.find(text, "gateway", 1, true) or string.find(text, "busy", 1, true) then
        return false
    end
    local code = string.match(text, "exception.-code=0x(%x+)")
    if code then return not LINK_EXCEPTION_CODES[tonumber(code, 16)] end
    return string.find(text, "modbus exception", 1, true) ~= nil
        or string.find(text, "illegal", 1, true) ~= nil
end

-- See solaredge.lua write_apc for the FC 0x10 atomic-write rationale.
local function write_apc(enable, limit_pct)
    local err = host.modbus_write_multi(REG_APC_ENABLE, { enable, limit_pct })
    if err ~= nil and err ~= "" then
        link_failed = not device_refused(err)
        return false, tostring(err)
    end
    link_failed = false
    return true, nil
end

local function apply_curtail(power_w)
    if nominal_w <= 0 then
        host.log("warn",
            "SolarEdge-PV: curtail requested but nominal_w not configured; ignoring")
        return false
    end
    if power_w == nil or power_w < 0 then power_w = 0 end
    local pct = math.floor((power_w / nominal_w) * 100 + 0.5)
    if pct < 0   then pct = 0   end
    if pct > 100 then pct = 100 end

    -- Marked before the write: a write that failed may still have landed.
    curtail_active = true
    local ok, err = write_apc(1, pct)
    if not ok then
        host.log("warn", "SolarEdge-PV: write APC enable+limit failed: " .. err)
        return false
    end
    host.log("info",
        "SolarEdge-PV: curtail " .. tostring(pct) .. "% (" .. tostring(power_w) ..
        " W of " .. tostring(nominal_w) .. " W nominal)")
    return true
end

local function release_curtail()
    local ok, err = write_apc(0, 100)
    if not ok then
        host.log("warn", "SolarEdge-PV: release APC enable+limit failed: " .. err)
        return false
    end
    if curtail_active then
        host.log("info", "SolarEdge-PV: curtail released (APC_LIMIT=100, APC_ENABLE=0)")
    end
    curtail_active = false
    return true
end

function driver_command(action, power_w, cmd)
    release_try_ms = nil
    if action == "curtail" then
        return apply_curtail(power_w)
    elseif action == "curtail_disable" or action == "deinit" then
        return release_curtail()
    end
    host.log("debug", "SolarEdge-PV: ignoring unsupported action=" .. tostring(action))
    return false
end

function driver_default_mode()
    -- Release any cap, so the panels produce normally. Core also runs this at
    -- every start, when an FTW that stopped mid-curtail may have left one.
    -- Core reads true (or nothing) as "stood down" and stops retrying, so a
    -- refused release is false once FTW has tried to set a cap in this run.
    -- Before that a refusal reports held: the inverter may not have the APC
    -- registers. A release lost on the link is always false and goes out again
    -- on the next call, because a cap may still be there.
    local now = host.millis()
    if release_try_ms and now - release_try_ms < RELEASE_RETRY_MS then
        return not curtail_active
    end
    if not release_curtail() and link_failed then return false end
    release_try_ms = now
    return not curtail_active
end

function driver_cleanup()
    release_curtail()
end
