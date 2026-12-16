"""opendtu and opendtu_mqtt: PV only, and only what the inverters answered.

OpenDTU reads Hoymiles microinverters and has no grid meter. Both drivers
sent the inverters' AC output as meter power, which FTW reads as import from
the grid. They also sent 0 for a counter, a voltage or a frequency that no
inverter had given.
"""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
LUA_DIR = ROOT / "drivers" / "lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REPORT = '''
for der, list in pairs(host._emitted) do
    print(der .. ".count " .. #list)
    for k, v in pairs(list[#list]) do print(der .. "." .. k .. " " .. tostring(v)) end
end
for name, m in pairs(host._metrics) do print("metric." .. name .. " " .. tostring(m.value)) end
'''


def run(driver: str, body: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
dofile("{LUA_DIR / driver}.lua")
{body}
{REPORT}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def http(*inverters: dict) -> dict[str, str]:
    body = json.dumps({"inverters": list(inverters)})
    return run("opendtu", f'''
host._http_responses["http://dtu.test:80/api/livedata/status"] = [==[{body}]==]
driver_init({{host = "dtu.test"}})
driver_poll()
''')


def mqtt(**topics: str) -> dict[str, str]:
    messages = "\n".join(
        f'table.insert(host._mqtt_buffer, {{topic = "solar/inv1/status/{name}", '
        f'payload = "{payload}"}})'
        for name, payload in topics.items())
    return run("opendtu_mqtt", f'''
driver_init({{}})
{messages}
driver_poll()
''')


def inverter(power: float, yield_kwh: float | None) -> dict:
    counters = {} if yield_kwh is None else {"YieldTotal": {"v": yield_kwh, "u": "kWh"}}
    return {
        "reachable": True,
        "AC": {"0": {"Power": {"v": power - 50}, "Voltage": {"v": 230.1},
                     "Current": {"v": 8.7}, "Frequency": {"v": 50.01}}},
        "DC": {"0": {"Power": {"v": power}}},
        "INV": {"0": counters},
    }


ASLEEP = {"reachable": False, "AC": {"0": {}}, "DC": {}, "INV": {"0": {}}}


def test_opendtu_sends_pv_and_no_meter() -> None:
    out = http(inverter(2050, 123.4))
    assert "meter.count" not in out
    assert float(out["pv.W"]) == -2050
    assert float(out["pv.total_generation_Wh"]) == pytest.approx(123400)
    assert float(out["metric.grid_hz"]) == pytest.approx(50.01)
    assert float(out["metric.inverter_ac_v"]) == pytest.approx(230.1)


def test_opendtu_sends_nothing_while_no_inverter_answers() -> None:
    assert http(ASLEEP) == {}


def test_opendtu_total_waits_for_every_inverter() -> None:
    # The sum of those that answer is lower than the total already sent, and
    # reads as a counter that started over.
    for other in (ASLEEP, inverter(300, None)):
        out = http(inverter(1000, 100.0), other)
        assert "pv.total_generation_Wh" not in out
        assert float(out["pv.W"]) < 0


def test_opendtu_leaves_out_what_the_inverter_does_not_carry() -> None:
    bare = {"reachable": True, "AC": {"0": {}}, "DC": {"0": {}}, "INV": {"0": {}}}
    assert http(bare) == {}


def test_opendtu_keeps_a_zero_the_inverter_sent() -> None:
    out = http(inverter(0, 123.4))
    assert float(out["pv.W"]) == 0


def test_opendtu_mqtt_sends_pv_and_no_meter() -> None:
    out = mqtt(**{"AC/Power": "2000", "AC/Voltage": "230.1",
                  "AC/Frequency": "50.01", "DC/0/Voltage": "35",
                  "DC/0/Current": "57", "INV/YieldTotal": "123.4"})
    assert "meter.count" not in out
    assert float(out["pv.W"]) == -2000
    assert float(out["pv.mppt1_v"]) == 35
    assert float(out["pv.mppt1_a"]) == 57
    assert float(out["pv.total_generation_Wh"]) == pytest.approx(123400)
    assert float(out["metric.grid_hz"]) == pytest.approx(50.01)
    assert float(out["metric.inverter_ac_v"]) == pytest.approx(230.1)


def test_opendtu_mqtt_leaves_out_what_has_not_arrived() -> None:
    out = mqtt(**{"AC/Power": "1500"})
    assert float(out["pv.W"]) == -1500
    for key in ("pv.mppt1_v", "pv.mppt1_a", "pv.mppt2_v", "pv.mppt2_a",
                "pv.total_generation_Wh", "metric.grid_hz",
                "metric.inverter_ac_v"):
        assert key not in out, key


def test_opendtu_mqtt_power_that_is_no_number_is_no_reading() -> None:
    assert mqtt(**{"AC/Power": "nan?", "INV/YieldTotal": "123.4"}) == {}


def test_opendtu_mqtt_keeps_voltage_and_frequency_that_come_without_power() -> None:
    out = mqtt(**{"AC/Voltage": "230.1", "AC/Frequency": "50.01"})
    assert "pv.count" not in out
    assert float(out["metric.grid_hz"]) == pytest.approx(50.01)
    assert float(out["metric.inverter_ac_v"]) == pytest.approx(230.1)
