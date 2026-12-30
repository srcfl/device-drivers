"""sigenergy: the plant is read again once it answers, without a restart.

Up to 1.2.0 every read went through a guard that left a register alone until
restart after three misses. A plant that was off, restarting or held by
another Modbus client at start-up used up every try, and the driver then sent
PV and meter as 0 W until FTW restarted it. It never asked the ESS again, so
the battery stayed missing too. A PV or grid register that did not answer was
sent as zero.

Since 1.2.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. PV, battery and meter go out only when their
power answered, and the battery limits are read once the ESS power answers.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "sigenergy.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"

SITE = {
    30035: 0, 30036: 4200,                        # PV 4200 W
    30037: 0xFFFF, 30038: 0xFC18,                 # ESS -1000 W (discharge)
    30014: 550,                                   # SoC 55.0 %
    30047: 0, 30048: 5000, 30049: 0, 30050: 6000,  # limits 5000 / 6000 W
    30286: 235,                                   # cells 23.5 °C
    30005: 0, 30006: 1500,                        # grid 1500 W import
    30052: 0, 30053: 400, 30054: 0, 30055: 500,   # L1 400 W, L2 500 W
    30056: 0, 30057: 600,                         # L3 600 W
}


def run(body: str) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {value}"
        for addr, value in SITE.items())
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
driver_init({{}})
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def refuse(addrs) -> str:
    return "\n".join(f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"'
                     for a in addrs)


def test_sigenergy_picks_the_plant_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/sigenergy.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_sigenergy_reads_every_field_after_a_silent_start() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"asleep.{der}.count"] == "0", der
    assert float(out["awake.pv.W"]) == pytest.approx(-4200)
    assert float(out["awake.battery.W"]) == pytest.approx(-1000)
    assert float(out["awake.battery.SoC_nom_fract"]) == pytest.approx(0.55)
    assert float(out["awake.battery.available_charge_W"]) == pytest.approx(5000)
    assert float(out["awake.battery.available_discharge_W"]) == pytest.approx(6000)
    assert float(out["awake.battery.temperature_C"]) == pytest.approx(23.5)
    assert float(out["awake.meter.W"]) == pytest.approx(1500)
    assert float(out["awake.meter.L1_W"]) == pytest.approx(400)
    assert float(out["awake.meter.L3_W"]) == pytest.approx(600)


@pytest.mark.parametrize("failed, kind", [(30035, "pv"), (30037, "battery"),
                                           (30005, "meter")])
def test_sigenergy_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse([failed])}
poll(2)
report("p")
''')
    assert out[f"p.{kind}.count"] == "0"
    for other in {"pv", "battery", "meter"} - {kind}:
        assert out[f"p.{other}.count"] == "2", other


def test_sigenergy_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse([30014, 30047, 30286, 30052])}
poll(1)
report("p")
''')
    assert float(out["p.battery.W"]) == pytest.approx(-1000)
    assert float(out["p.meter.W"]) == pytest.approx(1500)
    for key in ("battery.SoC_nom_fract", "battery.available_charge_W",
                "battery.available_discharge_W", "battery.temperature_C",
                "metric.battery_temp_c", "meter.L1_W", "meter.L2_W",
                "meter.L3_W"):
        assert f"p.{key}" not in out, key


def test_sigenergy_battery_limits_read_once_the_ess_answers_late() -> None:
    # The ESS is silent for longer than three polls while PV and grid answer,
    # as a pack does while its BMS starts. Its limits must follow once it
    # answers, within five minutes.
    out = run(f'''
{refuse([30037, 30014])}
poll(6)
report("missing")
host._modbus_read_fail_addresses[30037] = nil
host._modbus_read_fail_addresses[30014] = nil
host._millis_counter = host._millis_counter + 5 * 60 * 1000
poll(1)
report("late")
''')
    assert out["missing.battery.count"] == "0"
    assert float(out["late.battery.W"]) == pytest.approx(-1000)
    assert float(out["late.battery.available_charge_W"]) == pytest.approx(5000)
    assert float(out["late.battery.temperature_C"]) == pytest.approx(23.5)


def test_sigenergy_battery_command_after_a_silent_start() -> None:
    # Control reads the rated power on its own, so a silent start must not
    # change it.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
host._modbus_read_error = nil
host._modbus_registers.input[30069] = 5800
host._modbus_registers.input[30071] = 6400
print("ok " .. tostring(driver_command("battery", -2500, {{}})))
print("mode " .. tostring(host._modbus_registers.holding[40031]))
print("hi " .. tostring(host._modbus_registers.holding[40034]))
print("lo " .. tostring(host._modbus_registers.holding[40035]))
''')
    assert out["ok"] == "true"
    assert out["mode"] == "5"
    assert out["hi"] == "0"
    assert out["lo"] == "2500"
