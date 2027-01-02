"""victron_mqtt: solar counts wherever the inverter is wired in.

A GX publishes AC solar in three places: on the output of the MultiPlus or
Quattro, on the grid side and on the genset side. Up to 1.2.1 the driver heard
only the first, so an inverter on the grid side showed as 0 W. The topics are
those of Victron's dbus_modbustcp attributes.csv. The values are synthetic.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "victron_mqtt.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def pv_after(*polls: dict[str, float]) -> float:
    """The last solar reading after one poll per dict of topic and watts."""
    feed = "\n".join(
        "host._mqtt_buffer = {" + ", ".join(
            f'{{ topic = "N/c0ffee/system/0/{topic}", payload = [[{{"value": {w}}}]] }}'
            for topic, w in messages.items()) + "}\ndriver_poll()"
        for messages in polls)
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
dofile("{DRIVER}")
driver_init({{}})
{feed}
local pv = host._emitted.pv
print("W " .. tostring(pv and pv[#pv].W))
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return float(result.stdout.split("W ")[1])


@pytest.mark.parametrize("side", ["PvOnOutput", "PvOnGrid", "PvOnGenset"])
def test_victron_mqtt_solar_on_each_side_counts(side: str) -> None:
    assert pv_after({f"Ac/{side}/L{n}/Power": 1000 for n in (1, 2, 3)}) == -3000


def test_victron_mqtt_solar_from_all_sides_adds_up() -> None:
    # A value stands until the GX publishes a new one.
    assert pv_after(
        {"Ac/PvOnOutput/L1/Power": 500, "Ac/PvOnGrid/L1/Power": 2000,
         "Dc/Pv/Power": 700},
        {"Ac/PvOnGrid/L1/Power": 1500}) == -2700


def test_victron_mqtt_grid_power_is_not_solar() -> None:
    assert pv_after({"Ac/Grid/L1/Power": 900, "Ac/PvOnGrid/L1/Power": 100}) == -100
