"""kstar: the inverter is read again once it answers, without a restart.

Up to 1.3.0 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. The model code at 3045 decides how many meter phases to
read; once it had used up its tries the phase count stayed unknown and the
grid meter was never read for the session.

Since 1.3.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. The model is asked only
after PV or the battery block answered in the same poll, so a silent poll
decides nothing. The values are synthetic, not a capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "kstar.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x04 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
MODEL = 3045
E10KT = 32


def u16(value: int) -> int:
    return value & 0xFFFF


SITE: dict[int, int] = {
    3000: 3900,                          # PV1 390.0 V
    3012: 850,                           # PV1 8.50 A
    3024: 2000, 3025: 1150,              # PV1 + PV2 3150 W
    3045: E10KT,                         # three phase
    3055: 412,                           # inverter 41.2 C
    3063: 5120,                          # 51.20 V
    3065: u16(-1500),                    # vendor: - is charging
    3066: 600,                           # 60.0 %
    3067: 231,                           # 23.1 C
    3097: 2301, 3098: 5001, 3099: u16(-2500),
    3100: u16(-400),                     # R, vendor: - is import
    3104: u16(-300),                     # S
    3108: 100,                           # T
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
  local calls, words = {{}}, {{}}
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_read" then
      calls[c.args[1]] = (calls[c.args[1]] or 0) + 1
      words[c.args[1]] = c.args[2]
    end
  end
  for addr, n in pairs(calls) do
    print(tag .. ".calls." .. addr .. " " .. n)
    print(tag .. ".words." .. addr .. " " .. words[addr])
  end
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


def test_kstar_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/kstar.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_kstar_sends_nothing_while_asleep_and_all_once_awake() -> None:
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
    assert float(out["awake.pv.w"]) == -3150
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(390.0)
    assert float(out["awake.battery.w"]) == 1500
    assert float(out["awake.battery.soc"]) == pytest.approx(0.6)
    assert float(out["awake.meter.w"]) == 600
    assert float(out["awake.meter.hz"]) == pytest.approx(50.01)


def test_kstar_silent_start_still_reads_the_model_and_the_meter() -> None:
    # Up to 1.3.0 three silent polls used up the model read for the session.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(3)
report("awake")
''')
    assert "asleep.calls.3045" not in out     # not asked while nothing answers
    assert out["awake.calls.3045"] == "1"
    assert out["awake.words.3097"] == "12"
    assert out["awake.meter.count"] == "3"


def test_kstar_model_that_did_not_answer_is_asked_again() -> None:
    out = run(f'''
{refuse(MODEL)}
poll(6)
report("refused")
host._modbus_read_fail_addresses[{MODEL}] = nil
host._millis_counter = host._millis_counter + 5 * 60 * 1000
poll(1)
report("back")
''')
    assert out["refused.calls.3045"] == "3"
    assert out["refused.meter.count"] == "0"
    assert out["refused.pv.count"] == "6"
    assert out["back.calls.3045"] == "4"
    assert out["back.meter.count"] == "1"
    assert float(out["back.meter.w"]) == 600


def test_kstar_asks_the_model_after_pv_and_battery() -> None:
    out = run('''
poll(1)
print("order " .. read_order())
''')
    order = [int(a) for a in out["order"].split(",")]
    assert order.index(MODEL) > order.index(3000)
    assert order.index(MODEL) > order.index(3055)


@pytest.mark.parametrize("failed, kind", [(3000, "pv"), (3055, "battery"),
                                          (3097, "meter")])
def test_kstar_stream_left_out_when_its_read_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse(failed)}
poll(2)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert (out[f"p.{der}.count"] == "0") == (der == kind), der
