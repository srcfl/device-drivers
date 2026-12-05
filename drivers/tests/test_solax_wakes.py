"""solax: the inverter is read again once it answers, without a restart.

Up to 1.2.0 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing but
zeros until FTW restarted it. A register that did not answer was sent as
zero, so a silent inverter looked like a site with no PV, an idle battery
at 0 % and no grid flow.

Since 1.2.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. PV goes out only when its strings at 0 and 3
answered, the battery only when 22 answered, the meter only when 70
answered. A string the inverter refuses three times while other reads
answer adds nothing to the PV total. The values are synthetic, not a
capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "solax.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x04 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"


def u32(value: int) -> list[int]:
    return [value >> 16, value & 0xFFFF]


def i32(value: int) -> list[int]:
    return u32(value & 0xFFFFFFFF)


def i16(value: int) -> int:
    return value & 0xFFFF


SITE: dict[int, list[int]] = {
    0: [3900, 85, 2000],         # PV1 390.0 V, 8.5 A, 2000 W
    3: [3800, 80, 1150],         # PV2 380.0 V, 8.0 A, 1150 W
    7: [5001],                   # 50.01 Hz
    8: [38],                     # radiator 38 C
    20: [3200],                  # 320.0 V
    21: [i16(-31)],              # -3.1 A
    22: [i16(-1000)],            # -1000 W: discharge
    24: [24],                    # 24 C
    28: [60],                    # 60 %
    36: [250, 300],              # 25.0 A charge, 30.0 A discharge
    68: u32(123456),             # 12345.6 kWh
    70: i32(-1200),              # -1200 W: export
    72: u32(65400),              # 654.00 kWh
    74: u32(123456),             # 1234.56 kWh
}


def lua_list(values: list[int]) -> str:
    return "{" + ", ".join(str(v) for v in values) + "}"


def run(body: str) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {lua_list(values)}"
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


def test_solax_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/solax.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_solax_sends_nothing_while_asleep_and_all_once_awake() -> None:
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
    assert float(out["awake.pv.W"]) == pytest.approx(-3150.0)
    assert float(out["awake.pv.mppt2_v"]) == pytest.approx(380.0)
    assert float(out["awake.pv.total_generation_Wh"]) == pytest.approx(12345600.0)
    assert float(out["awake.battery.W"]) == pytest.approx(-1000.0)
    assert float(out["awake.battery.A"]) == pytest.approx(-3.1)
    assert float(out["awake.battery.SoC_nom_fract"]) == pytest.approx(0.6)
    assert float(out["awake.battery.available_charge_W"]) == pytest.approx(8000.0)
    assert float(out["awake.meter.W"]) == pytest.approx(-1200.0)
    assert float(out["awake.meter.Hz"]) == pytest.approx(50.01)
    assert float(out["awake.meter.total_export_Wh"]) == pytest.approx(654000.0)
    assert float(out["awake.metric.inverter_temp_c"]) == pytest.approx(38.0)


@pytest.mark.parametrize("failed, kind", [(0, "pv"), (3, "pv"), (22, "battery"),
                                          (70, "meter")])
def test_solax_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse(failed)}
driver_init({{}})
poll(1)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"p.{der}.count"] == ("0" if der == kind else "1"), der


def test_solax_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(7, 20, 21, 28, 36, 68, 72, 74)}
driver_init({{}})
poll(1)
report("p")
''')
    for key in ("pv.total_generation_Wh", "battery.V", "battery.A",
                "battery.SoC_nom_fract", "battery.temperature_C",
                "battery.available_charge_W", "battery.available_discharge_W",
                "meter.Hz", "meter.total_import_Wh", "meter.total_export_Wh",
                "metric.battery_temp_c", "metric.battery_charge_limit_a"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.W"]) == pytest.approx(-3150.0)
    assert float(out["p.battery.W"]) == pytest.approx(-1000.0)
    assert float(out["p.meter.W"]) == pytest.approx(-1200.0)


def test_solax_string_the_inverter_does_not_have_adds_nothing() -> None:
    # PV2 refused while the rest answer: PV is left out until PV2 has missed
    # three times, then PV1 alone. Once PV2 answers, both count again.
    out = run(f'''
{refuse(3)}
driver_init({{}})
poll(1)
report("first")
poll(3)
report("given_up")
host._modbus_read_fail_addresses[3] = nil
poll(61)
report("back")
''')
    assert out["first.pv.count"] == "0"
    assert float(out["given_up.pv.W"]) == pytest.approx(-2000.0)
    assert "given_up.pv.mppt2_v" not in out
    assert float(out["back.pv.W"]) == pytest.approx(-3150.0)
    assert float(out["back.pv.mppt2_v"]) == pytest.approx(380.0)
