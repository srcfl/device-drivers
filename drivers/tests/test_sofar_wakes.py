"""sofar: the inverter is read again once it answers, without a restart.

Up to 2.2.0 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing but
zeros until FTW restarted it. A register that did not answer was sent as
zero, so a silent inverter looked like a site with no PV, an empty battery
and no grid flow.

Since 2.2.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. PV goes out only when 1414 answered, the
battery only when 1542 answered, the meter only when 530 answered. The
values are synthetic, not a capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "sofar.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"


def u32(value: int) -> list[int]:
    return [value >> 16, value & 0xFFFF]


def i16(value: int) -> int:
    return value & 0xFFFF


SITE: dict[int, list[int]] = {
    518: [2301, 500, 2302, 510, 2303, 520],  # L1-L3 V x0.1, A x0.01
    524: [5001],                             # 50.01 Hz
    530: [i16(-120)],                        # -1200 W: export
    1050: [47],                              # heat sink 47 C
    1412: [3900, 850],                       # PV1 390.0 V, 8.50 A
    1414: [315],                             # PV 3150 W
    1415: [3800, 800],                       # PV2 380.0 V, 8.00 A
    1540: [512],                             # 51.2 V
    1541: [i16(-2000)],                      # -20.00 A
    1542: [i16(-100)],                       # -1000 W: discharge
    1543: [19],                              # 19 C
    1544: [60],                              # 60 %
    1668: u32(123456),                       # 12345.6 kWh
    1672: u32(4321),                         # 432.1 kWh
    1674: u32(1234),                         # 123.4 kWh
}


def lua_list(values: list[int]) -> str:
    return "{" + ", ".join(str(v) for v in values) + "}"


def run(body: str) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {lua_list(values)}"
        for addr, values in SITE.items())
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
{setup}
dofile("{DRIVER}")
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function report(tag)
  for _, der in ipairs({{"pv", "battery", "meter"}}) do
    local list = host._emitted[der] or {{}}
    print(tag .. "." .. der .. ".count " .. #list)
    if #list > 0 then
      for k, v in pairs(list[#list]) do
        if type(v) ~= "table" then print(tag .. "." .. der .. "." .. k .. " " .. tostring(v)) end
      end
    end
  end
  for name, m in pairs(host._metrics) do print(tag .. ".metric." .. name .. " " .. tostring(m.value)) end
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def refuse(*addrs: int) -> str:
    return "\n".join(f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"'
                     for a in addrs)


def test_sofar_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/sofar.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_sofar_sends_nothing_while_asleep_and_all_once_awake() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"asleep.{der}.count"] == "0", der
    assert not any(k.startswith("asleep.metric.") for k in out)
    assert float(out["awake.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(390.0)
    assert float(out["awake.pv.lifetime_wh"]) == pytest.approx(12345600.0)
    assert float(out["awake.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["awake.battery.a"]) == pytest.approx(-20.0)
    assert float(out["awake.battery.soc"]) == pytest.approx(0.6)
    assert float(out["awake.battery.temp_c"]) == pytest.approx(19.0)
    assert float(out["awake.meter.w"]) == pytest.approx(-1200.0)
    assert float(out["awake.meter.l3_a"]) == pytest.approx(5.2)
    assert float(out["awake.meter.hz"]) == pytest.approx(50.01)
    assert float(out["awake.meter.import_wh"]) == pytest.approx(432100.0)
    assert float(out["awake.metric.inverter_temp_c"]) == pytest.approx(47.0)


@pytest.mark.parametrize("failed, kind", [(1414, "pv"), (1542, "battery"),
                                          (530, "meter")])
def test_sofar_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse(failed)}
driver_init({{}})
poll(1)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"p.{der}.count"] == ("0" if der == kind else "1"), der


def test_sofar_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(518, 524, 1412, 1415, 1540, 1541, 1544, 1668, 1672, 1674)}
driver_init({{}})
poll(1)
report("p")
''')
    for key in ("pv.mppt1_v", "pv.mppt1_a", "pv.mppt2_v", "pv.mppt2_a",
                "pv.lifetime_wh", "battery.v", "battery.a", "battery.soc",
                "battery.temp_c", "meter.l1_v", "meter.l1_a", "meter.hz",
                "meter.import_wh", "meter.export_wh",
                "metric.pv_mppt1_v", "metric.pv_mppt2_a", "metric.grid_hz",
                "metric.battery_dc_v", "metric.battery_dc_a",
                "metric.battery_temp_c", "metric.meter_l1_v",
                "metric.meter_l3_a"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["p.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["p.meter.w"]) == pytest.approx(-1200.0)


def test_sofar_register_refused_on_an_answering_inverter_is_asked_again() -> None:
    # 1544 refused while the rest answer: given up after three polls, then
    # asked again within five minutes and used once it answers.
    out = run(f'''
{refuse(1544)}
driver_init({{}})
poll(6)
report("refused")
host._modbus_read_fail_addresses[1544] = nil
poll(61)
report("back")
''')
    assert "refused.battery.soc" not in out
    assert float(out["back.battery.soc"]) == pytest.approx(0.6)
