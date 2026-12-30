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


def _meter(registers: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
local regs = {{}}
for addr = 0, 65535 do regs[addr] = 0 end
{registers}
host._modbus_registers.holding = regs
dofile("{ROOT}/drivers/lua/abb_meter.lua")
driver_init({{}})
driver_poll()
print("EMITS " .. #(host._emitted.meter or {{}}))
for k, v in pairs((host._emitted.meter or {{}})[1] or {{}}) do print(k .. " " .. tostring(v)) end
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1) for line in result.stdout.strip().splitlines())


def test_abb_meter_counters_read_all_four_registers() -> None:
    out = _meter('''
regs[23316] = {0, 1000}
regs[20480] = {0x0000, 0x0000, 0x0001, 0x86A0}  -- 1000.00 kWh
regs[20484] = {0x0000, 0x0000, 0x0000, 0x2710}  --  100.00 kWh
''')
    assert float(out["total_import_Wh"]) == 1_000_000, out
    assert float(out["total_export_Wh"]) == 100_000, out


def test_abb_meter_leaves_out_what_the_meter_does_not_have() -> None:
    """ABB's B23/B24 manual, "Unused registers": a missing quantity reads FFFF
    in every register, or 7FFFFFFF when it is signed."""
    out = _meter('''
regs[23316] = {0, 50000}                                         -- 500 W
regs[23308] = {0, 217, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF}           -- L1 2.17 A
regs[23296] = {0, 2301, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF}          -- L1 230.1 V
regs[23318] = {0, 50000, 0x7FFF, 0xFFFF, 0x7FFF, 0xFFFF}
regs[23340] = 0xFFFF
regs[20480] = {0, 0, 1, 0x86A0}
regs[20484] = {0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF}
''')
    assert float(out["W"]) == pytest.approx(500), out
    assert float(out["L1_A"]) == pytest.approx(2.17), out
    assert float(out["total_import_Wh"]) == 1_000_000, out
    for field in ("L2_V", "L3_V", "L2_A", "L3_A", "L2_W", "L3_W", "Hz", "total_export_Wh"):
        assert field not in out, f"{field} read {out[field]}"


def test_abb_meter_without_total_power_sends_nothing() -> None:
    assert _meter("regs[23316] = {0x7FFF, 0xFFFF}")["EMITS"] == "0"
