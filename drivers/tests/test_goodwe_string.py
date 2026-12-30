"""goodwe_string: solar from GoodWe inverters without a battery.

The register values are the ones the open goodwe library's recordings hold
(github.com/marcelblijleven/goodwe, tests/sample/dt), and the expected figures
are what that library's own tests decode them to. The GW10K-MS was recorded
over Modbus TCP. Serial numbers here are made up.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "goodwe_string.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

NONE = 0xFFFF
RUNTIME, IDENTITY = 30100, 30001


def runtime(strings, volts, amps, hz, power, mode, temp, lifetime) -> list[int]:
    """The block 30100-30172 with the registers the driver reads filled in."""
    regs = [0] * 73

    def put(addr: int, values) -> None:
        regs[addr - RUNTIME:addr - RUNTIME + len(values)] = values

    pairs = [word for pair in strings for word in pair]
    put(30103, pairs + [NONE] * (12 - len(pairs)))
    put(30118, volts)
    put(30121, amps)
    put(30124, [hz, hz, hz])
    put(30127, [power >> 16 & NONE, power & NONE])
    put(30129, [mode])
    put(30141, [temp])
    put(30145, [lifetime >> 16 & NONE, lifetime & NONE])
    return regs


GW6000_DT = runtime([(3208, 31), (3241, 32)], [2256, 2297, 2310], [27, 26, 27],
                    4998, 1835, 1, 413, 133502)
GW50KS_MT = runtime([(7080, 164), (7233, 145), (7402, 179), (7463, 175)],
                    [2350, 2349, 2329], [806, 807, 806], 5001, 47967, 1, 342, 85569)
GW10K_MS = runtime([(4006, 69), (3640, 36), (3337, 62)], [2411, NONE, NONE],
                   [247, NONE, NONE], 4998, 5914, 1, 360, 9982)
GW8K_DT = runtime([(2755, 6), (5108, 8)], [2372, 2405, 2352], [10, 10, 10],
                  5008, 643, 1, 453, 0xFFFFFFFF)
GW5000D_NS = runtime([(2244, 0), (2918, 0)], [2405, NONE, NONE], [0, NONE, NONE],
                     4997, 0, 0, 14, 8817)


def text(value: str, registers: int) -> list[int]:
    raw = value.encode().ljust(registers * 2, b"\0")
    return [raw[i] * 256 + raw[i + 1] for i in range(0, len(raw), 2)]


def identity(serial: str, model: str = "") -> list[int]:
    regs = [0] * 40
    regs[3:11] = text(serial, 8)
    regs[11:16] = text(model, 5) if model else [NONE] * 5
    return regs


def lua(body: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
local function show()
  local rows = host._emitted.pv or {{}}
  print("emits " .. #rows)
  if #rows > 0 then
    for k, v in pairs(rows[#rows]) do print(k .. " " .. tostring(v)) end
  end
end
dofile("{DRIVER}")
{body}
'''
    result = subprocess.run([str(LUA), "-"], input=script,
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.splitlines() if " " in line)


def block(addr: int, values: list[int]) -> str:
    return (f"host._modbus_registers.holding[{addr}] = "
            f"{{{', '.join(map(str, values))}}}\n")


def poll(values: list[int]) -> dict[str, float]:
    out = lua(block(RUNTIME, values) + "driver_init({})\ndriver_poll()\nshow()")
    return {k: float(v) for k, v in out.items()}


@pytest.mark.parametrize(("registers", "expected", "absent"), [
    (GW6000_DT, {"w": -1835, "lifetime_wh": 13_350_200, "mppt1_v": 320.8,
                 "mppt2_a": 3.2, "l1_v": 225.6, "l3_a": 2.7, "hz": 49.98,
                 "temp_c": 41.3, "mode": 1}, {"mppt3_v", "mppt4_a"}),
    # 47,967 W does not fit in a signed 16-bit register.
    (GW50KS_MT, {"w": -47967, "lifetime_wh": 8_556_900, "mppt3_a": 17.9,
                 "mppt4_v": 746.3, "l2_a": 80.7}, set()),
    (GW10K_MS, {"w": -5914, "lifetime_wh": 998_200, "mppt3_v": 333.7,
                "l1_a": 24.7}, {"mppt4_v", "l2_v", "l2_a", "l3_v", "l3_a"}),
    (GW8K_DT, {"w": -643, "mppt2_v": 510.8}, {"lifetime_wh", "mppt3_v"}),
    (GW5000D_NS, {"w": 0, "mode": 0, "lifetime_wh": 881_700, "temp_c": 1.4},
     {"l2_v", "mppt3_a"}),
], ids=["GW6000-DT", "GW50KS-MT", "GW10K-MS over TCP", "GW8K-DT", "GW5000D-NS"])
def test_goodwe_string_reads_the_recorded_inverters(registers, expected, absent) -> None:
    out = poll(registers)
    assert out["emits"] == 1
    for field, value in expected.items():
        assert out[field] == pytest.approx(value), field
    assert not absent & out.keys()


def test_goodwe_string_no_power_value_sends_nothing() -> None:
    values = list(GW6000_DT)
    values[27:29] = [NONE, NONE]
    assert poll(values) == {"emits": 0}


def test_goodwe_string_own_draw_at_dusk_is_no_production() -> None:
    values = list(GW6000_DT)
    values[27:29] = [NONE, 0x10000 - 3]          # -3 W
    out = lua(block(RUNTIME, values) + "driver_init({})\ndriver_poll()\nshow()")
    assert out["w"] in ("0", "0.0")


def test_goodwe_string_night_is_silent_and_morning_comes_back() -> None:
    out = lua(block(RUNTIME, GW6000_DT) + '''
driver_init({})
host._modbus_read_fail_addresses = { [30100] = "timeout", [30001] = "timeout" }
for _ = 1, 50 do driver_poll() end
print("night " .. #(host._emitted.pv or {}))
host._modbus_read_fail_addresses = {}
driver_poll()
show()''')
    assert out["night"] == "0"
    assert float(out["emits"]) == 1
    assert float(out["w"]) == -1835


def test_goodwe_string_names_itself_once() -> None:
    out = lua(block(RUNTIME, GW6000_DT)
              + block(IDENTITY, identity("56000DTS00W00001", "GW6000-DT")) + '''
driver_init({})
for _ = 1, 5 do driver_poll() end
local reads = 0
for _, c in ipairs(host._calls) do
  if c.func == "modbus_read" and c.args[1] == 30001 then reads = reads + 1 end
end
print("sn " .. tostring(host._sn))
print("model " .. tostring(host._model))
print("reads " .. reads)''')
    assert out == {"sn": "56000DTS00W00001", "model": "GW6000-DT", "reads": "1"}


def test_goodwe_string_leaves_an_absent_identity_block_alone() -> None:
    out = lua(block(RUNTIME, GW6000_DT) + '''
driver_init({})
host._modbus_read_fail_addresses = { [30001] = "modbus exception function=0x03 code=0x02" }
for _ = 1, 20 do driver_poll() end
local reads = 0
for _, c in ipairs(host._calls) do
  if c.func == "modbus_read" and c.args[1] == 30001 then reads = reads + 1 end
end
print("reads " .. reads)
show()''')
    assert out["reads"] == "3"
    assert float(out["emits"]) == 20


def fingerprint(registers: str) -> dict[str, str]:
    return lua(registers + '''
local verdict, hint = driver_fingerprint({ host = "192.0.2.1", port = 502 })
print("verdict " .. tostring(verdict))
for k, v in pairs(hint or {}) do print(k .. " " .. tostring(v)) end''')


@pytest.mark.parametrize("family", ["DTS", "DTB", "MSU", "MSC", "DSN", "KMT", "MTO", "NSU"])
def test_goodwe_string_is_recognised_by_its_serial(family: str) -> None:
    out = fingerprint(block(IDENTITY, identity(f"9010K{family}00W00001")))
    assert out["verdict"] == "true"
    assert out["make"] == "GoodWe"
    assert out["serial"] == f"9010K{family}00W00001"


@pytest.mark.parametrize("serial", ["9010KETU00W00001", "9010KEHU00W00001",
                                    "95000ESU00W00001", "", "DTS"])
def test_goodwe_string_leaves_hybrids_and_others_unknown(serial: str) -> None:
    assert fingerprint(block(IDENTITY, identity(serial))) == {"verdict": "nil"}


def test_goodwe_string_a_port_that_refuses_stays_unknown() -> None:
    assert fingerprint("") == {"verdict": "nil"}
