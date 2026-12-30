"""deye: FTW gives the inverter back with the settings the owner had.

The inverter keeps what FTW writes. Up to 2.2.1 standing down set five of the
fifteen settings to fixed values, so after a hold at 0 W the battery's charge
current stayed at 0 A. The registers follow ha-solarman (deye_p3.yaml). The
values are synthetic, and no Deye has run this.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "deye.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

# The owner's settings on an LV three-phase hybrid with a 52 V battery.
OWNER = {
    108: 120, 109: 150, 128: 40, 129: 0, 130: 0, 141: 1, 142: 1, 143: 8000,
    145: 1, 146: 255, 148: 100, 149: 600, 154: 7000, 166: 35, 172: 1,
}
SITE = {0: 0x0005, 20: 0x86A0 % 65536, 21: 0, 147: 7, 587: 5200, **OWNER}
FORCED = 3


def run(body: str, site: dict[int, int] | None = None) -> dict[str, str]:
    """A simulated inverter: what is written to a register is read back."""
    fill = "\n".join(f"h[{a}] = {v}" for a, v in (SITE if site is None else site).items())
    keys = ", ".join(map(str, sorted(OWNER)))
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
local h = host._modbus_registers.holding
{fill}
local write, refuse, writes = host.modbus_write, nil, 0
host.modbus_write = function(addr, value)
  if addr == refuse then return "modbus exception function=0x06 code=0x04" end
  writes = writes + 1
  return write(addr, value)
end
dofile("{DRIVER}")
driver_init({{ rated_w = 10000 }})
local function show(tag)
  for _, a in ipairs({{{keys}}}) do print(tag .. "." .. a .. " " .. tostring(h[a])) end
  print(tag .. ".writes " .. writes)
  writes = 0
end
{body}
'''
    result = subprocess.run([str(LUA), "-"], input=script,
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1) for line in result.stdout.splitlines())


def settings(out: dict[str, str], tag: str) -> dict[int, int]:
    return {addr: int(out[f"{tag}.{addr}"]) for addr in OWNER}


@pytest.mark.parametrize("watts", [3000, -3000, 0])
@pytest.mark.parametrize("stop", ["assert(driver_default_mode() == true)",
                                  "assert(driver_command('deinit') == true)",
                                  "driver_cleanup()"])
def test_deye_the_owners_settings_come_back(watts: int, stop: str) -> None:
    out = run(f'''
assert(driver_command("battery", {watts}))
show("order")
{stop}
show("stop")''')
    assert settings(out, "order")[141] == FORCED
    assert settings(out, "stop") == OWNER


def test_deye_a_start_leaves_the_owners_inverter_alone() -> None:
    out = run('assert(driver_default_mode() == true)\nshow("start")')
    assert out["start.writes"] == "0"


def test_deye_a_start_ends_a_hold_an_earlier_run_left() -> None:
    # The owner's own settings are not known then.
    out = run('assert(driver_default_mode() == true)\nshow("start")',
              SITE | {141: FORCED, 108: 0, 154: 0, 172: 3, 166: 100})
    now = settings(out, "start")
    assert (now[141], now[108], now[130], now[172]) == (1, 31, 0, 0)


def test_deye_orders_stay_within_the_owners_current_limits() -> None:
    out = run('''
assert(driver_command("battery", 3000))
show("order")
assert(driver_command("battery", 9000))
show("large")
assert(driver_command("battery", -5000))
show("discharge")''')
    assert int(out["order.108"]) == 58            # 3000 W at 52 V
    assert int(out["large.108"]) == OWNER[108]    # 9000 W would be 173 A
    assert int(out["discharge.109"]) == OWNER[109]
    assert int(out["discharge.154"]) == 5000


def test_deye_takes_nothing_it_cannot_give_back() -> None:
    out = run('''
host._modbus_read_fail_addresses[172] = "timeout"
print("order " .. tostring(driver_command("battery", 3000)))
show("refused")
host._modbus_read_fail_addresses[172] = nil
print("again " .. tostring(driver_command("battery", 3000)))''')
    assert (out["order"], out["refused.writes"], out["again"]) == ("false", "0", "true")


@pytest.mark.parametrize("refused", [142, 108, 149])
def test_deye_a_refused_handback_is_reported_and_tried_again(refused: int) -> None:
    out = run(f'''
assert(driver_command("battery", 0))
refuse = {refused}
print("refused " .. tostring(driver_default_mode()))
refuse = nil
print("again " .. tostring(driver_default_mode()))
show("stop")''')
    assert (out["refused"], out["again"]) == ("false", "true")
    assert settings(out, "stop") == OWNER


@pytest.mark.parametrize("code", [0x0003, 0x0300])
def test_deye_single_phase_is_neither_read_nor_written(code: int) -> None:
    out = run('''
for _ = 1, 3 do driver_poll() end
for _, der in ipairs({"pv", "battery", "meter"}) do
  print(der .. " " .. #(host._emitted[der] or {}))
end
print("order " .. tostring(driver_command("battery", 3000)))
print("stop " .. tostring(driver_default_mode()))
show("after")''', SITE | {0: code, 672: 400, 590: 500, 619: 700})
    assert (out["pv"], out["battery"], out["meter"]) == ("0", "0", "0")
    assert (out["order"], out["stop"], out["after.writes"]) == ("false", "true", "0")
