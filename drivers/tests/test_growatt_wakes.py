"""growatt: the inverter is read again once it answers, without a restart.

Up to 2.2.2 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. A hybrid inverter's battery registers were among them, so
after such a start the battery looked absent, as on a PV-only inverter.

Since 2.2.3 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. Whether a battery is
there is still decided on each poll from the values that answered; a
battery read that misses on an inverter that does answer is asked again, so
a battery that answers later is picked up. The values are synthetic, not a
capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "growatt.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x04 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
BATTERY = (1009, 1011, 1013, 1014, 1040)

SITE: dict[int, list[int]] = {
    1: [0, 41000],         # PV 4100 W
    3: [3500, 62],         # MPPT1 350.0 V, 6.2 A
    7: [3400, 55],         # MPPT2 340.0 V, 5.5 A
    37: [5001],            # 50.01 Hz
    38: [2310], 39: [52],  # L1 231.0 V, 5.2 A
    42: [2290], 43: [41],
    46: [2300], 47: [33],
    91: [0, 123456],       # PV lifetime 12345.6 kWh
    93: [387],             # inverter 38.7 C
    1009: [0, 0],          # discharge 0 W
    1011: [0, 15000],      # charge 1500 W
    1013: [520],           # 52.0 V
    1014: [64],            # 64 %
    # Grid power, 1015-1030, import then export: L1, L2, L3, total.
    1015: [0, 4500] + [0] * 4 + [0, 4500] + [0] * 8,     # 450 W import
    1046: [0, 51000],
    1050: [0, 22000],
    1040: [212],           # battery 21.2 C
    1114: [230, 198],
}


def lua_list(values: list[int]) -> str:
    return "{" + ", ".join(str(v) for v in values) + "}"


def run(body: str) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {lua_list(values)}"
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


def allow(*addrs: int) -> str:
    return "\n".join(f"host._modbus_read_fail_addresses[{a}] = nil"
                     for a in addrs)


def test_growatt_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/growatt.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_growatt_sends_nothing_while_asleep_and_all_once_awake() -> None:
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
    assert float(out["awake.pv.w"]) == pytest.approx(-4100.0)
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(350.0)
    assert float(out["awake.battery.w"]) == pytest.approx(1500.0)
    assert float(out["awake.battery.soc"]) == pytest.approx(0.64)
    assert float(out["awake.meter.w"]) == pytest.approx(450.0)
    assert float(out["awake.meter.l1_v"]) == pytest.approx(231.0)


def test_growatt_battery_still_found_after_a_silent_start() -> None:
    # Up to 2.2.2 three silent polls used up the battery reads for the
    # session, and a hybrid looked like a PV-only inverter.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
host._modbus_read_error = nil
poll(3)
report("awake")
''')
    assert out["awake.battery.count"] == "3"
    assert float(out["awake.battery.w"]) == pytest.approx(1500.0)


def test_growatt_battery_that_did_not_answer_is_asked_again() -> None:
    out = run(f'''
{refuse(*BATTERY)}
poll(6)
report("refused")
{allow(*BATTERY)}
host._millis_counter = host._millis_counter + 5 * 60 * 1000
poll(1)
report("back")
''')
    assert out["refused.battery.count"] == "0"
    assert out["refused.pv.count"] == "6"
    assert out["back.battery.count"] == "1"
    assert float(out["back.battery.soc"]) == pytest.approx(0.64)


@pytest.mark.parametrize("failed, kind", [((1,), "pv"), (BATTERY, "battery"),
                                          ((1015,), "meter")])
def test_growatt_stream_left_out_when_it_does_not_answer(
        failed: tuple[int, ...], kind: str) -> None:
    out = run(f'''
{refuse(*failed)}
poll(2)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert (out[f"p.{der}.count"] == "0") == (der == kind), der


def test_growatt_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(3, 7, 37, 38, 39, 91, 93, 1013, 1014, 1046, 1050, 1040)}
poll(1)
report("p")
''')
    for key in ("pv.mppt1_v", "pv.mppt2_a", "pv.lifetime_wh", "battery.v",
                "battery.soc", "battery.temp_c", "meter.hz", "meter.l1_v",
                "meter.import_wh", "meter.export_wh",
                "metric.grid_hz", "metric.inverter_temp_c",
                "metric.battery_dc_v", "metric.meter_l1_v"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == pytest.approx(-4100.0)
    assert float(out["p.battery.w"]) == pytest.approx(1500.0)
    assert float(out["p.meter.w"]) == pytest.approx(450.0)
