"""Nine template meters: read again once the meter answers, never sent as 0.

abb_meter, acrel, carlo_gavazzi, chint, circutor, janitza, schneider_meter,
siemens_pac and socomec share one template. Up to this change every read went
through a guard that left a register alone until restart after three misses.
A meter that was off, restarting or held by another Modbus client at start-up
used up every try, and the driver then sent nothing until FTW restarted it. A
register that did not answer went out as 0, and the float meters sent NaN as
0 too.

Now a miss counts only in a poll where another read answered, and a register
given up is asked again every five minutes. A field whose register did not
answer is left out, and the meter goes out only when its total power did.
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

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"

# driver: (total power, the other registers it reads, frequency if F32)
METERS = {
    "abb_meter": (23316, (23296, 23308, 23318, 23340, 20480, 20484), None),
    "acrel": (102, (96, 99, 110, 0, 8), None),
    "carlo_gavazzi": (40, (0, 6, 12, 46, 52, 78), 46),
    "chint": (8196, (8192, 8198, 8206, 16384, 16394), 8206),
    "circutor": (18, (0, 6, 12, 36, 40, 42), 36),
    "janitza": (19026, (19000, 19006, 19020, 19050, 19060, 19062), 19050),
    "schneider_meter": (3059, (2999, 3027, 3053, 3109, 3203, 3207), 3109),
    "siemens_pac": (65, (1, 13, 25, 55, 801, 809), 55),
    "socomec": (50540, (50520, 50528, 50542, 50552, 50770, 50782), None),
}

# Fields that come from a register other than total power. chint sends its
# total as L1_W, so L1_W is left out of the check for it.
FIELDS = ("Hz", "L1_V", "L1_A", "total_import_Wh", "total_export_Wh")


def run(driver: str, body: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
local regs = {{}}
for addr = 0, 65535 do regs[addr] = 0x4000 end
host._modbus_registers.holding = regs
host._modbus_registers.input = regs
dofile("{ROOT}/drivers/lua/{driver}.lua")
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function report(tag)
  local list = host._emitted.meter or {{}}
  print(tag .. ".count " .. #list)
  if #list > 0 then
    for k, v in pairs(list[#list]) do
      if type(v) ~= "table" then print(tag .. "." .. k .. " " .. tostring(v)) end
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


@pytest.mark.parametrize("driver", sorted(METERS))
def test_meter_picks_the_meter_up_again(driver: str) -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         f"drivers/lua/{driver}.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


@pytest.mark.parametrize("driver", sorted(METERS))
def test_meter_reads_every_field_after_a_silent_start(driver: str) -> None:
    out = run(driver, f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["asleep.count"] == "0"
    assert out["awake.count"] == "1"
    for field in ("W",) + FIELDS:
        assert f"awake.{field}" in out, field


@pytest.mark.parametrize("driver", sorted(METERS))
def test_meter_left_out_when_total_power_does_not_answer(driver: str) -> None:
    total, _, _ = METERS[driver]
    out = run(driver, f'''
{refuse([total])}
poll(2)
report("p")
''')
    assert out["p.count"] == "0"


@pytest.mark.parametrize("driver", sorted(METERS))
def test_meter_fields_that_do_not_answer_are_left_out(driver: str) -> None:
    _, others, _ = METERS[driver]
    out = run(driver, f'''
{refuse(others)}
poll(1)
report("p")
''')
    assert out["p.count"] == "1"
    assert "p.W" in out
    for field in FIELDS + ("L2_V", "L3_V", "L2_A", "L3_A", "L2_W", "L3_W"):
        assert f"p.{field}" not in out, field


@pytest.mark.parametrize(
    "driver", sorted(d for d, (_, _, hz) in METERS.items() if hz is not None))
def test_meter_float_nan_is_left_out(driver: str) -> None:
    _, _, hz = METERS[driver]
    out = run(driver, f'''
host._modbus_registers.holding[{hz}] = 0x7FC0
host._modbus_registers.holding[{hz + 1}] = 0x0000
poll(1)
report("p")
''')
    assert out["p.count"] == "1"
    assert "p.Hz" not in out
