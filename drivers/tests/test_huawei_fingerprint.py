"""huawei: discovery recognises a SUN2000 by the model name it reports.

Up to 2.2.2 huawei.lua had no driver_fingerprint, so a SUN2000 that answered
FTW's scan stayed "something FTW does not know yet". Holding registers
30000-30014 hold the model name in ASCII. The hook only reads. The values
are synthetic, not a capture.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "huawei.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def ascii_regs(text: str, count: int) -> list[int]:
    padded = text.ljust(count * 2, "\0")
    return [ord(padded[i]) * 256 + ord(padded[i + 1]) for i in range(0, count * 2, 2)]


def fingerprint(registers: dict[int, list[int]]) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {{{', '.join(map(str, values))}}}"
        for addr, values in registers.items())
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{setup}
dofile("{DRIVER}")
local verdict, hint = driver_fingerprint({{host = "192.168.1.50", port = 6607, protocol = "modbus"}})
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


def test_huawei_sun2000_is_recognised_with_its_model() -> None:
    out = fingerprint({30000: ascii_regs("SUN2000-10KTL-M1", 15)})
    assert out["verdict"] == "true"
    assert out["make"] == "Huawei"
    assert out["model"] == "SUN2000-10KTL-M1"
    assert not any(k == "wrote" for k in out)


def test_huawei_another_model_name_stays_unknown() -> None:
    out = fingerprint({30000: ascii_regs("SH10RT", 15)})
    assert out["verdict"] == "nil"


def test_huawei_a_port_that_refuses_stays_unknown() -> None:
    out = fingerprint({})
    assert out["verdict"] == "nil"
