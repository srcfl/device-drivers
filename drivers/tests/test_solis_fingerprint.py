"""solis: discovery recognises a Solis hybrid on its Modbus port.

Up to 2.2.2 solis.lua had no driver_fingerprint, so FTW's scan saw port 502
open on a Solis hybrid and still called it "something FTW does not know
yet" (Viktor, 18 December 2026). The hook reads the serial (33004) and the
battery block (33133-33139), only reads, and claims the device only when
both look like a Solis hybrid with a pack. The values are synthetic, not a
capture.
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


def serial(text: str) -> list[int]:
    padded = text.ljust(32, "\0")
    return [ord(padded[i]) * 256 + ord(padded[i + 1]) for i in range(0, 32, 2)]


def battery(volts_tenths: int, soc: int) -> list[int]:
    return [volts_tenths, 200, 1, 0, 0, 0, soc]   # 33133-33139


def fingerprint(registers: dict[int, list[int]]) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {{{', '.join(map(str, values))}}}"
        for addr, values in registers.items())
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{setup}
dofile("{DRIVER}")
local verdict, hint = driver_fingerprint({{host = "192.168.68.120", port = 502, protocol = "modbus"}})
print("verdict " .. tostring(verdict))
if hint then
  for k, v in pairs(hint) do print(k .. " " .. tostring(v)) end
end
for _, c in ipairs(host._calls) do
  if c.func:find("write") then print("wrote " .. tostring(c.args[1])) end
end
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_solis_hybrid_with_a_pack_is_recognised() -> None:
    out = fingerprint({33004: serial("1031A12345678901"),
                       33133: battery(512, 60)})
    assert out["verdict"] == "true"
    assert out["make"] == "Ginlong Solis"
    assert out["serial"] == "1031A12345678901"
    assert not any(k == "wrote" for k in out)


def test_solis_reads_an_empty_pack_by_its_voltage() -> None:
    out = fingerprint({33004: serial("1031A12345678901"),
                       33133: battery(4800, 0)})
    assert out["verdict"] == "true"


def test_solis_without_a_pack_signature_stays_unknown() -> None:
    out = fingerprint({33004: serial("1031A12345678901"),
                       33133: battery(0, 0)})
    assert out["verdict"] == "nil"


def test_solis_text_that_is_not_a_serial_stays_unknown() -> None:
    out = fingerprint({33004: serial("model: X1-5K"),
                       33133: battery(512, 60)})
    assert out["verdict"] == "nil"


def test_solis_a_port_that_refuses_stays_unknown() -> None:
    out = fingerprint({})
    assert out["verdict"] == "nil"
