"""solinteg: the inverter is read again once it answers, without a restart.

Up to 1.2.0 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep, restarting or held by another
Modbus client at start-up used up every try, and the driver then sent zeros
until FTW restarted it. A register that did not answer was sent as zero.

Since 1.2.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. PV, battery and meter go out only when their
power answered.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "solinteg.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"

SITE = {
    11028: 0, 11029: 4200,                        # PV 4200 W
    11038: 3800, 11039: 55, 11040: 3700, 11041: 45,  # MPPT 380.0 V 5.5 A ...
    11032: 402,                                   # inverter 40.2 C
    31112: 0, 31113: 12345,                       # 1234.5 kWh
    30254: 5120, 30255: 20, 30256: 0,             # 512.0 V, 2.0 A, discharge
    30257: 0, 30258: 0, 30259: 1000,              # |1000| W
    33000: 5500,                                  # SoC 55.00 %
    33003: 226,                                   # pack 22.6 C
    33009: 241, 33010: 0, 33011: 215,             # cells 24.1 / 21.5 C
    31108: 0, 31109: 300,                         # charged 30 kWh
    31110: 0, 31111: 200,                         # discharged 20 kWh
    10983: 65, 10984: 70, 10985: 75,              # 6.5 / 7.0 / 7.5 A
    10994: 0xFFFF, 10995: 0xFE70,                 # L1 -400 W (vendor: import)
    10996: 0xFFFF, 10997: 0xFE0C,                 # L2 -500 W
    10998: 0xFFFF, 10999: 0xFDA8,                 # L3 -600 W
    11000: 0xFFFF, 11001: 0xFA24,                 # total -1500 W
    11009: 2304, 11011: 2310, 11013: 2295,        # 230.4 / 231.0 / 229.5 V
    11015: 5001,                                  # 50.01 Hz
    11002: 0, 11003: 500,                         # export 5000 Wh
    11004: 0, 11005: 800,                         # import 8000 Wh
}


def run(body: str, registers: dict[int, int] | None = None) -> dict[str, str]:
    regs = SITE | (registers or {})
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {value}"
        for addr, value in regs.items())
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


def test_solinteg_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/solinteg.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_solinteg_reads_every_field_after_a_silent_start() -> None:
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
    expected = {
        "pv.W": -4200, "pv.mppt1_v": 380.0, "pv.mppt2_a": 4.5,
        "pv.temperature_C": 40.2, "pv.total_generation_Wh": 1234500,
        "battery.W": -1000, "battery.V": 512.0, "battery.A": 2.0,
        "battery.SoC_nom_fract": 0.55, "battery.temperature_C": 22.6,
        "battery.total_charge_Wh": 30000, "battery.total_discharge_Wh": 20000,
        "metric.battery_cell_temp_max_c": 24.1,
        "metric.battery_cell_temp_min_c": 21.5,
        "meter.W": 1500, "meter.L1_W": 400, "meter.L3_W": 600,
        "meter.L2_V": 231.0, "meter.L3_A": 7.5, "meter.Hz": 50.01,
        "meter.total_export_Wh": 5000, "meter.total_import_Wh": 8000,
    }
    for key, value in expected.items():
        assert float(out[f"awake.{key}"]) == pytest.approx(value), key


@pytest.mark.parametrize("failed, kind", [(11028, "pv"), (30254, "battery"),
                                           (10994, "meter")])
def test_solinteg_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse([failed])}
poll(2)
report("p")
''')
    assert out[f"p.{kind}.count"] == "0"
    for other in {"pv", "battery", "meter"} - {kind}:
        assert out[f"p.{other}.count"] == "2", other


def test_solinteg_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse([11038, 11032, 31112, 33000, 33003, 33009, 31108, 31110,
         10983, 11009, 11002])}
poll(1)
report("p")
''')
    assert float(out["p.pv.W"]) == pytest.approx(-4200)
    assert float(out["p.battery.W"]) == pytest.approx(-1000)
    assert float(out["p.meter.W"]) == pytest.approx(1500)
    for key in ("pv.mppt1_v", "pv.mppt2_a", "pv.temperature_C",
                "pv.total_generation_Wh", "metric.inverter_temp_c",
                "battery.SoC_nom_fract", "battery.temperature_C",
                "battery.total_charge_Wh", "battery.total_discharge_Wh",
                "metric.battery_temp_c", "metric.battery_cell_temp_max_c",
                "meter.L1_A", "meter.L1_V", "meter.Hz",
                "meter.total_import_Wh", "meter.total_export_Wh"):
        assert f"p.{key}" not in out, key


@pytest.mark.parametrize("mode, watts", [(0, -1000), (1, 1000)])
def test_solinteg_battery_sign_follows_the_mode(mode: int, watts: int) -> None:
    out = run('''
poll(1)
report("p")
''', {30256: mode})
    assert float(out["p.battery.W"]) == pytest.approx(watts)


def test_solinteg_battery_command_after_a_silent_start() -> None:
    # Control writes and never reads, so a silent start must not change it.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
host._modbus_read_error = nil
print("ok " .. tostring(driver_command("battery", 2000, {{}})))
print("setpoint " .. tostring(host._modbus_registers.holding[50207]))
print("priority " .. tostring(host._modbus_registers.holding[50210]))
''')
    assert out["ok"] == "true"
    assert out["setpoint"] == str(65536 - 200)
    assert out["priority"] == "0"
