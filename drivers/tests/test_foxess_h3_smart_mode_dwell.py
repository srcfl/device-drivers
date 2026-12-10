"""Near-full mode dwell, and a restart that must not keep a stale setpoint.

On 2026-12-05 the 0.12.3 overlay was rolled back at 12:40. SoC was 96%.
Core's target flipped between 0 and +300–450 W while house load swung
1.2–2.1 kW every 20–40 s, and the driver changed mode four times in
180 s. The restart also discharged on a setpoint the previous process
had left behind, at target 0.
"""

from __future__ import annotations

import math

from test_foxess_h3_smart import DRIVER, fixture_registers, run_lua

EFF = 0.977


def ac_term(pv: float) -> int:
    return math.floor(pv * EFF + 0.5)


def plant(pv: int, soc: int, load: int) -> str:
    return f"""
host._modbus_registers.holding[39279] = {{0, {pv}, 0, 0, 0, 0, 0, 0}}
host._modbus_registers.holding[37612] = {soc}
host._modbus_registers.holding[39225] = 0
host._modbus_registers.holding[39226] = {load}
host._modbus_registers.holding[39237] = 0
host._modbus_registers.holding[39238] = 0
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
"""


def run(body: str) -> dict[str, str]:
    return run_lua(f"""
{fixture_registers()}
host._modbus_registers.holding[46018] = {{0, 6000}}
dofile("{DRIVER}")
driver_init({{}})
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
{body}
local changes = host._metrics["foxess_mode_changes"]
print("CHANGES " .. tostring(changes and changes.value or 0))
print("RC " .. tostring(host._modbus_registers.holding[46001]))
local hi = host._modbus_registers.holding[46003]
local lo = host._modbus_registers.holding[46004]
if hi == nil or lo == nil then
  print("SP nil")
else
  local raw = hi * 65536 + lo
  if raw >= 2147483648 then raw = raw - 4294967296 end
  print("SP " .. raw)
end
local ref = host._metrics["foxess_pv_ref_w"]
print("PREF " .. tostring(ref and ref.value or "nil"))
""")


def test_target_and_load_swings_at_96_change_mode_at_most_once():
    """12:36–12:40: SoC 96%, target 0 ↔ +300–450 W, load 1.2–2.1 kW.

    Six steps, 30 s apart, cover 180 s. At most one mode change.
    """
    steps = [
        (0, 1200), (350, 2100), (0, 1500),
        (450, 1800), (0, 1200), (300, 2100),
    ]
    body = ""
    for i, (target, load) in enumerate(steps):
        body += "host._millis_counter = host._millis_counter + 30000\n"
        body += plant(400, 96, load)
        body += f'driver_command("battery", {target})\n'
        body += f'print("STEP{i} " .. tostring(host._metrics["foxess_mode_changes"] and host._metrics["foxess_mode_changes"].value or 0))\n'
    out = run(body)
    assert int(float(out["CHANGES"])) <= 1
    for i in range(6):
        assert int(float(out[f"STEP{i}"])) <= 1


def test_large_discharge_inside_house_load_is_not_held_for_two_minutes():
    """A −2000 W discharge with the house at 3000 W releases on the
    next poll, not after the 120 s small-signal dwell."""
    out = run(
        plant(400, 98, 3000)
        + 'driver_command("battery", -2000)\n'
        + 'print("AFTER_CMD " .. tostring(host._modbus_registers.holding[46001]))\n'
        + plant(400, 98, 3000)
    )
    assert out["AFTER_CMD"] == "1"
    assert out["RC"] == "0"


def test_restart_drops_a_stale_setpoint_before_any_read():
    out = run_lua(f"""
{fixture_registers()}
host._modbus_registers.holding[46001] = 1
host._modbus_registers.holding[46003] = 0
host._modbus_registers.holding[46004] = 2500
dofile("{DRIVER}")
driver_init({{}})
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
local first_bus = nil
for _, c in ipairs(host._calls) do
  if c.func == "modbus_read" or c.func == "modbus_write"
     or c.func == "modbus_write_multiple" then
    first_bus = c
    break
  end
end
print("FIRST " .. tostring(first_bus and first_bus.func))
print("FIRST_ADDR " .. tostring(first_bus and first_bus.args[1]))
print("FIRST_VAL " .. tostring(first_bus and first_bus.args[2]))
print("RC " .. tostring(host._modbus_registers.holding[46001]))
driver_command("battery", 0)
local hi = host._modbus_registers.holding[46003]
local lo = host._modbus_registers.holding[46004]
local raw = hi * 65536 + lo
print("SP " .. raw)
""")
    assert out["FIRST"] == "modbus_write"
    assert out["FIRST_ADDR"] == "46001"
    assert out["FIRST_VAL"] == "0"
    assert out["RC"] == "1" or out["SP"] != "2500"
    assert int(out["SP"]) != 2500


def test_pv_ref_decays_instead_of_sticking_to_curtailed_pv():
    """A cap was written, then PV sits on it at SoC 98%. pv_ref must
    not remain at that curtailed sample across later polls."""
    cap = ac_term(2000)
    out = run(
        plant(2000, 90, 500)
        + 'driver_command("battery", 0)\n'
        + plant(cap, 98, 500)
        + plant(cap, 98, 500)
        + plant(cap, 98, 500)
    )
    assert out["PREF"] == "nil" or float(out["PREF"]) < cap
