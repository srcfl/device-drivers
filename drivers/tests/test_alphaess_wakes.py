"""alphaess: the inverter is read again once it answers, without a restart.

Up to 1.3.0 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. The map check made it worse: once 0x074E (Protocol
Version) had missed three times the driver settled on the old V1.17 map for
the session, so a silent start also dropped the grid meter and PV strings 4
to 6.

Since 1.3.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. 0x074E is asked only
after another read answered in the same poll, so a silent poll decides
nothing, and the old map needs three misses from polls where the inverter
answered. PV is sent once the map is known. The values are synthetic, not a
capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "alphaess.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
MAP = 0x074E


def u16(value: int) -> int:
    return value & 0xFFFF


def i32(value: int) -> tuple[int, int]:
    raw = value & 0xFFFFFFFF
    return raw >> 16, raw & 0xFFFF


SITE: dict[int, int] = {
    0x0017: u16(52),                     # L1 5.2 A
    0x001A: 5001,                        # 50.01 Hz
    0x0021: i32(-1500)[0], 0x0022: i32(-1500)[1],  # feeding 1500 W
    0x0100: 5120,                        # 512.0 V
    0x0102: 875,                         # 87.5 %
    0x010D: 150, 0x0110: 230,            # cells 15.0-23.0 C
    0x0126: u16(-2000),                  # charging 2000 W
    0x041D: 3500, 0x041E: 82,            # PV1 350.0 V, 8.2 A
    0x041F: 0, 0x0420: 2870,             # PV1 2870 W
    0x0423: 0, 0x0424: 1200,             # PV2 1200 W
    0x042F: 0, 0x0430: 900,              # PV5 900 W: current map only
    MAP: 0,
}


def run(body: str) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {value}"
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
  local old = false
  for _, line in ipairs(host._logs) do
    if line:find("predates protocol") then old = true end
  end
  print(tag .. ".old_map " .. tostring(old))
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


def test_alphaess_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/alphaess.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_alphaess_sends_nothing_while_asleep_and_all_once_awake() -> None:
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
    assert float(out["awake.pv.w"]) == -(2870 + 1200 + 900)
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(350.0)
    assert float(out["awake.battery.w"]) == 2000
    assert float(out["awake.battery.soc"]) == pytest.approx(0.875)
    assert float(out["awake.meter.w"]) == -1500
    assert float(out["awake.meter.hz"]) == pytest.approx(50.01)


def test_alphaess_silent_start_keeps_the_current_map() -> None:
    # Up to 1.3.0 three silent polls settled on the old map for the session.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(3)
report("awake")
''')
    assert "asleep.calls.1870" not in out     # not asked while nothing answers
    assert out["awake.old_map"] == "false"
    assert out["awake.calls.1870"] == "1"
    assert out["awake.words.1053"] == "24"
    assert out["awake.meter.count"] == "3"
    assert out["awake.pv.count"] == "3"


def test_alphaess_old_map_counts_only_misses_from_polls_that_answered() -> None:
    out = run(f'''
{refuse(MAP)}
host._modbus_read_error = "{TRANSPORT}"
poll(10)
host._modbus_read_error = nil
poll(2)
report("two")
poll(1)
report("three")
poll(2)
report("five")
''')
    assert out["two.old_map"] == "false"
    assert out["two.pv.count"] == "0"          # map not known yet
    assert out["two.battery.count"] == "2"
    assert out["three.old_map"] == "true"
    assert out["three.calls.1870"] == "3"
    assert out["five.calls.1870"] == "3"
    assert out["five.pv.count"] == "2"
    assert float(out["five.pv.w"]) == -(2870 + 1200)
    assert out["five.words.1053"] == "12"
    assert out["five.meter.count"] == "0"
    assert "five.calls.23" not in out


def test_alphaess_old_map_moves_to_current_once_the_register_answers() -> None:
    # An inverter that refused 0x074E while booting must not lose its meter
    # until restart: on "old" the register is still asked every five minutes.
    out = run(f'''
{refuse(MAP)}
poll(3)
report("old")
host._modbus_read_fail_addresses[{MAP}] = nil
poll(59)
report("waiting")
poll(2)
report("current")
''')
    assert out["old.old_map"] == "true"
    assert out["old.meter.count"] == "0"
    assert out["waiting.calls.1870"] == "3"     # nothing asked within 5 min
    assert out["waiting.meter.count"] == "0"
    assert out["current.calls.1870"] == "4"
    assert int(out["current.meter.count"]) >= 1
    assert out["current.words.1053"] == "24"
    assert float(out["current.pv.w"]) == -(2870 + 1200 + 900)


def test_alphaess_asks_the_map_only_after_another_read_answered() -> None:
    out = run('''
poll(1)
print("order " .. read_order())
''')
    order = [int(a) for a in out["order"].split(",")]
    assert order.index(MAP) > order.index(0x0100)


def test_alphaess_map_found_when_only_pv_answers_first() -> None:
    # The battery block refused: the map is asked once PV has answered.
    out = run(f'''
{refuse(0x0100)}
poll(1)
report("one")
poll(1)
report("two")
''')
    assert out["one.calls.1870"] == "1"
    assert out["one.meter.count"] == "1"
    assert out["one.pv.count"] == "0"
    assert out["two.pv.count"] == "1"
    assert float(out["two.pv.w"]) == -(2870 + 1200 + 900)


@pytest.mark.parametrize("failed, kind", [(0x041D, "pv"), (0x0100, "battery"),
                                          (0x0017, "meter")])
def test_alphaess_stream_left_out_when_its_read_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse(failed)}
poll(2)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert (out[f"p.{der}.count"] == "0") == (der == kind), der
