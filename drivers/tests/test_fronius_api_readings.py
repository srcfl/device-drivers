"""fronius_api: no grid reading and no lifetime total the inverter did not give.

The Solar API gives null for P_Grid and E_Total when it has no value. The
driver sent both as 0: a grid that never moves, and a counter that started
over.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "fronius_api.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def poll(site: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._http_responses["http://fronius.test:80/solar_api/v1/GetPowerFlowRealtimeData.fcgi"] =
    '{{"Body":{{"Data":{{"Site":{site}}}}}}}'
dofile("{DRIVER}")
driver_init({{host = "fronius.test"}})
driver_poll()
for der, list in pairs(host._emitted) do
    print(der .. ".count " .. #list)
    for k, v in pairs(list[#list]) do print(der .. "." .. k .. " " .. tostring(v)) end
end
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_fronius_api_sends_what_the_inverter_gave() -> None:
    out = poll('{"P_PV":3000,"E_Total":123456,"P_Grid":-1200}')
    assert float(out["pv.W"]) == -3000
    assert float(out["pv.total_generation_Wh"]) == 123456
    assert float(out["meter.W"]) == -1200


def test_fronius_api_without_a_meter_sends_no_grid_reading() -> None:
    for site in ('{"P_PV":3000,"E_Total":123456,"P_Grid":null}',
                 '{"P_PV":3000,"E_Total":123456}'):
        out = poll(site)
        assert "meter.count" not in out
        assert float(out["pv.W"]) == -3000


def test_fronius_api_keeps_a_grid_power_of_zero() -> None:
    assert float(poll('{"P_PV":3000,"P_Grid":0}')["meter.W"]) == 0


def test_fronius_api_without_a_total_leaves_it_out() -> None:
    out = poll('{"P_PV":3000,"E_Total":null,"P_Grid":150}')
    assert "pv.total_generation_Wh" not in out
    assert float(out["pv.W"]) == -3000


def test_fronius_api_at_night_sends_no_production() -> None:
    out = poll('{"P_PV":null,"E_Total":123456,"P_Grid":400}')
    assert float(out["pv.W"]) == 0
