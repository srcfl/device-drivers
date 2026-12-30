"""varta: the storage is read again once it answers, without a restart.

Up to 1.1.2 every read went through a guard that left a register alone until
restart after three misses. A unit that was off, restarting or held by another
Modbus client at start-up used up every try, and the driver then sent zeros
until FTW restarted it. A register that did not answer was sent as zero.

Since 1.1.3 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. The battery goes out only when its power answered,
the meter only when grid power answered.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "varta.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"

SITE = {
    1066: 0xFC18,  # battery -1000 W (discharge)
    1068: 55,      # SoC 55 %
    1078: 0xFA24,  # grid -1500 W: import, VARTA counts export as positive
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
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function report(tag)
  for _, der in ipairs({{"battery", "meter"}}) do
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


def test_varta_picks_the_unit_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/varta.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_varta_reads_every_field_after_a_silent_start() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["asleep.battery.count"] == "0"
    assert out["asleep.meter.count"] == "0"
    assert float(out["awake.battery.W"]) == pytest.approx(-1000)
    assert float(out["awake.battery.SoC_nom_fract"]) == pytest.approx(0.55)
    assert float(out["awake.meter.W"]) == pytest.approx(1500)


@pytest.mark.parametrize("failed, kind", [(1066, "battery"), (1078, "meter")])
def test_varta_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse([failed])}
poll(2)
report("p")
''')
    other = "meter" if kind == "battery" else "battery"
    assert out[f"p.{kind}.count"] == "0"
    assert out[f"p.{other}.count"] == "2"


def test_varta_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse([1068])}
poll(1)
report("p")
''')
    assert float(out["p.battery.W"]) == pytest.approx(-1000)
    assert float(out["p.meter.W"]) == pytest.approx(1500)
    for key in ("battery.SoC_nom_fract",):
        assert f"p.{key}" not in out, key


def test_varta_asks_a_given_up_register_again() -> None:
    # SoC refused for six polls while the rest answer, then it answers: it
    # must be back within five minutes.
    out = run(f'''
{refuse([1068])}
poll(6)
report("refused")
host._modbus_read_fail_addresses[1068] = nil
host._millis_counter = host._millis_counter + 5 * 60 * 1000
poll(1)
report("back")
''')
    assert "refused.battery.SoC_nom_fract" not in out
    assert float(out["back.battery.SoC_nom_fract"]) == pytest.approx(0.55)


def test_varta_export_is_negative() -> None:
    out = run('''
host._modbus_registers.holding[1078] = 2200
driver_init({})
poll(1)
report("p")
''')
    assert float(out["p.meter.W"]) == pytest.approx(-2200)
