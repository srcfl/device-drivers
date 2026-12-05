"""goodwe: the inverter is read again once it answers, without a restart.

Up to 2.3.1 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. The ARM firmware version at 35019, which says whether the
meter power sits at 36019 and up, was one of those reads: once it had used
up its tries the version stayed unknown and no meter went out for the
session.

Since 2.3.2 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. The firmware version
is asked only after another read answered in the same poll. The values are
synthetic, not a capture.
"""

from __future__ import annotations

import struct
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "goodwe.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
ARM = 35019
PYLONTECH = 0x101


def u32(value: int) -> list[int]:
    value &= 0xFFFFFFFF
    return [value >> 16, value & 0xFFFF]


def f32(value: float) -> list[int]:
    hi, lo = struct.unpack(">HH", struct.pack(">f", value))
    return [hi, lo]


PV = ([3500, 80] + u32(2800) + [3400, 70] + u32(2300)
      + [0, 0] + u32(0) + [0, 0] + u32(0) + [0, 0] + [2300, 50, 5001])
BATTERY = [5120, 39 & 0xFFFF] + u32(2000) + [2]     # discharging 2000 W
BMS = [0] * 24
BMS[3], BMS[4], BMS[5], BMS[7], BMS[11] = 251, 50, 60, 76, PYLONTECH
METER = [0] * 23
METER[0] = 1                                       # meter talks
METER[10] = 5002
METER[11:13] = f32(1234500.0)
METER[13:15] = f32(6789000.0)
METER[15:17] = u32(400)
METER[17:19] = u32(500)
METER[19:21] = u32(300)
METER[21:23] = u32(1200)                           # vendor: + is export

SITE: dict[int, list[int]] = {
    35103: PV,
    35191: u32(123456),
    35176: [455],
    35180: BATTERY,
    37000: BMS,
    ARM: [19],
    36004: METER,
    36052: [2301, 2302, 2303, 51, 62, 73],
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
driver_init({{}})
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
  local calls = {{}}
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_read" then calls[c.args[1]] = (calls[c.args[1]] or 0) + 1 end
  end
  for addr, n in pairs(calls) do print(tag .. ".calls." .. addr .. " " .. n) end
end
local function read_order()
  local seen = {{}}
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_read" then seen[#seen + 1] = c.args[1] end
  end
  return table.concat(seen, ",")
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


def test_goodwe_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/goodwe.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_goodwe_sends_nothing_while_asleep_and_all_once_awake() -> None:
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
    assert not any(k.startswith("asleep.metric.") for k in out)
    assert float(out["awake.pv.w"]) == -5100
    assert float(out["awake.pv.lifetime_wh"]) == pytest.approx(12345600.0)
    assert float(out["awake.battery.w"]) == -2000
    assert float(out["awake.battery.soc"]) == pytest.approx(0.76)
    assert float(out["awake.meter.w"]) == -1200
    assert float(out["awake.meter.l1_v"]) == pytest.approx(230.1)
    assert float(out["awake.metric.inverter_temp_c"]) == pytest.approx(45.5)


def test_goodwe_silent_start_still_reads_the_firmware_and_the_meter() -> None:
    # Up to 2.3.1 three silent polls used up the firmware read for the
    # session, and no meter went out.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(3)
report("awake")
''')
    assert "asleep.calls.35019" not in out    # not asked while nothing answers
    assert out["awake.calls.35019"] == "1"
    assert out["awake.meter.count"] == "3"


def test_goodwe_firmware_that_did_not_answer_is_asked_again() -> None:
    out = run(f'''
{refuse(ARM)}
poll(6)
report("refused")
host._modbus_read_fail_addresses[{ARM}] = nil
host._millis_counter = host._millis_counter + 5 * 60 * 1000
poll(1)
report("back")
''')
    assert out["refused.calls.35019"] == "3"
    assert out["refused.meter.count"] == "0"
    assert out["refused.pv.count"] == "6"
    assert out["back.calls.35019"] == "4"
    assert out["back.meter.count"] == "1"
    assert float(out["back.meter.w"]) == -1200


def test_goodwe_asks_the_firmware_after_another_read_answered() -> None:
    out = run('''
poll(1)
print("order " .. read_order())
''')
    order = [int(a) for a in out["order"].split(",")]
    assert order.index(ARM) > order.index(35103)
    assert order.index(ARM) > order.index(35180)


@pytest.mark.parametrize("failed, kind", [(35103, "pv"), (35180, "battery"),
                                          (36004, "meter")])
def test_goodwe_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse(failed)}
poll(2)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert (out[f"p.{der}.count"] == "0") == (der == kind), der


def test_goodwe_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(35191, 37000, 35176, 36052)}
poll(1)
report("p")
''')
    for key in ("pv.lifetime_wh", "battery.soc", "battery.temp_c",
                "battery.available_charge_W", "meter.l1_v", "meter.l1_a",
                "metric.inverter_temp_c", "metric.battery_temp_c",
                "metric.meter_l1_v"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == -5100
    assert float(out["p.battery.w"]) == -2000
    assert float(out["p.meter.w"]) == -1200
