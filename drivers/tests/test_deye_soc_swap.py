"""Deye with reversed SoC limits ends up with the lower one as the floor.

An operator can set `soc_min` above `soc_max` in the driver config. The driver
notices and swaps the two, and charge then aims for the higher value while
discharge floors at the lower one (register 166).

The swap goes through a temporary. FTW runs drivers in gopher-lua v1.1.2,
which gives both names the same value for `a, b = b, a` when they are locals
of the same function. In `deye.lua` the two names are file-level locals that
`driver_init` reaches as upvalues, which gopher-lua swaps correctly, so the
plain form worked there too. This test pins the result the inverter sees, so a
later change to how the limits are held cannot flatten them.

The harness runs Lua 5.5, which gets every form right. It cannot tell a
gopher-lua-safe swap from an unsafe one, only that the result is right.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "deye.lua"

REG_SOC_TARGET = 166

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REPORT = '''
for _, c in ipairs(host._calls) do
  if c.func == "modbus_write" and c.args[1] == %d then
    print("soc_target " .. tostring(c.args[2]))
  end
end
''' % REG_SOC_TARGET


def soc_targets(config: str) -> list[int]:
    """SoC targets written to register 166 by one charge and one discharge."""
    script = (
        f'package.path = "{HARNESS}/?.lua;" .. package.path\n'
        'require("host_mock")\n'
        "host.reset()\n"
        "host._modbus_registers.holding[0] = 5\n"      # LV three-phase
        "host._modbus_registers.holding[587] = 5200\n"  # 52.00 V
        f'dofile("{DRIVER}")\n'
        f"driver_init({config})\n"
        'assert(driver_command("battery", 3000))\n'     # charge: aims for soc_max
        'assert(driver_command("battery", -3000))\n'    # discharge: floors at soc_min
        + REPORT)
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return [int(line.split()[1]) for line in result.stdout.splitlines()
            if line.startswith("soc_target ")]


def test_reversed_limits_are_swapped_not_flattened():
    # soc_min 90 above soc_max 10: charge aims for 90, discharge floors at 10.
    # A swap that gave both names one value would write 10 twice.
    charge, discharge = soc_targets(
        '{host = "127.0.0.1", port = 502, unit_id = 1, soc_min = 90, soc_max = 10}')
    assert (charge, discharge) == (90, 10)


def test_ordered_limits_are_left_alone():
    charge, discharge = soc_targets(
        '{host = "127.0.0.1", port = 502, unit_id = 1, soc_min = 15, soc_max = 85}')
    assert (charge, discharge) == (85, 15)


def test_equal_limits_stay_equal():
    charge, discharge = soc_targets(
        '{host = "127.0.0.1", port = 502, unit_id = 1, soc_min = 50, soc_max = 50}')
    assert (charge, discharge) == (50, 50)


def test_default_limits_without_config():
    charge, discharge = soc_targets("nil")
    assert (charge, discharge) == (100, 20)
