"""atmoce: the gateway is read again once it answers, without a restart.

Up to 1.1.1 every read went through a guard that left a register alone until
restart after three misses. A gateway that was off, restarting or held by
another Modbus client at start-up used up every try, and the driver then sent
zeros until FTW restarted it. A register that did not answer was sent as
zero, and a battery status that did not answer read as idle, so the battery
went out as 0 W.

Since 1.1.2 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. PV and meter go out only when their power
answered, the battery only when its power and status answered.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "atmoce.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"

SITE = {
    60069: 0, 60070: 4200,                        # PV 4200 W
    60100: 0, 60101: 0, 60102: 0, 60103: 12345,   # 123.45 kWh
    60071: 0xFFFF, 60072: 0xFC18,                 # ESS |1000| W
    60067: 2,                                     # discharging
    60095: 55,                                    # SoC 55 %
    60073: 0, 60074: 1500,                        # grid 1500 W import
    60089: 2304, 60090: 650,                      # L1 230.4 V, 6.50 A
    60091: 2310, 60092: 0xFF9C,                   # L2 231.0 V, -1.00 A
    60093: 2295, 60094: 100,                      # L3 229.5 V, 1.00 A
    60178: 0, 60179: 0, 60180: 0, 60181: 500,     # export 5000 Wh
    60184: 0, 60185: 0, 60186: 0, 60187: 800,     # import 8000 Wh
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


def test_atmoce_picks_the_gateway_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/atmoce.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_atmoce_reads_every_field_after_a_silent_start() -> None:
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
    assert float(out["awake.pv.total_generation_Wh"]) == pytest.approx(123450)
    assert float(out["awake.battery.W"]) == pytest.approx(-1000)
    assert float(out["awake.battery.SoC_nom_fract"]) == pytest.approx(0.55)
    assert float(out["awake.meter.W"]) == pytest.approx(1500)
    assert float(out["awake.meter.L1_V"]) == pytest.approx(230.4)
    assert float(out["awake.meter.L2_A"]) == pytest.approx(-1.0)
    assert float(out["awake.meter.total_export_Wh"]) == pytest.approx(5000)
    assert float(out["awake.meter.total_import_Wh"]) == pytest.approx(8000)


@pytest.mark.parametrize("failed, kind", [(60069, "pv"), (60071, "battery"),
                                           (60067, "battery"), (60073, "meter")])
def test_atmoce_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse([failed])}
poll(2)
report("p")
''')
    assert out[f"p.{kind}.count"] == "0"
    for other in {"pv", "battery", "meter"} - {kind}:
        assert out[f"p.{other}.count"] == "2", other


def test_atmoce_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse([60100, 60095, 60089, 60178, 60184])}
poll(1)
report("p")
''')
    assert float(out["p.pv.W"]) == pytest.approx(-4200)
    assert float(out["p.battery.W"]) == pytest.approx(-1000)
    assert float(out["p.meter.W"]) == pytest.approx(1500)
    for key in ("pv.total_generation_Wh", "battery.SoC_nom_fract",
                "meter.L1_V", "meter.L2_V", "meter.L3_V", "meter.L1_A",
                "meter.L2_A", "meter.L3_A", "meter.total_import_Wh",
                "meter.total_export_Wh"):
        assert f"p.{key}" not in out, key


@pytest.mark.parametrize("status, watts", [(1, 1000), (2, -1000), (99, 0)])
def test_atmoce_battery_sign_follows_the_status(status: int, watts: int) -> None:
    out = run('''
poll(1)
report("p")
''', {60067: status})
    assert float(out["p.battery.W"]) == pytest.approx(watts)


def test_atmoce_battery_command_after_a_silent_start() -> None:
    # Control writes and never reads, so a silent start must not change it.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
host._modbus_read_error = nil
print("ok " .. tostring(driver_command("battery", 2500, {{}})))
print("mode " .. tostring(host._modbus_registers.holding[60310]))
print("hi " .. tostring(host._modbus_registers.holding[60314]))
print("lo " .. tostring(host._modbus_registers.holding[60315]))
''')
    assert out["ok"] == "true"
    assert out["mode"] == "0"
    assert out["hi"] == "0"
    assert out["lo"] == "2500"
