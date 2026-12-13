"""deye: the inverter is read again once it answers, without a restart.

Up to 2.2.0 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. Register 0, which says whether the battery side is HV or
LV, was read at init only, so the same start left an HV unit scaled as LV:
PV power, battery power and battery voltage ten times too low, and power
writes ten times too large. A register that did not answer was sent as zero.

Since 2.2.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. Register 0 is read on
each poll until it answers; PV and battery wait for it, and so does control.
A field whose register did not answer is left out.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "deye.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

TRANSPORT = "modbus transport failure: i/o timeout"
REFUSAL = "modbus exception function=0x03 code=0x02"

HV_SITE = {
    0: 0x0006,                          # HV three-phase hybrid
    20: 120, 21: 0,                     # rated 12.0 kW
    111: 1,
    587: 4000,                          # 400.0 V (HV: x 0.1)
    588: 55,
    590: 50,                            # 500 W (HV: x 10)
    672: 100, 673: 100, 674: 100, 675: 100,   # 4 x 1000 W (HV: x 10)
    619: 300,
}

PRELUDE = '''
local function report(tag)
  for _, kind in ipairs({"pv", "battery", "meter"}) do
    local rows = host._emitted[kind] or {}
    print(tag .. "." .. kind .. ".count " .. #rows)
    local last = rows[#rows]
    if last then
      for k, v in pairs(last) do
        if type(v) ~= "table" then
          print(tag .. "." .. kind .. "." .. k .. " " .. tostring(v))
        end
      end
    end
  end
  for name, m in pairs(host._metrics) do
    print(tag .. ".metric." .. name .. " " .. tostring(m.value))
  end
end
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function last_write(addr)
  local value = nil
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_write" and c.args[1] == addr then value = c.args[2] end
  end
  return value
end
'''


def run(registers: dict[int, int], body: str, config: str = "{}") -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {value}"
        for addr, value in registers.items())
    script = (
        f'package.path = "{HARNESS}/?.lua;" .. package.path\n'
        'require("host_mock")\n'
        "host.reset()\n"
        "host._millis_step = 0\n"
        "host._millis_counter = 1000000\n"
        f"{setup}\n"
        + PRELUDE +
        f'dofile("{DRIVER}")\n'
        f"{body}\n")
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_deye_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/deye.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_deye_hv_unit_silent_at_start_is_scaled_as_hv() -> None:
    out = run(HV_SITE, f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(3)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["asleep.pv.count"] == "0"
    assert out["asleep.battery.count"] == "0"
    assert float(out["awake.pv.w"]) == pytest.approx(-4000)
    assert float(out["awake.battery.w"]) == pytest.approx(500)
    assert float(out["awake.battery.v"]) == pytest.approx(400)


def test_deye_pv_and_battery_wait_for_the_device_type() -> None:
    # Register 0 refused while the rest answer: the meter goes out at once,
    # PV and battery wait until register 0 has missed three times, then go
    # out on the LV scale. Control refuses to write until then.
    out = run(HV_SITE, f'''
host._modbus_read_fail_addresses[0] = "{REFUSAL}"
driver_init({{}})
poll(2)
report("waiting")
print("waiting.command " .. tostring(driver_command("battery", -1000)))
poll(2)
report("assumed")
print("assumed.command " .. tostring(driver_command("battery", -1000)))
print("assumed.reg154 " .. tostring(last_write(154)))
''')
    assert out["waiting.meter.count"] == "2"
    assert out["waiting.pv.count"] == "0"
    assert out["waiting.battery.count"] == "0"
    assert out["waiting.command"] == "false"
    assert float(out["assumed.pv.w"]) == pytest.approx(-400)
    assert float(out["assumed.battery.w"]) == pytest.approx(50)
    assert out["assumed.command"] == "true"
    assert out["assumed.reg154"] == "1000"


def test_deye_rated_power_read_after_a_silent_start_reaches_control() -> None:
    out = run(HV_SITE | {0: 0x0005}, f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
host._modbus_read_error = nil
poll(1)
print("init " .. tostring(driver_command("init", 0)))
print("reg143 " .. tostring(last_write(143)))
''')
    assert out["init"] == "true"
    assert out["reg143"] == "12000"


@pytest.mark.parametrize("failed, kind", [(672, "pv"), (590, "battery"),
                                           (619, "meter")])
def test_deye_stream_left_out_when_its_power_does_not_answer(failed: int,
                                                              kind: str) -> None:
    out = run(HV_SITE, f'''
host._modbus_read_fail_addresses[{failed}] = "{REFUSAL}"
driver_init({{}})
poll(1)
report("p")
''')
    assert out[f"p.{kind}.count"] == "0"
    for other in {"pv", "battery", "meter"} - {kind}:
        assert out[f"p.{other}.count"] == "1"


def test_deye_fields_that_do_not_answer_are_left_out() -> None:
    fail = (676, 534, 20, 587, 588, 516, 598, 609, 610, 622, 522)
    marks = "\n".join(
        f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"' for a in fail)
    out = run(HV_SITE, f'''
driver_init({{rated_w = 12000}})
{marks}
poll(1)
report("p")
''')
    for key in ("pv.mppt1_v", "pv.mppt1_a", "pv.lifetime_wh", "pv.rated_w",
                "battery.v", "battery.soc", "battery.charge_wh",
                "meter.l1_v", "meter.hz", "meter.l1_a", "meter.l1_w",
                "meter.import_wh",
                "metric.pv_mppt1_v", "metric.battery_dc_v",
                "metric.meter_l1_v", "metric.meter_l1_a", "metric.meter_l1_w",
                "metric.grid_hz"):
        assert f"p.{key}" not in out, key
    # What did answer still goes out.
    assert float(out["p.pv.mppt2_v"]) == 0
    assert float(out["p.battery.w"]) == pytest.approx(500)
    assert float(out["p.meter.w"]) == 300
    assert float(out["p.meter.export_wh"]) == 0
