-- CTC EcoZenith i250/i255 heat pump controller — Modbus TCP.
--
-- Emits: metrics only, via host.emit_metric. A heat pump is a load, and this
-- driver never emits a meter, so it does no sign conversion and cannot
-- double-count against the site's grid meter.
-- Control: heat curve offset, hot water mode, price mode and SmartGrid, each
-- held and handed back by itself (release_alone). Nothing is written until
-- FTW is told to. See CONTROL below.
--
-- SOURCE
--   CTC "BMS via TCP/IP" register list, Swedish and English editions, the
--   manifest's upstream_docs. Read with function code 3 (holding), offset 0:
--   the register number in the list is the address on the wire, no -1.
--   Every value is a signed 16-bit integer; the list gives each one's factor
--   (0.1 for temperatures, kW and RPS; 1 for codes).
--
--   The list has one column per controller family. A register is read here
--   only when the EcoZenith i250 column is marked; the i255 is that
--   controller's successor and the list names it explicitly in its
--   control-register notes.
--
-- WHAT THE DEVICE DOES THAT THE LIST DOES NOT SAY
--   Measured on an EcoZenith i255, display software 2024-07-19, on
--   2026-11-10:
--   - A request for an address the controller does not have gets NO reply:
--     no Modbus exception, the request just times out, and the next
--     connection may be reset. That is why every read here is a documented
--     i250 register, and why each one is bounded by probe_read below.
--   - A documented register whose sensor is not fitted answers 0, not an
--     error. Room temperature 1 (62203) read 0 on a pump with no room
--     sensor; an unconnected sensor elsewhere read -999.9. Both are treated
--     as absent for the temperatures where 0 cannot be a real reading.
--   - One open connection served 18 reads in 0.16 s. It is a normal Modbus
--     TCP server once it is only asked about registers it has.
--   - It serves one client at a time. While FTW held its connection on
--     2026-11-11, a second client was reset on its first request, every
--     time. Another BMS, a phone app over Modbus or a test script therefore
--     makes FTW's reads fail for as long as it is connected; see the back-off
--     in probe_read.
--
-- WHAT THE TEMPERATURES ARE, CHECKED AGAINST THE DISPLAY (2026-11-11)
--   - 62011 "Heating system 1: Primary flow" is the flow to the heating
--     system after the mixing valve: hp_flow_temp_c. The display showed
--     23 °C flow with setpoint 24 °C, and 62007 "Heating system 1:
--     Temperature setpoint primary flow" read 24.0: hp_flow_setpoint_c.
--   - 62006 "Radiator Water" is not that flow. It is the tank water the
--     mixing valve draws from, shown on the display as radiator water 35 °C
--     with setpoint 35 °C while the flow was 23-25 °C. Its setpoint matched
--     the lower tank setpoint (62274). hp_radiator_temp_c keeps CTC's name.
--
-- POWER
--   The controller does not report the compressor's electrical input. The
--   current registers (62171-62173) are the house's incoming phases, read
--   from the controller's own current transformers when they are fitted,
--   not the pump's draw, and they read 0 when they are not. So without the
--   owner's own figure this driver emits no hp_power_w. With it (config
--   compressor_input_w at compressor_rps, measured or from the data sheet)
--   the driver scales that input by the current speed and adds the immersion
--   heaters, which the controller does report. See ESTIMATE below.
--
-- OPTIONAL CONFIG (all owner figures, no defaults)
--   compressor_input_w, compressor_rps  electrical input at that speed;
--                                        both, or nothing is estimated
--   carnot_fraction (0.5), max_cop (6)  the COP model, as Core's planner
--   house_heat_w_per_k, house_ref_c     house_heat_w = w_per_k x (flow -
--                                        ref_c); both, or it is not emitted
--   Measured on an EcoZenith i255 with an EcoAir 610M, 2026-11-17: the house
--   load rose about 33 W per rps over a week, so compressor_input_w 2640 at
--   compressor_rps 80, which the 610M data sheet (2.2-2.4 kW at full speed)
--   agrees with within the noise.
--
-- SETUP ON THE PUMP
--   Display menu Installer/Define/Remote control: define "Modbus TCP". CTC
--   says only displays with three connection ports can do BMS over TCP/IP.
--
-- Config example (config.yaml):
--   drivers:
--     - name: ctc
--       lua: drivers/ctc_ecozenith.lua
--       capabilities:
--         modbus:
--           host: <pump-ip>
--           port: 502
--           unit_id: 1

PROTOCOL = "modbus"

DRIVER = {
  host_api_min = 1,
  host_api_max = 1,
  id           = "ctc_ecozenith",
  name         = "CTC EcoZenith i250/i255",
  manufacturer = "CTC",
  version      = "0.4.0",
  protocols    = { "modbus" },
  capabilities = { "heatpump" },
  description  = "CTC EcoZenith i250/i255 heat pump controller via Modbus TCP (BMS). Controls the heat curve offset, hot water mode, price mode and SmartGrid. Reads temperatures, compressor speed and status, immersion heater power, heat curve settings, and, with the owner's figures, estimated electrical input and heat to the house and to hot water.",
  homepage     = "https://www.ctc.se",
  authors      = { "hannesb90", "Claude (Anthropic)" },
  tested_models = { "EcoZenith i255" },
  verification_status = "experimental",
  verification_notes  = "One EcoZenith i255 (display software 2024-07-19): every register read on 2026-11-10, then two polls in FTW's Lua runtime; ran as an FTW driver on that pump on 2026-11-11. The back-off is tested in the harness only. An earlier version of the same controls held the curve offset (-3 to +2 °C) and the hot water modes on that pump from 2026-11-30, and SmartGrid blocking on six days until 2026-12-09. 0.3.0 ran there on 2026-12-16 (display software 2026-06-10): blocking, curve offset and hot water economy held at once and released one by one, then hot water comfort. The pump's own setpoints followed blocking, the curve and comfort; economy changed none of those read. Comfort left the pump five minutes after the last write. The price mode has not been tried. Nothing has run on an i250.",
  controls = {
    {
      id       = "set_flow_offset",
      release_alone = true,
      asset = "space_heat", strategy = "curve_offset", device_hold_max_s = 300,
      label    = "Heat curve offset",
      evidence = "write_ack",
      input    = { type = "number", min = -3, max = 3, step = 0.5, unit = "°C" },
    },
    {
      id       = "set_dhw_mode",
      release_alone = true,
      asset = "dhw", strategy = "discrete_mode", device_hold_max_s = 300,
      label    = "Hot water mode (0 economy, 1 normal, 2 comfort)",
      evidence = "write_ack",
      input    = { type = "number", min = 0, max = 2, step = 1 },
    },
    {
      id       = "set_el_price_mode",
      release_alone = true,
      label    = "Electricity price mode (1 low, 2 normal, 3 high)",
      evidence = "write_ack",
      input    = { type = "number", min = 1, max = 3, step = 1 },
    },
    {
      id       = "set_smartgrid",
      release_alone = true,
      asset = "space_heat", strategy = "discrete_mode", device_hold_max_s = 300,
      label    = "SmartGrid via BMS DI0 (A) / DI1 (B): 0 normal, 1 low price, 2 overcapacity, 3 blocking",
      evidence = "write_ack",
      input    = { type = "number", min = 0, max = 3, step = 1 },
    },
  },
  connection_defaults = {
    port    = 502,
    unit_id = 1,
  },
}

-- Registers, as numbered in CTC's list. Each is in the i250 column.
local REG_BLOCK_START   = 62000 -- 62000..62015 in one read
local BLOCK_COUNT       = 16
local REG_OUTDOOR       = 62000 -- Outdoor temperature, 0.1 °C
local REG_STATUS        = 62005 -- Status code, see STATUS below
local REG_RADIATOR      = 62006 -- Radiator water, 0.1 °C
local REG_HS1_FLOW_SET  = 62007 -- Heating system 1: primary flow setpoint, 0.1 °C
local REG_HS1_FLOW      = 62011 -- Heating system 1: primary flow, 0.1 °C
local REG_RETURN        = 62015 -- Return temp, 0.1 °C
local REG_HP1_STATUS    = 62017 -- Heat pump 1 (A1) status code
local REG_HP1_IN        = 62027 -- Heat pump 1 (A1) HP in, 0.1 °C
local REG_HP1_OUT       = 62037 -- Heat pump 1 (A1) HP out, 0.1 °C
local REG_HP1_SW        = 62157 -- Heat pump 1 (A1) software version
local REG_IMMERSION     = 62168 -- 62168 upper, 62169 lower: 0.1 kW
local REG_HP1_RPS       = 62193 -- Heat pump 1 (A1) current RPS, 0.1
local REG_ROOM1         = 62203 -- Current room temp 1, 0.1 °C
local REG_DISPLAY_SW    = 62244 -- 62244 month*100+day, 62245 year
local REG_PRODUCT_TYPE  = 62253 -- Product type code
local REG_LOWER_TANK_SET = 62274 -- Lower tank setpoint, 0.1 °C
-- 62275 (DHW lower) sits between these two but is not in the i250 column,
-- so the two are read singly: a controller without it would not answer a
-- read that spans it, and the DHW top temperature would go with it.
local REG_HW_TOP         = 62276 -- DHW top temperature, 0.1 °C
local REG_HS1_ROOM_SET  = 61509 -- Heating system 1: room setting, 0.1 °C
local REG_HS1_INCLINE   = 61513 -- Heating system 1: curve inclination, 0.1
local REG_HS1_ADJUST    = 61517 -- Room 1: curve adjustment, 0.1 °C

-- An unconnected sensor. CTC uses -999.9 for it.
local SENSOR_OPEN = -9990

local POLL_MS = 30000

-------------------------------------------------------------------------------
-- Bounded reads. A register that does not answer three polls in a row is
-- backed off: skipped for 1, 2, 4 ... polls, at most MAX_SKIP_POLLS, then
-- tried again. On this controller a missing register costs a full timeout,
-- so paying it every poll would be an outage arriving slowly. It is never
-- given up for good: the controller also refuses reads for a while when
-- another client holds its connection, and a driver that gave up then stayed
-- offline until restart although the pump was answering again.
-------------------------------------------------------------------------------

local BACK_OFF_AFTER = 3
local MAX_SKIP_POLLS = 20 -- 10 min at POLL_MS
local read_failures = {}
local skip_until = {}
local poll_no = 0

local function probe_read(addr, count)
    if skip_until[addr] and poll_no < skip_until[addr] then return nil end
    local ok, regs = pcall(host.modbus_read, addr, count, "holding")
    if ok and regs then
        for i = 1, count do
            if regs[i] == nil then ok = false break end
        end
    end
    if ok and regs then
        if (read_failures[addr] or 0) >= BACK_OFF_AFTER then
            host.log("info", string.format("CTC: register %d answers again", addr))
        end
        read_failures[addr] = nil
        skip_until[addr] = nil
        return regs
    end
    local failures = (read_failures[addr] or 0) + 1
    read_failures[addr] = failures
    if failures >= BACK_OFF_AFTER then
        -- Doubled by hand: FTW runs Lua 5.1 (gopher-lua), which has no
        -- `<<`, and with 32-bit integers 1 << 32 is 0, which would put a
        -- register that stays silent back on every poll.
        local wait = 1
        for _ = 1, failures - BACK_OFF_AFTER do
            wait = wait * 2
            if wait >= MAX_SKIP_POLLS then
                wait = MAX_SKIP_POLLS
                break
            end
        end
        skip_until[addr] = poll_no + 1 + wait
        if failures == BACK_OFF_AFTER then
            host.log("info", string.format(
                "CTC: register %d did not answer %d times; retrying less " ..
                "often, at most every %d polls", addr, BACK_OFF_AFTER, MAX_SKIP_POLLS))
        end
    end
    return nil
end

local function s16(raw)
    if raw == nil then return nil end
    return host.decode_i16(raw)
end

-- A temperature in 0.1 °C, or nil when the sensor is open.
local function temp(raw)
    local v = s16(raw)
    if v == nil or v <= SENSOR_OPEN then return nil end
    return v / 10
end

-- The same, for a sensor that reads exactly 0 when it is not fitted. Only
-- for places where 0.0 °C is not a real reading in operation: a room, a
-- hot-water tank.
local function fitted_temp(raw)
    local v = s16(raw)
    if v == nil or v == 0 then return nil end
    return temp(raw)
end

local function emit(name, value, unit)
    if value ~= nil then host.emit_metric(name, value, unit) end
end

-------------------------------------------------------------------------------
-- Identity, read once and bounded.
-------------------------------------------------------------------------------

local identity_tries = 0
local identity_done = false
local IDENTITY_ATTEMPTS = 3

local function read_identity()
    if identity_done or identity_tries >= IDENTITY_ATTEMPTS then return end
    identity_tries = identity_tries + 1
    local product = probe_read(REG_PRODUCT_TYPE, 1)
    local sw = probe_read(REG_DISPLAY_SW, 2)
    local hp_sw = probe_read(REG_HP1_SW, 1)
    if product then
        -- CTC's list gives no table for this code; it is reported as the
        -- number so two controllers can at least be told apart.
        host.set_model(string.format("EcoZenith (product type %d)", product[1]))
        emit("hp_ctc_product_type", product[1], "")
    end
    if sw then
        local md, year = sw[1], sw[2]
        host.log("info", string.format("CTC: display software %04d-%02d-%02d",
            year, math.floor(md / 100), md % 100))
    end
    if hp_sw then
        emit("hp_ctc_hp1_software", hp_sw[1], "")
    end
    identity_done = product ~= nil
end

-------------------------------------------------------------------------------
-- Entry points
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- ESTIMATE (only with the owner's figures; see OPTIONAL CONFIG)
--
-- hp_power_w      electrical input: compressor + both immersion heaters.
--                 Compressor = compressor_input_w * rps / compressor_rps.
-- space_heat_w    heat to the house: compressor input x COP while the pump
--                 heats the lower tank (62005 status 1 HP lower, 3 HP + Add,
--                 4 HC, 8 Heating mix), plus the immersion heaters while the
--                 controller reports additional heat for the house (2, 3, 4,
--                 8). 0 while the pump charges hot water (62005 0 HP upper or
--                 5 DHW, or 62017 33 Charge DHW) or defrosts (62017 4). Not
--                 emitted in a state whose heat cannot be placed (pool, wood,
--                 DHW/HC, cooling, swap), so a twin sees a gap, not a guess.
-- dhw_heat_w      the same for hot water, so the two add up.
-- house_heat_w    heat the house's loops receive, from the water sent to
--                 them rather than from the compressor. The tank lies between
--                 the compressor and the house, so the compressor cycles
--                 while the flow holds steady. On one house with underfloor
--                 loops a twin learnt from this far better than from
--                 space_heat_w (12 h error 0.35 K against 0.54 K, 2026-12-02).
--
-- COP is the same model as FTW's planner: a share of the ideal COP between
-- the outdoor air and the pump's outlet plus 5 K, capped at max_cop and
-- never below 1. Every value is an estimate; the pump measures none of them.
-------------------------------------------------------------------------------
local SINK_APPROACH_K = 5
local SPACE_STATUS = { [1] = true, [3] = true, [4] = true, [8] = true }
local ADD_STATUS   = { [2] = true, [3] = true, [4] = true, [8] = true }
local DHW_STATUS   = { [0] = true, [5] = true }
local HP_DEFROST, HP_CHARGE_DHW = 4, 33

local rating = nil -- { input_w, rps, carnot, max_cop }
local house = nil  -- { w_per_k, ref_c }

local function cop(outdoor_c, outlet_c, carnot, max_cop)
    if outdoor_c == nil or outlet_c == nil then return nil end
    local sink = outlet_c + SINK_APPROACH_K + 273.15
    local lift = sink - (outdoor_c + 273.15)
    if lift <= 1 then return max_cop end
    return math.max(1, math.min(max_cop, carnot * sink / lift))
end

local function estimate(r)
    if not rating or r.rps == nil or r.imm_upper == nil or r.imm_lower == nil then return end
    local comp_w = math.max(0, r.rps) / rating.rps * rating.input_w
    local imm_w = r.imm_upper + r.imm_lower
    host.emit_metric("hp_compressor_input_w", comp_w, "W")
    host.emit_metric("hp_power_w", comp_w + imm_w, "W")
    if r.status == nil or r.hp_status == nil then return end

    local c = cop(r.outdoor, r.outlet, rating.carnot, rating.max_cop)
    local comp_heat = 0
    if comp_w > 0 then
        if c == nil then return end
        comp_heat = comp_w * c
    end
    local to_dhw = DHW_STATUS[r.status] or r.hp_status == HP_CHARGE_DHW
    local to_space = SPACE_STATUS[r.status] and not to_dhw
    if not to_dhw and not to_space and not ADD_STATUS[r.status] and comp_w > 0 then
        return -- heat goes somewhere this driver cannot place
    end
    if r.hp_status == HP_DEFROST then comp_heat = 0 end
    local space, dhw = 0, 0
    if to_space then space = comp_heat elseif to_dhw then dhw = comp_heat end
    if ADD_STATUS[r.status] then space = space + imm_w else dhw = dhw + imm_w end
    if c then host.emit_metric("hp_cop_estimate", c, "") end
    host.emit_metric("space_heat_w", space, "W")
    host.emit_metric("dhw_heat_w", dhw, "W")
end

function driver_init(config)
    host.set_make("CTC")
    config = config or {}
    rating, house = nil, nil
    local input_w, ref_rps = tonumber(config.compressor_input_w), tonumber(config.compressor_rps)
    if input_w and ref_rps and input_w > 0 and ref_rps > 0 then
        local carnot = tonumber(config.carnot_fraction) or 0.5
        local max_cop = tonumber(config.max_cop) or 6
        if carnot <= 0 or carnot > 1 then carnot = 0.5 end
        if max_cop < 1 then max_cop = 6 end
        rating = { input_w = input_w, rps = ref_rps, carnot = carnot, max_cop = max_cop }
    elseif config.compressor_input_w ~= nil or config.compressor_rps ~= nil then
        host.log("warn", "CTC: compressor_input_w and compressor_rps must both be above 0; no power is estimated")
    end
    local wk, ref = tonumber(config.house_heat_w_per_k), tonumber(config.house_ref_c)
    if wk and wk > 0 and ref then
        house = { w_per_k = wk, ref_c = ref }
    elseif config.house_heat_w_per_k ~= nil or config.house_ref_c ~= nil then
        host.log("warn", "CTC: house_heat_w_per_k (above 0) and house_ref_c are both needed; no house_heat_w is emitted")
    end
end

-------------------------------------------------------------------------------
-- CONTROL
--
-- CTC: 1000-series registers may be written freely, must be refreshed within
-- 5 minutes and reset on restart. So a held value is written every poll, and
-- the pump takes itself back if FTW stops.
--
-- held    control -> the register value to keep writing.
-- owed    controls whose normal value the pump has not accepted yet. They are
--         no longer held, so the pump resets them within 5 minutes even if
--         every retry fails.
--
-- A control with `normal` is put back at once. The two modes are not: what
-- the owner chose on the display is not known here, so writing stops and the
-- pump returns to it within 5 minutes.
local MAX_OFFSET = 3
-- SmartGrid goes through the virtual digital inputs. The display must assign
-- SmartGrid A to BMS DI0 and SmartGrid B to BMS DI1. CTC's table: A off/B off
-- normal, A off/B on low price, A on/B on overcapacity, A on/B off blocking.
-- Bit 0 = DI0 = A, bit 1 = DI1 = B.
local SG_BITS = { [0] = 0, [1] = 2, [2] = 3, [3] = 1 }

local function whole(v, min, max)
    if v == math.floor(v) and v >= min and v <= max then return v end
end

local CONTROLS = {
    -- Offset on heating system 1. Scale 0.1 °C is assumed, as for every
    -- other temperature; the list gives none for this register.
    set_flow_offset = { reg = 1023, normal = 0, raw = function(v)
        if v < -MAX_OFFSET or v > MAX_OFFSET then return nil end
        local raw = math.floor(v * 10 + 0.5)
        if raw < 0 then raw = raw + 65536 end
        return raw
    end },
    set_dhw_mode = { reg = 1007, raw = function(v) return whole(v, 0, 2) end },
    set_el_price_mode = { reg = 1005, raw = function(v) return whole(v, 1, 3) end },
    set_smartgrid = { reg = 1100, normal = 0, raw = function(v)
        return whole(v, 0, 3) and SG_BITS[v]
    end },
}
local held, owed = {}, {}

local function write(action, raw)
    local ok, err = pcall(host.modbus_write_multi, CONTROLS[action].reg, { raw })
    if ok and err == nil then return true end
    host.log("warn", "CTC: " .. action .. " write failed: " .. tostring(err))
    return false
end

-- Hands back one control and leaves the others. False when the pump did not
-- take the normal value; the next poll tries again.
local function give_back(action)
    if held[action] == nil and not owed[action] then return true end
    held[action] = nil
    local normal = CONTROLS[action].normal
    owed[action] = normal ~= nil and not write(action, normal) or nil
    return not owed[action]
end

function driver_command(action, _power_w, cmd)
    local control = CONTROLS[action]
    if not control or not cmd then return false end
    if cmd.release == true then return give_back(action) end
    local v = tonumber(cmd.offset or cmd.value)
    if v == nil or v ~= v then return false end
    local raw = control.raw(v)
    if raw == nil then return false end
    if write(action, raw) then
        held[action], owed[action] = { value = v, raw = raw }, nil
        return true
    end
    -- The pump may have taken it although no answer came. FTW is told it
    -- failed, so the value is not kept and the normal one is owed.
    held[action] = nil
    owed[action] = control.normal ~= nil or nil
    return false
end

function driver_default_mode()
    local ok = true
    for action in pairs(CONTROLS) do
        if not give_back(action) then ok = false end
    end
    return ok
end

local function keep_controls()
    for action in pairs(CONTROLS) do
        if held[action] then
            write(action, held[action].raw)
        elseif owed[action] then
            give_back(action)
        end
    end
    local function value(action, none)
        return held[action] and held[action].value or none
    end
    emit("hp_flow_offset_c", value("set_flow_offset", 0), "°C")
    emit("hp_dhw_mode_held", value("set_dhw_mode", -1), "")
    emit("hp_el_price_mode_held", value("set_el_price_mode", -1), "")
    emit("hp_smartgrid_held", value("set_smartgrid", -1), "")
end

function driver_poll()
    poll_no = poll_no + 1
    keep_controls()
    read_identity()
    local r = {}

    local block = probe_read(REG_BLOCK_START, BLOCK_COUNT)
    if block then
        local function at(reg) return block[reg - REG_BLOCK_START + 1] end
        -- Outdoor 0.0 °C is a real reading, so only the open-sensor value
        -- counts as absent here.
        r.outdoor = temp(at(REG_OUTDOOR))
        r.status = s16(at(REG_STATUS))
        emit("hp_outdoor_temp_c", r.outdoor, "°C")
        emit("hp_ctc_status", r.status, "")
        emit("hp_radiator_temp_c", temp(at(REG_RADIATOR)), "°C")
        local flow = temp(at(REG_HS1_FLOW))
        emit("hp_flow_temp_c", flow, "°C")
        if house and flow ~= nil then
            host.emit_metric("house_heat_w", math.max(0, flow - house.ref_c) * house.w_per_k, "W")
        end
        emit("hp_flow_setpoint_c", temp(at(REG_HS1_FLOW_SET)), "°C")
        emit("hp_return_temp_c", temp(at(REG_RETURN)), "°C")
    end

    local hp_status = probe_read(REG_HP1_STATUS, 1)
    if hp_status then
        r.hp_status = s16(hp_status[1])
        emit("hp_ctc_compressor_status", r.hp_status, "")
    end

    local hp_in = probe_read(REG_HP1_IN, 1)
    if hp_in then emit("hp_inlet_temp_c", temp(hp_in[1]), "°C") end

    local hp_out = probe_read(REG_HP1_OUT, 1)
    if hp_out then
        r.outlet = temp(hp_out[1])
        emit("hp_outlet_temp_c", r.outlet, "°C")
    end

    local rps = probe_read(REG_HP1_RPS, 1)
    if rps then
        r.rps = s16(rps[1]) / 10
        emit("hp_compressor_rps", r.rps, "rps")
    end

    -- The controller reports kW; the host contract is W.
    local immersion = probe_read(REG_IMMERSION, 2)
    if immersion then
        r.imm_upper = s16(immersion[1]) * 100
        r.imm_lower = s16(immersion[2]) * 100
        emit("hp_immersion_upper_w", r.imm_upper, "W")
        emit("hp_immersion_lower_w", r.imm_lower, "W")
    end

    local room = probe_read(REG_ROOM1, 1)
    if room then emit("hp_indoor_temp_c", fitted_temp(room[1]), "°C") end

    local lower_set = probe_read(REG_LOWER_TANK_SET, 1)
    if lower_set then emit("hp_lower_tank_setpoint_c", fitted_temp(lower_set[1]), "°C") end

    local hw_top = probe_read(REG_HW_TOP, 1)
    if hw_top then emit("hp_hw_top_temp_c", fitted_temp(hw_top[1]), "°C") end

    local room_set = probe_read(REG_HS1_ROOM_SET, 1)
    if room_set then emit("hp_room_setpoint_c", temp(room_set[1]), "°C") end

    local incline = probe_read(REG_HS1_INCLINE, 1)
    if incline then emit("hp_curve_inclination", s16(incline[1]) / 10, "") end

    local adjust = probe_read(REG_HS1_ADJUST, 1)
    if adjust then emit("hp_curve_adjustment_c", s16(adjust[1]) / 10, "°C") end

    -- hp_poll_ok follows the 16-register block only, on purpose: it holds the
    -- status and the main temperatures. While that block is backed off it
    -- stays 0, even if the single reads still answer, so a pump that lost
    -- its main block does not look healthy.
    estimate(r)
    host.emit_metric("hp_poll_ok", block and 1 or 0, "")
    return POLL_MS
end

function driver_cleanup()
    driver_default_mode()
end

-- THE 1000-SERIES REGISTERS, for reference
--
-- CTC's 1000-series registers are written with function code 16 and "must
-- be updated every 5 minutes, otherwise they are reset", and they also reset
-- on restart. The controller itself therefore hands the device back within
-- five minutes of the last write: a device-side hold, declared as
-- device_hold_max_s = 300 (docs/adr/0012 in srcfl/ftw).
--   1005  ElPriceMode, 1 low, 2 normal, 3 high
--   1006  Extra DHW
--   1007  DHW mode, 0 economy, 1 normal, 2 comfort
--   1010  Setpoint heat HC1
--   1023  Setpoint offset heat HC1
--   1029  Setpoint flow temp HC1
-- All are in the i250 column. 1010 and 1029 have not been written to a pump.
--
-- The settings registers are writable too, and keep their value like a
-- change on the display. On 2026-11-11 61517 (room 1 curve adjustment,
-- factor 0.1) was written on an i255 with function code 16 from -30 to 30
-- (-3.0 to +3.0 °C), with FTW's driver paused because of the one-client
-- limit above. 61517 read back 30 and the flow setpoint 62007 went from
-- 24.0 to 30.0 °C at 4 °C outdoor: the adjustment moves the curve 1:1.
