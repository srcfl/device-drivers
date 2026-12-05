"""Remote control must not discharge the battery past the target.

0.12.2 stepped pv_ref to 882 W while the array stayed near 80 W. The
AC setpoint is active power, so the battery filled the gap and
discharged well past the target. The reference written under remote
control is the measured PV. Release to self-use, when discharge sits
inside house load, waits 3 polls and does not return until export has
been clearly needed for 12 polls.
"""

from __future__ import annotations

import math

from test_foxess_h3_smart import DRIVER, fixture_registers, run_lua

EFF = 0.977


def ac_term(pv: float) -> int:
    return math.floor(pv * EFF + 0.5)


def plant(pv: int, soc: int, load: int, bat_w: int = 0) -> str:
    raw = (-bat_w) & 0xFFFFFFFF
    return f"""
host._modbus_registers.holding[39279] = {{0, {pv}, 0, 0, 0, 0, 0, 0}}
host._modbus_registers.holding[37612] = {soc}
host._modbus_registers.holding[39225] = 0
host._modbus_registers.holding[39226] = {load}
host._modbus_registers.holding[39237] = {raw >> 16}
host._modbus_registers.holding[39238] = {raw & 0xFFFF}
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
"""


REPORT = r"""
local function setpoint()
  local hi = host._modbus_registers.holding[46003]
  local lo = host._modbus_registers.holding[46004]
  if hi == nil or lo == nil then return "nil" end
  local raw = hi * 65536 + lo
  if raw >= 2147483648 then raw = raw - 4294967296 end
  return tostring(raw)
end
local function writes()
  local n = 0
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_write_multiple" and c.args[1] == 46003 then
      n = n + 1
    end
  end
  return n
end
print("SP " .. setpoint())
print("RC " .. tostring(host._modbus_registers.holding[46001]))
print("WRITES " .. writes())
local ref = host._metrics["foxess_pv_ref_w"]
print("PREF " .. tostring(ref and ref.value))
"""


def run(body: str, init: str = "driver_init({})") -> dict[str, str]:
    return run_lua(f"""
{fixture_registers()}
host._modbus_registers.holding[46018] = {{0, 6000}}
dofile("{DRIVER}")
{init}
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
{body}
{REPORT}
""")


TOL = 200


def _sp_print(tag: str) -> str:
    return f"""
local hi = host._modbus_registers.holding[46003]
local lo = host._modbus_registers.holding[46004]
local sp = "nil"
if hi ~= nil and lo ~= nil then
  local raw = hi * 65536 + lo
  if raw >= 2147483648 then raw = raw - 4294967296 end
  sp = tostring(raw)
end
print("{tag} " .. sp)
print("{tag}RC " .. tostring(host._modbus_registers.holding[46001]))
"""


def test_discharge_inside_house_load_releases_after_three_polls():
    """−1500 W with the house at 2200 W. One sample does not release.

    Three polls do, and the setpoints written before that stay inside
    |target| + 200 W of battery discharge.
    """
    body = plant(80, 98, 2200) + 'driver_command("battery", -1500)\n'
    body += _sp_print("BEFORE")
    for i in range(3):
        body += plant(80, 98, 2200)
        body += _sp_print(f"P{i}")
    out = run(body)
    assert out["BEFORERC"] == "1"
    assert out["P2RC"] == "0"
    for tag in ("BEFORE", "P0", "P1"):
        if out[tag] == "nil":
            continue
        implied = int(out[tag]) - ac_term(80)
        assert implied <= 1500 + TOL


def test_unfollowed_pv_cannot_discharge_past_the_target():
    """Today's failure: PV stays ~80 W, targets −1.3 to −1.8 kW, load 677 W.

    A probe to 882 W would ask the battery for about 800 W extra. Every
    setpoint's implied discharge stays within |target| + 200 W, and the
    published reference is the measurement, not 882.
    """
    body = ""
    for i, target in enumerate((-1755, -1323, -1523, -1800, -1300)):
        body += plant(80 if i % 2 == 0 else 34, 98, 677, bat_w=-2518)
        body += f'driver_command("battery", {target})\n'
        body += _sp_print(f"T{i}")
    out = run(body)
    assert float(out["PREF"]) <= 80
    for i, target in enumerate((-1755, -1323, -1523, -1800, -1300)):
        assert out[f"T{i}RC"] == "1"
        implied = int(out[f"T{i}"]) - ac_term(80 if i % 2 == 0 else 34)
        assert implied <= -target + TOL


def test_load_cycling_around_the_target_does_not_flap():
    """House load alternating 2200 and 700 W around a −1500 W target.

    A single release is allowed. The mode must not bounce back on the
    next low-load sample.
    """
    body = ""
    for i in range(8):
        load = 2200 if i % 2 == 0 else 700
        body += plant(80, 98, load)
        body += 'driver_command("battery", -1500)\n'
        body += _sp_print(f"F{i}")
    out = run(body)
    flips = 0
    prev = None
    for i in range(8):
        rc = out[f"F{i}RC"]
        if prev is not None and rc != prev:
            flips += 1
        prev = rc
    assert flips <= 1


def test_release_holds_through_a_short_export_and_returns_after_a_minute():
    body = plant(80, 98, 2200) + 'driver_command("battery", -1500)\n'
    for _ in range(3):
        body += plant(80, 98, 2200)
    body += _sp_print("REL")
    for i in range(11):
        body += plant(80, 98, 700)
        body += 'driver_command("battery", -1500)\n'
    body += _sp_print("STILL")
    body += plant(80, 98, 700)
    body += 'driver_command("battery", -1500)\n'
    body += _sp_print("BACK")
    out = run(body)
    assert out["RELRC"] == "0"
    assert out["STILLRC"] == "0"
    assert out["BACKRC"] == "1"
    implied = int(out["BACK"]) - ac_term(80)
    assert implied <= 1500 + TOL


def test_explicit_curtail_still_caps_an_export_discharge():
    out = run(
        plant(190, 99, 400) + """
driver_command("curtail", 600)
driver_command("battery", -2889)
"""
        + plant(150, 99, 400),
        init="driver_init({ _supports_pv_curtail = true })",
    )
    assert out["RC"] == "1"
    assert out["SP"] == "600"


def test_unchanged_pv_at_full_soc_still_uses_that_reading():
    """A steady 3000 W is not evidence of curtailment, so discharge
    stays pv × 0.977 + |target| and remote control stays on."""
    out = run(plant(3000, 99, 0) + """
driver_command("battery", -1000)
""" + plant(3000, 99, 0))
    assert out["RC"] == "1"
    assert int(out["SP"]) == ac_term(3000) + 1000
