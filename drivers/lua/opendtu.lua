-- Hoymiles via OpenDTU HTTP Driver (community, untested)
-- Emits: PV
-- REST API on port 80
-- Reads /api/livedata/status and sums all inverters
-- OpenDTU has no grid meter. The inverters' AC output is PV, so this driver
-- sends no meter.
-- Sign convention: PV W is negative (generation)

PROTOCOL = "http"

-- Module state
local base_url = nil

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

-- HTTP GET + JSON decode with error handling
local function http_get_json(path)
    local ok, body = pcall(host.http_get, base_url .. path)
    if not ok or not body then return nil end
    local ok2, data = pcall(host.json_decode, body)
    if not ok2 or not data then return nil end
    return data
end

-- The number in OpenDTU's {v: value, u: unit, d: digits} objects, or nil when
-- the inverter did not give it.
local function field_val(obj, key)
    if not obj then return nil end
    local field = obj[key]
    if type(field) == "table" then field = field.v end
    return tonumber(field)
end

----------------------------------------------------------------------------
-- Driver interface
----------------------------------------------------------------------------

function driver_init(config)
    local port = config.port or 80
    base_url = "http://" .. config.host .. ":" .. port
    host.set_make("Hoymiles")
end

function driver_poll()
    local data = http_get_json("/api/livedata/status")
    if not data or not data.inverters then return 5000 end

    -- nil until an inverter has given the value.
    local total_dc_w = nil
    local ac_voltage = nil
    local ac_frequency = nil
    local total_yield_wh = 0
    local yield_complete = true

    for _, inv in ipairs(data.inverters) do
        local yield_kwh = nil
        if inv.reachable then
            -- OpenDTU AC structure: AC["0"] has Power, Voltage, Current, Frequency
            local ac = inv.AC and (inv.AC["0"] or inv.AC[0])
            ac_voltage = field_val(ac, "Voltage") or ac_voltage
            ac_frequency = field_val(ac, "Frequency") or ac_frequency

            -- DC channels are keyed as "0", "1", etc.
            for _, ch in pairs(inv.DC or {}) do
                if type(ch) == "table" then
                    local dc_p = field_val(ch, "Power")
                    if dc_p then total_dc_w = (total_dc_w or 0) + dc_p end
                end
            end

            local inv_data = inv.INV and (inv.INV["0"] or inv.INV[0])
            yield_kwh = field_val(inv_data, "YieldTotal")
        end
        if yield_kwh then
            total_yield_wh = total_yield_wh + yield_kwh * 1000
        else
            yield_complete = false
        end
    end

    -- PV W is negative for generation. The lifetime total goes out only when
    -- every inverter gave its own: a sum that misses one drops, and then reads
    -- as a counter that started over.
    if total_dc_w then
        host.emit("pv", {
            W                   = -total_dc_w,
            total_generation_Wh = yield_complete and total_yield_wh or nil,
        })
    end
    if ac_frequency then host.emit_metric("grid_hz", ac_frequency, "Hz") end
    if ac_voltage then host.emit_metric("inverter_ac_v", ac_voltage, "V") end

    return 5000
end

function driver_cleanup()
    base_url = nil
end
