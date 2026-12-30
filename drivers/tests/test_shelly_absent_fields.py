"""A field the Shelly reply does not carry is left out, not sent as 0.

A Pro 3EM can answer EM.GetStatus with power, voltage and current but no
energy counters or frequency. The driver sent the counters as 0 Wh and the
frequency as 0 Hz. Core books a 0 counter as a real one.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

BASE = "http://127.0.0.1:80/rpc/"


def poll(app: str, replies: dict[str, str]) -> dict[str, str]:
    lines = [f'host._http_responses["{BASE}Shelly.GetDeviceInfo"] = '
             f"'{{\"app\":\"{app}\"}}'"]
    lines += [f"host._http_responses[\"{BASE}{path}\"] = '{body}'"
              for path, body in replies.items()]
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{chr(10).join(lines)}
dofile("{ROOT}/drivers/lua/shelly.lua")
driver_init({{host = "127.0.0.1", port = 80}})
driver_poll()
local list = host._emitted.meter or {{}}
print("count " .. #list)
for k, v in pairs(list[1] or {{}}) do print(k .. " " .. tostring(v)) end
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_em_without_counters_or_frequency_leaves_them_out() -> None:
    out = poll("Pro3EM", {"EM.GetStatus?id=0": (
        '{"id":0,"a_current":6.5,"a_voltage":230.1,"a_act_power":1500.0,'
        '"b_current":3.5,"b_voltage":229.8,"b_act_power":800.0,'
        '"c_current":1.1,"c_voltage":230.5,"c_act_power":-200.0}')})
    assert out["count"] == "1"
    assert float(out["w"]) == 2100
    assert float(out["l1_v"]) == pytest.approx(230.1)
    for field in ("import_wh", "export_wh", "hz"):
        assert field not in out, f"{field} sent as {out.get(field)}"


def test_em_with_counters_sums_the_phases() -> None:
    out = poll("Pro3EM", {"EM.GetStatus?id=0": (
        '{"a_act_power":1,"b_act_power":2,"c_act_power":3,"a_freq":50,'
        '"a_aenergy":{"total":100},"b_aenergy":{"total":20},"c_aenergy":{"total":3},'
        '"a_ret_aenergy":{"total":1},"b_ret_aenergy":{"total":2},"c_ret_aenergy":{"total":3}}')})
    assert float(out["import_wh"]) == 123
    assert float(out["export_wh"]) == 6
    assert float(out["hz"]) == 50


def test_switch_channel_without_fields_leaves_them_out() -> None:
    out = poll("Plus2PM", {
        "Switch.GetStatus?id=0": '{"apower":100,"voltage":230,"aenergy":{"total":500}}',
        "Switch.GetStatus?id=1": '{"apower":50}',
    })
    assert out["count"] == "1"
    assert float(out["w"]) == 150
    assert float(out["l1_v"]) == 230
    for field in ("l2_v", "l2_a", "hz", "import_wh", "export_wh"):
        assert field not in out, f"{field} sent as {out.get(field)}"
