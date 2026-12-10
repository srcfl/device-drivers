"""wallbox: the charger is read again once it answers, without a restart.

Up to 1.1.0 every read went through a guard that left a register alone until
restart after three misses. A charger off, restarting or held by another
Modbus client when FTW started used up every try on its power register, and
the driver then sent nothing until FTW restarted it.

Since 1.1.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. The EV stream still
goes out only when power (4) answered; session energy (7) and maximum
current (9) are left out when they do not answer. The values are synthetic,
not a capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "wallbox.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"

SITE: dict[int, list[int]] = {
    4: [0, 7200],        # 7200 W
    7: [0, 12345],       # 12345 Wh this session
    9: [32],             # 32 A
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
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function report(tag)
  local list = host._emitted.ev or {{}}
  print(tag .. ".ev.count " .. #list)
  if #list > 0 then
    for k, v in pairs(list[#list]) do
      if type(v) ~= "table" then print(tag .. ".ev." .. k .. " " .. tostring(v)) end
    end
  end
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


def test_wallbox_picks_the_charger_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/wallbox.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_wallbox_sends_nothing_while_silent_and_all_once_it_answers() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(10)
report("silent")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["silent.ev.count"] == "0"
    assert float(out["awake.ev.w"]) == pytest.approx(7200.0)
    assert float(out["awake.ev.session_wh"]) == pytest.approx(12345.0)
    assert float(out["awake.ev.max_a"]) == pytest.approx(32.0)


def test_wallbox_left_out_when_its_power_does_not_answer() -> None:
    out = run(f'''
{refuse(4)}
driver_init({{}})
poll(1)
report("p")
''')
    assert out["p.ev.count"] == "0"


def test_wallbox_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(7, 9)}
driver_init({{}})
poll(1)
report("p")
''')
    assert "p.ev.session_wh" not in out
    assert "p.ev.max_a" not in out
    assert float(out["p.ev.w"]) == pytest.approx(7200.0)


def test_wallbox_register_refused_on_an_answering_charger_is_asked_again() -> None:
    out = run(f'''
{refuse(7)}
driver_init({{}})
poll(6)
report("refused")
host._modbus_read_fail_addresses[7] = nil
poll(61)
report("back")
''')
    assert "refused.ev.session_wh" not in out
    assert float(out["back.ev.session_wh"]) == pytest.approx(12345.0)
