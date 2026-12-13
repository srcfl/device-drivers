"""saj-emanager: the controller is read again once it answers, without a restart.

Up to 0.1.2 the device count (0x4A00), the serial slots (0x4A01), the phase
block (0x849E) and the energy counters (0x8500) went through a guard that
left a block alone until restart after three misses. Only the summary block
(0x848A) was asked on every poll. A controller that was off, restarting or
held by another Modbus client at start-up used up every try, and after it
answered the driver sent power but no serial, no phase values and no energy
counters until FTW restarted it. With no device count it also stopped
dividing a summed phase voltage or frequency.

Since 0.1.3 a miss counts only in a poll where another read answered, and a
block given up is asked again every five minutes. The device count is read
once the summary has answered, and the serial slots last.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "saj-emanager.lua"
FIXTURE = ROOT / "drivers" / "tests" / "saj-emanager_wakes_fixture.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
REG_DEVICE_NUM = 0x4A00
REG_SLOT0 = 0x4A01
REG_SUMMARY = 0x848A
REG_PHASES = 0x849E
REG_ENERGY = 0x8500
SERIAL = "CHS2WAKE0000000001"

# Phase volts and hertz three times a normal phase, as Eniris reports for a
# three-inverter plant.
SUMMED = '''
local p = host._modbus_registers.holding[%d]
for k = 0, 2 do
  p[k * 8 + 1] = p[k * 8 + 1] * 3
  p[k * 8 + 3] = p[k * 8 + 3] * 3
end
''' % REG_PHASES


def run(body: str, setup: str = "") -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
dofile("{FIXTURE}")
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
  for _, der in ipairs({{"pv", "meter", "battery"}}) do
    local list = host._emitted[der] or {{}}
    print(tag .. "." .. der .. ".count " .. #list)
    if #list > 0 then
      for k, v in pairs(list[#list]) do
        if type(v) ~= "table" then print(tag .. "." .. der .. "." .. k .. " " .. tostring(v)) end
      end
    end
  end
  print(tag .. ".sn " .. tostring(host._sn))
  print(tag .. ".logs " .. table.concat(host._logs, " || "))
end
local function refuse(addr) host._modbus_read_fail_addresses[addr] = "{REFUSAL}" end
local function answer(addr) host._modbus_read_fail_addresses[addr] = nil end
local function fresh()
  host._emitted = {{}}
  host._sn = nil
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_saj_emanager_picks_the_controller_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/saj-emanager.lua", str(FIXTURE)],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_saj_emanager_reads_everything_after_a_silent_start() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    for der in ("pv", "meter", "battery"):
        assert out[f"asleep.{der}.count"] == "0", der
        assert out[f"awake.{der}.count"] == "1", der
    assert out["asleep.sn"] == "nil"
    assert out["awake.sn"] == SERIAL
    assert "DeviceNum=3" in out["awake.logs"]
    assert float(out["awake.pv.W"]) == pytest.approx(-12000)
    assert float(out["awake.pv.lifetime_wh"]) == pytest.approx(500000)
    assert float(out["awake.battery.W"]) == pytest.approx(-3000)
    assert float(out["awake.battery.total_charge_Wh"]) == pytest.approx(200000)
    assert float(out["awake.meter.W"]) == pytest.approx(800)
    assert float(out["awake.meter.L1_V"]) == pytest.approx(230.4)
    assert float(out["awake.meter.L1_W"]) == pytest.approx(266)
    assert float(out["awake.meter.Hz"]) == pytest.approx(50.02)


def test_saj_emanager_divides_a_summed_phase_after_a_silent_start() -> None:
    # The divide needs the device count. Up to 0.1.2 a silent start gave up
    # on it, and 150.06 Hz and 691.2 V went out for the rest of the session.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
host._modbus_read_error = nil
poll(1)
report("awake")
''', setup=SUMMED)
    assert float(out["awake.meter.Hz"]) == pytest.approx(50.02)
    assert float(out["awake.meter.L1_V"]) == pytest.approx(230.4)
    assert "divisor 3" in out["awake.logs"]


def test_saj_emanager_identity_waits_for_the_summary() -> None:
    # A summary that does not answer emits nothing, and the identity is not
    # read in that poll; the phase and energy blocks are not either.
    out = run(f'''
refuse({REG_SUMMARY})
poll(10)
report("refused")
local reads = {{}}
for _, call in ipairs(host._calls) do
  if call.func == "modbus_read" then reads[call.args[1]] = true end
end
for _, addr in ipairs({{{REG_DEVICE_NUM}, {REG_SLOT0}, {REG_PHASES}, {REG_ENERGY}}}) do
  print("read." .. addr .. " " .. tostring(reads[addr] == true))
end
answer({REG_SUMMARY})
poll(1)
report("back")
''')
    for der in ("pv", "meter", "battery"):
        assert out[f"refused.{der}.count"] == "0", der
        assert out[f"back.{der}.count"] == "1", der
    for addr in (REG_DEVICE_NUM, REG_SLOT0, REG_PHASES, REG_ENERGY):
        assert out[f"read.{addr}"] == "false", addr
    assert out["refused.sn"] == "nil"
    assert out["back.sn"] == SERIAL


def test_saj_emanager_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
refuse({REG_PHASES})
refuse({REG_ENERGY})
poll(1)
report("p")
''')
    assert float(out["p.meter.W"]) == pytest.approx(800)
    assert float(out["p.pv.W"]) == pytest.approx(-12000)
    assert float(out["p.battery.W"]) == pytest.approx(-3000)
    for key in ("meter.L1_V", "meter.L1_A", "meter.L1_W", "meter.Hz",
                "pv.lifetime_wh", "battery.total_charge_Wh",
                "battery.total_discharge_Wh"):
        assert f"p.{key}" not in out, key


@pytest.mark.parametrize("addr, key, want", [
    (REG_DEVICE_NUM, "sn", SERIAL),
    (REG_SLOT0, "sn", SERIAL),
    (REG_PHASES, "meter.L1_V", "230.4"),
    (REG_ENERGY, "pv.lifetime_wh", "500000"),
])
def test_saj_emanager_block_given_up_is_asked_again(
        addr: int, key: str, want: str) -> None:
    # Three refusals while the summary answers give the block up. Once it
    # answers again it is back within five minutes, not after a restart.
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
    assert f"soon.{key}" not in out or out[f"soon.{key}"] == "nil"
    assert "asking again every 5 minutes" in out["later.logs"]
    assert "answers again" in out["later.logs"]
    if key == "sn":
        assert out["later.sn"] == want
    else:
        assert float(out[f"later.{key}"]) == pytest.approx(float(want))
