"""Hold-at-zero must not ratchet PV down when the pack cannot store it.

46003/46004 is the inverter's AC active power, export-positive. Writing
PV × 0.977 at target 0 pins a battery that can still charge. A full
pack cannot take the surplus, so the inverter curtails PV to that
number, the next poll reads the curtailed PV, and the cap steps down
2.3% with no way back (1K5-HI-10-V1, 2026-12-03, 791 W → 275 W).

The simulated plant does what that inverter did: after each setpoint,
DC PV is reported as that setpoint. The old formula then walks down.
The fix releases remote control instead, and an explicit curtail cap
stays on the number core asked for.
"""

from __future__ import annotations

from test_foxess_h3_smart import DRIVER, fixture_registers, run_lua

EFF = 0.977


def ac_of(pv: int) -> int:
    return round(pv * EFF)


def old_ratchet(pv: int, steps: int) -> list[int]:
    """What target 0 used to write if each reading was the previous cap."""
    out = []
    for _ in range(steps):
        cap = ac_of(pv)
        out.append(cap)
        pv = cap
    return out


def state(pv: int, soc_pct: int, bat_w: int = 0) -> str:
    """Vendor battery power is discharge-positive, so a site charge is negative."""
    raw = (-bat_w) & 0xFFFFFFFF
    return f"""
host._modbus_registers.holding[39279] = {{0, {pv}, 0, 0, 0, 0, 0, 0}}
host._modbus_registers.holding[37612] = {soc_pct}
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
local held = host._metrics["foxess_hold_released"]
print("HELD " .. tostring(held and held.value))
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


def test_full_pack_at_target_zero_never_writes_the_pv_cap():
    """SoC 99% on the first hold: do not arm 46003 at all.

    The uncapped formula would have written round(3000 × 0.977) = 2931,
    then 2864, 2798, … once PV was reported as the cap.
    """
    assert old_ratchet(3000, 4) == [2931, 2864, 2798, 2734]
    out = run(state(3000, 99) + """
local r = driver_command("battery", 0)
print("V1 " .. tostring(r))
""" + state(3000, 99) + """
driver_command("battery", 0)
""" + state(2931, 99) + """
driver_command("battery", 0)
""")
    assert out["V1"] == "true"
    assert out["RC"] == "0"
    assert out["SP"] == "nil"
    assert out["WRITES"] == "0"
    assert out["HELD"] == "1"


def test_curtailed_pv_does_not_walk_the_cap_down():
    """A healthy hold, then the array is reported as the cap we wrote.

    That is the feedback loop. Further polls and target-0 commands must
    not write the 2.3% lower number, and remote control goes off.
    """
    first = ac_of(3000)
    collapsed = ac_of(first)
    assert collapsed < first
    out = run(
        state(3000, 90) + """
driver_command("battery", 0)
print("SP1 " .. tostring(host._modbus_registers.holding[46004]))
"""
        + state(first, 90)
        + state(collapsed, 90)
        + """
driver_command("battery", 0)
"""
        + state(ac_of(collapsed), 90)
        + """
driver_command("battery", 0)
"""
    )
    assert int(out["SP1"]) == first
    assert out["SP"] == str(first)
    assert out["RC"] == "0"
    assert out["WRITES"] == "1"
    assert out["HELD"] == "1"


def test_hold_returns_once_pv_climbs_back_above_the_cap():
    first = ac_of(3000)
    out = run(
        state(3000, 90) + """
driver_command("battery", 0)
"""
        + state(first, 90)
        + state(3200, 90)
        + """
driver_command("battery", 0)
"""
        + state(3200, 90)
    )
    assert out["RC"] == "1"
    assert out["SP"] == str(ac_of(3200))
    assert out["HELD"] == "0"


def test_soc_hysteresis_does_not_flap_between_98_and_99():
    out = run(
        state(3000, 99) + """
driver_command("battery", 0)
"""
        + state(3000, 97)
        + """
driver_command("battery", 0)
print("RC97 " .. tostring(host._modbus_registers.holding[46001]))
"""
        + """
host._millis_counter = host._millis_counter + 120000
"""
        + state(3000, 96)
        + """
driver_command("battery", 0)
"""
    )
    assert out["RC97"] == "0"
    assert out["RC"] == "1"
    assert out["SP"] == str(ac_of(3000))
    assert out["WRITES"] == "1"


def test_soc_97_without_a_prior_full_reading_still_holds():
    out = run(state(3000, 97) + """
driver_command("battery", 0)
""")
    assert out["RC"] == "1"
    assert out["SP"] == str(ac_of(3000))
    assert out["HELD"] == "0"


def test_idle_battery_with_pv_above_the_cap_still_holds():
    """Battery power near 0 and PV > 0 is a working hold, not a release."""
    out = run(state(3000, 80, bat_w=0) + """
driver_command("battery", 0)
""" + state(3000, 80, bat_w=0))
    assert out["RC"] == "1"
    assert out["SP"] == str(ac_of(3000))
    assert out["HELD"] == "0"


def test_explicit_curtail_stays_on_the_asked_cap():
    """Core asked for 600 W. PV reported as that cap must not walk it down."""
    out = run(
        state(3000, 99) + """
local r = driver_command("curtail", 600)
print("CURTAIL " .. tostring(r))
"""
        + state(600, 99)
        + state(ac_of(600), 99),
        init="driver_init({ _supports_pv_curtail = true })",
    )
    assert out["CURTAIL"] == "true"
    assert out["RC"] == "1"
    assert out["SP"] == "600"


def test_discharge_at_full_soc_still_applies():
    out = run(state(3000, 99) + """
driver_command("battery", -1000)
""")
    assert out["RC"] == "1"
    assert out["SP"] == str(ac_of(3000) + 1000)


def test_discharge_still_applies_after_a_full_hold_release():
    out = run(
        state(3000, 99) + """
driver_command("battery", 0)
"""
        + state(3000, 99)
        + """
driver_command("battery", -1000)
"""
    )
    assert out["RC"] == "1"
    assert out["SP"] == str(ac_of(3000) + 1000)


def test_v2_full_hold_is_accepted_as_self_use():
    out = run(state(3000, 99) + """
local r = driver_command_v2({ command = "battery", inputs = { power_w = 0 } })
print("STATUS " .. tostring(r.status))
print("CODE " .. tostring(r.code))
print("STATE " .. tostring(r.device_state))
""")
    assert out["STATUS"] == "accepted"
    assert out["CODE"] == "hold_released_self_use"
    assert out["STATE"] == "default"
    assert out["RC"] == "0"
    assert out["WRITES"] == "0"
