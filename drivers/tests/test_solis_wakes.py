"""solis: the inverter is read again once it answers, without a restart.

Up to 2.2.1 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing but
zeros until FTW restarted it. A register that did not answer was sent as
zero, so a silent inverter looked like a site with no PV, an empty battery
and no grid flow.

Since 2.2.2 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A field whose register
did not answer is left out. PV goes out only when 33057 answered, the
battery only when 33149 and its direction 33135 answered, the meter only
when 33257 answered. The serial is read last. The values are synthetic, not
a capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "solis.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x04 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"


def i32(value: int) -> list[int]:
    raw = value & 0xFFFFFFFF
    return [raw >> 16, raw & 0xFFFF]


def serial(text: str) -> list[int]:
    padded = text.ljust(32)
    return [ord(padded[i]) * 256 + ord(padded[i + 1]) for i in range(0, 32, 2)]


LIMITS = [0] * 18                        # 33143-33160, one read
LIMITS[0], LIMITS[1], LIMITS[17] = 1000, 1500, 0x0001

SITE: dict[int, list[int]] = {
    33004: serial("1031A12345678901"),
    33029: i32(12345),                   # PV lifetime, kWh
    33049: [3900, 85],                   # MPPT1 390.0 V, 8.5 A
    33051: [3800, 80],                   # MPPT2 380.0 V, 8.0 A
    33057: i32(3150),                    # PV 3150 W
    33093: [412],                        # inverter 41.2 C
    33096: [231],                        # battery 23.1 C
    33133: [512],                        # 51.2 V
    33134: [200],                        # 20.0 A
    33135: [1],                          # discharging
    33139: [60],                         # 60 %
    33143: LIMITS,
    33149: i32(1000),                    # 1000 W
    33161: i32(500),
    33165: i32(400),
    33251: [2301, 500, 2302, 510, 2303, 520],
    33257: i32(-400) + i32(-300) + i32(100),  # vendor sign: + = export
    33282: [5001],
    33283: i32(123456),
    33285: i32(654),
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
local function last_read()
  local addr
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_read" then addr = c.args[1] end
  end
  return addr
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


def test_solis_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/solis.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_solis_sends_nothing_while_asleep_and_all_once_awake() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"asleep.{der}.count"] == "0", der
    assert "asleep.metric.meter_l1_w" not in out
    assert out["asleep.sn"] == "nil"
    assert float(out["awake.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(390.0)
    assert float(out["awake.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["awake.battery.soc"]) == pytest.approx(0.6)
    assert float(out["awake.meter.w"]) == pytest.approx(600.0)
    assert float(out["awake.meter.l3_w"]) == pytest.approx(-100.0)
    assert float(out["awake.meter.hz"]) == pytest.approx(50.01)
    assert out["awake.sn"] == "1031A12345678901"


def test_solis_reads_the_serial_last() -> None:
    out = run('''
driver_init({})
poll(1)
print("last " .. tostring(last_read()))
''')
    assert out["last"] == "33004"


@pytest.mark.parametrize("failed, kind", [(33057, "pv"), (33149, "battery"),
                                          (33135, "battery"),
                                          (33257, "meter")])
def test_solis_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
{refuse(failed)}
driver_init({{}})
poll(1)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"p.{der}.count"] == ("0" if der == kind else "1"), der


def test_solis_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(33029, 33049, 33051, 33133, 33134, 33139, 33161, 33165, 33251,
        33282, 33283, 33285)}
driver_init({{}})
poll(1)
report("p")
''')
    for key in ("pv.mppt1_v", "pv.mppt1_a", "pv.mppt2_v", "pv.mppt2_a",
                "pv.lifetime_wh", "battery.v", "battery.a", "battery.soc",
                "battery.charge_wh", "battery.discharge_wh",
                "battery.available_charge_W", "meter.l1_v", "meter.l1_a",
                "meter.hz", "meter.import_wh", "meter.export_wh",
                "metric.pv_mppt1_v", "metric.pv_mppt2_a",
                "metric.battery_dc_v", "metric.battery_dc_a",
                "metric.meter_l1_v", "metric.meter_l3_a", "metric.grid_hz"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["p.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["p.meter.w"]) == pytest.approx(600.0)


def test_solis_healthy_poll_sends_every_field() -> None:
    out = run('''
driver_init({})
poll(1)
report("p")
''')
    assert float(out["p.pv.lifetime_wh"]) == pytest.approx(12345000.0)
    assert float(out["p.battery.v"]) == pytest.approx(51.2)
    assert float(out["p.battery.available_charge_W"]) == pytest.approx(5120.0)
    assert float(out["p.meter.import_wh"]) == pytest.approx(1234560.0)
    assert float(out["p.metric.meter_l1_w"]) == pytest.approx(400.0)
