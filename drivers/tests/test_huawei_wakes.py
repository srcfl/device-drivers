"""huawei: the inverter is read again once it answers, and no zeros.

1.x read every register but the meter power through a guard that left it
alone until restart after three misses, and read the meter last. An inverter
asleep or held by another Modbus client at start-up used up every try, and
the driver then sent PV 0 W and an empty battery (0 W, SoC 0) next to a live
meter until FTW restarted it. The harness starts the inverter asleep,
silences it mid-session, and refuses each register in turn.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_huawei_picks_the_device_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/huawei.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


NO_ZEROS = r'''
package.path = "drivers/tests/lua_harness/?.lua;" .. package.path
require("host_mock")
host.reset()
local regs = {}
for addr = 0, 65535 do regs[addr] = 100 end
host._modbus_registers.holding = regs
for _, addr in ipairs({32064, 37001, 37004, 37101, 37118}) do
    host._modbus_read_fail_addresses[addr] = "modbus exception function=0x03 code=0x02"
end
dofile("drivers/lua/huawei.lua")
driver_init({})
for _ = 1, 4 do driver_poll() end
print("PV " .. #(host._emitted.pv or {}))
print("BATTERY " .. #(host._emitted.battery or {}))
local m = host._emitted.meter[#host._emitted.meter]
print("METER_W " .. tostring(m.w))
print("L1_V " .. tostring(m.l1_v))
print("HZ " .. tostring(m.hz))
print("METRIC_HZ " .. tostring(host._metrics.grid_hz))
'''


def test_huawei_sends_no_number_it_did_not_read() -> None:
    result = subprocess.run([str(LUA), "-e", NO_ZEROS],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = dict(line.split(" ", 1) for line in result.stdout.splitlines())
    assert out["PV"] == "0", "PV sent without its input power: " + out["PV"]
    assert out["BATTERY"] == "0", (
        "battery sent without its power register; 0 W and SoC 0 read as an "
        "empty battery")
    assert out["METER_W"] == "-6553700", out
    assert out["L1_V"] == "nil", out
    assert out["HZ"] == "nil", out
    assert out["METRIC_HZ"] == "nil", out
