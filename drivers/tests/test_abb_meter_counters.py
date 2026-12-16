"""ABB energy counters are U64 in 0.01 kWh, high word first.

A home meter's count fits in the low 32 bits, so the high two registers stay
0. The driver read only those, and sent every counter as 0 Wh.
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


def test_abb_meter_counters_read_all_four_registers() -> None:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
local regs = {{}}
for addr = 0, 65535 do regs[addr] = 0 end
regs[23316] = {{0, 1000}}
regs[20480] = {{0x0000, 0x0000, 0x0001, 0x86A0}}  -- 1000.00 kWh
regs[20484] = {{0x0000, 0x0000, 0x0000, 0x2710}}  --  100.00 kWh
host._modbus_registers.holding = regs
dofile("{ROOT}/drivers/lua/abb_meter.lua")
driver_init({{}})
driver_poll()
local m = host._emitted.meter[1]
print("IMPORT " .. tostring(m.total_import_Wh))
print("EXPORT " .. tostring(m.total_export_Wh))
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = dict(line.split(" ", 1) for line in result.stdout.strip().splitlines())
    assert float(out["IMPORT"]) == 1_000_000, out
    assert float(out["EXPORT"]) == 100_000, out
