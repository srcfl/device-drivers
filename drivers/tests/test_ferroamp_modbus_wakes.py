"""ferroamp_modbus: the EnergyHub is read again once it answers, without a restart.

Up to 2.2.2 every read went through a guard that left a register alone until
restart after three misses. An EnergyHub that was off, restarting or held by
another Modbus client at start-up used up every try, and the driver then
sent nothing until FTW restarted it.

Since 2.2.3 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. The meter and PV still
go out only when their power answered.
"""

from __future__ import annotations

import struct
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "ferroamp_modbus.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"


def f32(value: float) -> list[int]:
    """The EnergyHub's float: low word at the lower address."""
    hi, lo = struct.unpack(">HH", struct.pack(">f", value))
    return [lo, hi]


def slots(*values: float) -> list[int]:
    """Floats at offsets 0, 4, 8 of a block."""
    words: list[int] = []
    for value in values:
        words += f32(value) + [0, 0]
    return words


def lua_list(words: list[int]) -> str:
    return "{" + ", ".join(str(w) for w in words) + "}"


# Synthetic values, not a capture.
REGISTERS = {
    2016: f32(50.02),                # Hz
    2032: slots(231, 229, 230),      # V
    3100: f32(1.25),                 # kW, import
    3112: slots(2, 1.5, 2),          # A, active
    3136: slots(3.5, 2.5, 2.9),      # A, RMS
    3064: slots(800, 4100),          # kWh exported, imported
    5100: f32(3.4),                  # kW solar
    5064: f32(9100),                 # kWh solar
    6100: f32(2.5),                  # kW, discharging
    6016: f32(64),                   # %
    6064: slots(1200, 1500),         # kWh discharged, charged
}


def run(body: str) -> dict[str, str]:
    setup = "\n".join(f"host._modbus_registers.input[{addr}] = {lua_list(words)}"
                      for addr, words in REGISTERS.items())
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
local function wait_ms(ms) host._millis_counter = host._millis_counter + ms end
local function report(tag)
  for _, der in ipairs({{"meter", "pv", "battery"}}) do
    local list = host._emitted[der] or {{}}
    print(tag .. "." .. der .. ".count " .. #list)
    if #list > 0 then
      for k, v in pairs(list[#list]) do
        if type(v) ~= "table" then print(tag .. "." .. der .. "." .. k .. " " .. tostring(v)) end
      end
    end
  end
  print(tag .. ".logs " .. table.concat(host._logs, " || "))
end
local function refuse(addr) host._modbus_read_fail_addresses[addr] = "{REFUSAL}" end
local function answer(addr) host._modbus_read_fail_addresses[addr] = nil end
local function fresh() host._emitted = {{}} end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_ferroamp_modbus_picks_the_energyhub_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/ferroamp_modbus.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_ferroamp_modbus_reads_everything_after_a_silent_start() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    for der in ("meter", "pv", "battery"):
        assert out[f"asleep.{der}.count"] == "0", der
        assert out[f"awake.{der}.count"] == "1", der
    want = {
        "meter.w": 1250, "meter.hz": 50.02, "meter.l1_v": 231,
        "meter.l2_a": 2.5, "meter.l1_w": 462, "meter.export_wh": 800000,
        "meter.import_wh": 4100000, "pv.w": -3400,
        "pv.lifetime_wh": 9100000, "battery.w": -2500, "battery.soc": 0.64,
        "battery.discharge_wh": 1200000, "battery.charge_wh": 1500000,
    }
    for key, value in want.items():
        assert float(out[f"awake.{key}"]) == pytest.approx(value, abs=0.01), key


@pytest.mark.parametrize("failed, kind", [(3100, "meter"), (5100, "pv")])
def test_ferroamp_modbus_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
refuse({failed})
poll(1)
report("p")
''')
    assert out[f"p.{kind}.count"] == "0"
    for other in {"meter", "pv", "battery"} - {kind}:
        assert out[f"p.{other}.count"] == "1", other


def test_ferroamp_modbus_fields_that_do_not_answer_are_left_out() -> None:
    out = run('''
for _, addr in ipairs({2016, 2032, 3112, 3136, 3064, 5064, 6016, 6064}) do
  refuse(addr)
end
poll(1)
report("p")
''')
    assert float(out["p.meter.w"]) == pytest.approx(1250, abs=0.01)
    assert float(out["p.pv.w"]) == pytest.approx(-3400, abs=0.01)
    assert float(out["p.battery.w"]) == pytest.approx(-2500, abs=0.01)
    for key in ("meter.hz", "meter.l1_v", "meter.l1_a", "meter.l1_w",
                "meter.import_wh", "meter.export_wh", "pv.lifetime_wh",
                "battery.soc", "battery.charge_wh", "battery.discharge_wh"):
        assert f"p.{key}" not in out, key


@pytest.mark.parametrize("addr, key, want", [
    (2016, "meter.hz", 50.02),
    (2032, "meter.l1_v", 231),
    (3100, "meter.w", 1250),
    (3112, "meter.l1_w", 462),
    (3136, "meter.l1_a", 3.5),
    (3064, "meter.import_wh", 4100000),
    (5100, "pv.w", -3400),
    (5064, "pv.lifetime_wh", 9100000),
    (6100, "battery.w", -2500),
    (6016, "battery.soc", 0.64),
    (6064, "battery.charge_wh", 1500000),
])
def test_ferroamp_modbus_register_given_up_is_asked_again(
        addr: int, key: str, want: float) -> None:
    # Three refusals while the rest answer give the register up. Once it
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
    assert f"soon.{key}" not in out
    assert "asking again every 5 minutes" in out["later.logs"]
    assert "answers again" in out["later.logs"]
    assert float(out[f"later.{key}"]) == pytest.approx(want, abs=0.01)
