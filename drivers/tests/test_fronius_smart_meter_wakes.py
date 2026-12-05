"""fronius_smart_meter: read again once the meter answers, never sent as 0.

Up to 2.1.3 every read went through a guard that left a register alone until
restart after three misses. A meter that was off, restarting or held by
another Modbus client at start-up used up every try, and the driver then
sent nothing until FTW restarted it. A float that held NaN or infinity, the
SunSpec "not implemented" value, went out as 0.

Since 2.1.4 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer, or that holds NaN, is left out, and the meter goes out only
when its total power answered.
"""

from __future__ import annotations

import struct
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "fronius_smart_meter.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
NAN = (0x7FC0, 0x0000)
TOTAL_W = 40098

# register: (field, value). SunSpec float32, high word first. Synthetic
# values, not a capture.
FIELDS = {
    40074: ("l1_a", 2.0),
    40076: ("l2_a", 1.5),
    40078: ("l3_a", 2.5),
    40082: ("l1_v", 231.0),
    40084: ("l2_v", 229.0),
    40086: ("l3_v", 230.0),
    40096: ("hz", 50.0),
    TOTAL_W: ("w", 1250.0),
    40100: ("l1_w", 462.0),
    40102: ("l2_w", 343.5),
    40104: ("l3_w", 575.0),
    40130: ("export_wh", 800000.0),
    40138: ("import_wh", 4100000.0),
}
METRICS = {"l1_w": "meter_l1_w", "l1_v": "meter_l1_v", "l1_a": "meter_l1_a",
           "hz": "grid_hz"}


def f32(value: float) -> tuple[int, int]:
    hi, lo = struct.unpack(">HH", struct.pack(">f", value))
    return hi, lo


def run(body: str) -> dict[str, str]:
    lines = []
    for addr, (_, value) in FIELDS.items():
        hi, lo = f32(value)
        lines.append(f"h[{addr}] = {hi}; h[{addr + 1}] = {lo}")
    setup = "\n".join(lines)
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
local h = host._modbus_registers.holding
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
local function wait_ms(ms) host._millis_counter = host._millis_counter + ms end
local function report(tag)
  local list = host._emitted.meter or {{}}
  print(tag .. ".count " .. #list)
  if #list > 0 then
    for k, v in pairs(list[#list]) do
      if type(v) ~= "table" then print(tag .. "." .. k .. " " .. tostring(v)) end
    end
  end
  for name, m in pairs(host._metrics) do print(tag .. ".metric." .. name .. " " .. tostring(m.value)) end
  print(tag .. ".logs " .. table.concat(host._logs, " || "))
end
local function refuse(addr) host._modbus_read_fail_addresses[addr] = "{REFUSAL}" end
local function answer(addr) host._modbus_read_fail_addresses[addr] = nil end
local function fresh()
  host._emitted = {{}}
  host._metrics = {{}}
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_fronius_smart_meter_picks_the_meter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/fronius_smart_meter.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_fronius_smart_meter_reads_every_field_after_a_silent_start() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["asleep.count"] == "0"
    assert out["awake.count"] == "1"
    for field, value in FIELDS.values():
        assert float(out[f"awake.{field}"]) == pytest.approx(value), field


def test_fronius_smart_meter_left_out_when_total_power_does_not_answer() -> None:
    out = run(f'''
refuse({TOTAL_W})
poll(2)
report("p")
''')
    assert out["p.count"] == "0"
    assert not any(key.startswith("p.metric.") for key in out)


def test_fronius_smart_meter_left_out_when_total_power_is_nan() -> None:
    out = run(f'''
h[{TOTAL_W}] = {NAN[0]}; h[{TOTAL_W + 1}] = {NAN[1]}
poll(1)
report("p")
''')
    assert out["p.count"] == "0"


def test_fronius_smart_meter_fields_that_do_not_answer_are_left_out() -> None:
    others = [a for a in FIELDS if a != TOTAL_W]
    marks = "\n".join(f"refuse({a})" for a in others)
    out = run(f'''
{marks}
poll(1)
report("p")
''')
    assert out["p.count"] == "1"
    assert float(out["p.w"]) == pytest.approx(1250.0)
    for addr in others:
        field = FIELDS[addr][0]
        assert f"p.{field}" not in out, field
    for metric in METRICS.values():
        assert f"p.metric.{metric}" not in out, metric


def test_fronius_smart_meter_nan_is_left_out() -> None:
    marks = "\n".join(f"h[{a}] = {NAN[0]}; h[{a + 1}] = {NAN[1]}"
                      for a in FIELDS if a != TOTAL_W)
    out = run(f'''
{marks}
poll(1)
report("p")
''')
    assert out["p.count"] == "1"
    assert float(out["p.w"]) == pytest.approx(1250.0)
    for addr, (field, _) in FIELDS.items():
        if addr != TOTAL_W:
            assert f"p.{field}" not in out, field
    for metric in METRICS.values():
        assert f"p.metric.{metric}" not in out, metric


@pytest.mark.parametrize("addr", sorted(a for a in FIELDS if a != TOTAL_W))
def test_fronius_smart_meter_register_given_up_is_asked_again(addr: int) -> None:
    # Three refusals while total power answers give the register up. Once it
    # answers again it is back within five minutes, not after a restart.
    field, value = FIELDS[addr]
    out = run(f'''
refuse({addr})
poll(3)
answer({addr})
fresh()
poll(1)
report("soon")
wait_ms(5 * 60 * 1000)
fresh()
poll(1)
report("later")
''')
    assert f"soon.{field}" not in out
    assert "asking again every 5 minutes" in out["later.logs"]
    assert "answers again" in out["later.logs"]
    assert float(out[f"later.{field}"]) == pytest.approx(value)
