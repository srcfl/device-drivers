"""sma, sma_pv: the inverter is read again once it answers, without a restart.

Up to sma 2.2.1 and sma_pv 1.1.2 every read went through a guard that left a
register alone until restart after three misses. An inverter asleep or held
by another Modbus client at start-up used up every try, and the driver then
sent nothing until FTW restarted it. sma_pv also settled on its first poll
whether a meter is paired and which lifetime register to read, so the same
start left it without a meter for the whole run. A register that did not
answer was sent as zero.

Now a miss counts only in a poll where another read answered, and a register
given up is asked again every five minutes. sma_pv decides the meter and the
lifetime register on every poll from what the inverter answers. A field whose
register did not answer is left out; PV, battery and meter go out only when
their power answered. The serial is read last.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"


def u32(value: int) -> list[int]:
    value &= 0xFFFFFFFF
    return [value >> 16, value & 0xFFFF]


SITE: dict[int, int] = {}
for addr, words in {
    30775: u32(3000),          # PV 3000 W
    30769: u32(8500),          # MPPT1 8.5 A
    30771: u32(60000),         # MPPT1 600 V
    30513: [0, 0, 0, 12345],   # lifetime 12345 Wh (U64)
    30529: u32(999),           # lifetime on older firmware (U32)
    30843: u32(-10000),        # battery -10 A
    30845: u32(60),            # SoC 60 %
    30851: u32(40000),         # 400 V
    30885: u32(-1500),         # meter exporting 1500 W
    30887: u32(-500) * 3,      # per phase
    30901: u32(5000),          # 50.00 Hz
}.items():
    for i, word in enumerate(words):
        SITE[addr + i] = word


def run(driver: str, body: str, registers: dict[int, int] | None = None) -> dict[str, str]:
    regs = SITE | (registers or {})
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {value}"
        for addr, value in regs.items())
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
{setup}
dofile("{ROOT / "drivers" / "lua" / driver}.lua")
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
local function reads(addr)
  local n = 0
  for _, c in ipairs(host._calls) do
    if c.func == "modbus_read" and c.args[1] == addr then n = n + 1 end
  end
  return n
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


@pytest.mark.parametrize("driver", ["sma", "sma_pv"])
def test_sma_picks_the_inverter_up_again(driver: str) -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         f"drivers/lua/{driver}.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_sma_pv_finds_the_meter_after_a_silent_start() -> None:
    out = run("sma_pv", '''
host._modbus_read_error = "modbus transport failure: i/o timeout"
driver_init({})
poll(3)
host._modbus_read_error = nil
poll(1)
report("p")
''')
    assert out["p.meter.count"] == "1"
    assert float(out["p.meter.w"]) == -1500
    assert float(out["p.pv.lifetime_wh"]) == 12345


def grid(bought: list[int], sold: list[int]) -> dict[int, int]:
    """Newer inverters: 30885 says nothing, 30865 and 30867 do."""
    words = {30885: [0xFFFF] * 8, 30865: bought + sold}
    return {addr + i: w for addr, ws in words.items() for i, w in enumerate(ws)}


NAN = [0x8000, 0]


@pytest.mark.parametrize("driver", ["sma", "sma_pv"])
def test_sma_without_a_meter_sends_none(driver: str) -> None:
    out = run(driver, 'driver_init({}) poll(2) report("p")', grid(NAN, NAN))
    assert out["p.meter.count"] == "0"
    assert out["p.pv.count"] == "2"


@pytest.mark.parametrize("driver", ["sma", "sma_pv"])
@pytest.mark.parametrize("bought, sold, want", [(783, 0, 783), (0, 2400, -2400)])
def test_sma_reads_the_meter_where_newer_inverters_keep_it(
        driver: str, bought: int, sold: int, want: int) -> None:
    """A Sunny Tripower Smart Energy read -1 W while its home bought 783 W."""
    out = run(driver, 'driver_init({}) poll(1) report("p")',
              grid(u32(bought), u32(sold)) | dict(zip(range(30581, 30585), u32(1000) + u32(500))))
    assert float(out["p.meter.w"]) == want
    assert float(out["p.meter.import_wh"]) == 1000
    assert float(out["p.meter.export_wh"]) == 500
    assert "p.meter.l1_w" not in out


def test_sma_pv_older_firmware_reads_lifetime_from_30529() -> None:
    # 30513 refused: no lifetime until it has missed three times, then the
    # U32 at 30529; 30513 is asked again five minutes later.
    out = run("sma_pv", f'''
host._modbus_read_fail_addresses[30513] = "{REFUSAL}"
driver_init({{}})
poll(3)
report("early")
poll(1)
report("late")
local before = reads(30513)
poll(60)
print("retried " .. (reads(30513) - before))
''')
    assert "early.pv.lifetime_wh" not in out
    assert float(out["late.pv.lifetime_wh"]) == 999
    assert out["retried"] == "1"


def test_sma_pv_nan_lifetime_falls_back_to_30529() -> None:
    out = run("sma_pv", 'driver_init({}) poll(1) report("p")',
              {30513: 0xFFFF, 30514: 0xFFFF, 30515: 0xFFFF, 30516: 0xFFFF})
    assert float(out["p.pv.lifetime_wh"]) == 999


@pytest.mark.parametrize("failed, kind", [(30775, "pv"), (30843, "battery"),
                                           (30851, "battery"), (30885, "meter")])
def test_sma_stream_left_out_when_its_power_does_not_answer(failed: int,
                                                            kind: str) -> None:
    out = run("sma", f'''
host._modbus_read_fail_addresses[{failed}] = "{REFUSAL}"
driver_init({{}})
poll(1)
report("p")
''')
    assert out[f"p.{kind}.count"] == "0"
    for other in {"pv", "battery", "meter"} - {kind}:
        assert out[f"p.{other}.count"] == "1"


@pytest.mark.parametrize("driver", ["sma", "sma_pv"])
def test_sma_fields_that_do_not_answer_are_left_out(driver: str) -> None:
    fail = (30769, 30771, 30513, 30529, 31085, 30887, 30901, 30903, 30909,
            30581, 30583, 30845)
    marks = "\n".join(
        f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"' for a in fail)
    out = run(driver, f'''
driver_init({{}})
{marks}
poll(1)
report("p")
''')
    for key in ("pv.mppt1_a", "pv.mppt1_v", "pv.lifetime_wh", "pv.rated_w",
                "meter.l1_w", "meter.hz", "meter.l1_v", "meter.l1_a",
                "meter.import_wh", "meter.export_wh", "battery.soc",
                "metric.pv_mppt1_a", "metric.grid_hz", "metric.meter_l1_w",
                "metric.meter_l1_v"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == -3000
    assert float(out["p.meter.w"]) == -1500
