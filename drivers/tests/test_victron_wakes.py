"""victron: the GX is read again once it answers, without a restart.

Up to 2.2.2 every read went through a guard that left a register alone until
restart after three misses. A GX booting, restarting or held by another
Modbus client when FTW started used up every try, and the driver then sent
nothing until FTW restarted it.

Since 2.2.3 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. PV is still the sum of
the parts that answered (808 AC-coupled, 850 DC-coupled), the meter goes out
only when 820 answered, the battery only when 840 answered. The values are
synthetic, not a capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "victron.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"


def i16(value: int) -> int:
    return value & 0xFFFF


SITE: dict[int, list[int]] = {
    808: [500, 600, 700],                  # AC-coupled PV 1800 W
    820: [i16(-400), i16(-300), 100],      # grid -600 W: export
    840: [512, i16(-195), i16(-1000), 60],  # 51.2 V, -19.5 A, -1000 W, 60 %
    850: [1350],                           # DC-coupled PV 1350 W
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
  print(tag .. ".sn " .. tostring(host._sn))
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


def test_victron_picks_the_gx_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/victron.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_victron_sends_nothing_while_silent_and_all_once_it_answers() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(10)
report("silent")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"silent.{der}.count"] == "0", der
    assert not any(k.startswith("silent.metric.") for k in out)
    assert float(out["awake.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["awake.meter.w"]) == pytest.approx(-600.0)
    assert float(out["awake.meter.l3_w"]) == pytest.approx(100.0)
    assert float(out["awake.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["awake.battery.a"]) == pytest.approx(-19.5)
    assert float(out["awake.battery.soc"]) == pytest.approx(0.6)
    # The system service has no serial; the driver sets none.
    assert out["awake.sn"] == "nil"


def test_victron_reads_the_gx_after_a_silent_mid_session() -> None:
    out = run(f'''
driver_init({{}})
poll(2)
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("silent")
host._modbus_read_error = nil
poll(1)
report("back")
''')
    assert out["silent.pv.count"] == "2"
    assert out["back.pv.count"] == "3"
    assert out["back.meter.count"] == "3"
    assert out["back.battery.count"] == "3"


@pytest.mark.parametrize("failed, kind", [((808, 811, 814, 850), "pv"),
                                          ((820,), "meter"),
                                          ((840,), "battery")])
def test_victron_stream_left_out_when_its_power_does_not_answer(
        failed: tuple[int, ...], kind: str) -> None:
    out = run(f'''
{refuse(*failed)}
driver_init({{}})
poll(1)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"p.{der}.count"] == ("0" if der == kind else "1"), der


def test_victron_pv_part_refused_on_an_answering_gx_is_asked_again() -> None:
    # A GX without DC-coupled MPPT refuses 850: PV is the AC part alone. If
    # an MPPT is added later, 850 counts again within five minutes.
    out = run(f'''
{refuse(850)}
driver_init({{}})
poll(6)
report("refused")
host._modbus_read_fail_addresses[850] = nil
poll(61)
report("back")
''')
    assert float(out["refused.pv.w"]) == pytest.approx(-1800.0)
    assert float(out["back.pv.w"]) == pytest.approx(-3150.0)
