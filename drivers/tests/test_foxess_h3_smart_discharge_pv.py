"""Discharge must not keep PV pinned to an already-curtailed reading.

0.12.1 released remote control only for target 0. On 2026-12-03 after
that overlay restarted, core asked for discharge −740 to −2889 W. The
formula AC = last_pv × 0.977 + |target| used PV that was already
143–190 W, so the array stayed there and slid down while several kW of
sun were available.

Two exits while the pack cannot take surplus. A discharge no larger
than house load releases to self-use. A larger one stays in remote
control, but the PV term steps up (800 W, or half the reference) and
never follows the curtailed sample back down.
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


def test_discharge_within_house_load_releases_at_full_soc():
    """−740 W with the house using 2500 W is what self-use already does."""
    out = run(plant(190, 99, 2500) + """
local r = driver_command("battery", -740)
print("V1 " .. tostring(r))
""")
    assert out["V1"] == "true"
    assert out["RC"] == "nil"
    assert out["SP"] == "nil"
    assert out["WRITES"] == "0"


def test_discharge_slide_steps_the_pv_term_up_not_down():
    """Today's sequence: PV 190 then 150, targets −740 then −2889, SoC 99.

    House load 400 W, so both targets export. The old formula's second
    setpoint is round(150 × 0.977) + 2889 = 3036, with the PV term still
    the curtailed reading. The probe's PV term is 190 + 800 = 990.
    """
    old_second = ac_term(150) + 2889
    probed = ac_term(190 + 800) + 2889
    assert old_second == 3036
    assert probed == ac_term(990) + 2889
    assert probed > old_second
    out = run(
        plant(190, 99, 400) + """
driver_command("battery", -740)
"""
        + plant(150, 99, 400) + """
driver_command("battery", -2889)
"""
    )
    assert out["RC"] == "1"
    assert int(out["SP"]) == probed
    assert int(out["PREF"]) >= 990


def test_pv_that_follows_the_probe_is_not_pulled_back_down():
    """Once the offer is 990 W, a reading of 990 steps further up.

    A later sample of 150 W must not put the PV term back on 150.
    """
    out = run(
        plant(190, 99, 400) + """
driver_command("battery", -2000)
"""
        + plant(150, 99, 400) + """
driver_command("battery", -2000)
"""
        + plant(990, 99, 400) + """
driver_command("battery", -2000)
print("SP_UP " .. tostring(host._modbus_registers.holding[46004]))
"""
        + plant(150, 99, 400) + """
driver_command("battery", -2000)
"""
    )
    # 990 filled the previous offer, so the reference steps by max(800, 50%).
    stepped = 990 + max(800, math.floor(990 * 0.5))
    assert int(out["SP_UP"]) == ac_term(stepped) + 2000
    # A later curtailed sample must not put the PV term back on 150 W.
    # It may step the probe further up; it must not step down.
    assert int(out["SP"]) >= ac_term(stepped) + 2000
    assert int(out["SP"]) > ac_term(150) + 2000
    assert float(out["PREF"]) >= stepped
    assert int(out["RC"]) == 1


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
