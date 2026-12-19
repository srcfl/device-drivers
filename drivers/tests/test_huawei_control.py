"""Huawei LUNA2000 battery control: charge, discharge, held 0 W, release.

Registers from Huawei's "Solar Inverter Modbus Interface Definitions",
table 3-2: 47075/47077 maximum charge/discharge power (U32 W), 47083
forcible period (minutes), 47100 forcible command (0 stop, 1 charge,
2 discharge), 47246 duration mode, 47247/47249 forcible power (U32 W).

A 0 W command must not write only stop-forcible-mode: that returns the
inverter to self-consumption. The hold writes both ceilings to 0 W after
stopping any forcible run. Default mode and release restore the ceilings
saved before the hold. Values here are synthetic, not a hardware capture.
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

# Rated 5 kW both ways, owner ceilings 5 kW, battery idle at 50 %.
SITE = {
    32064: [0, 0],
    37001: [0, 0],
    37004: 500,
    37007: [0, 5000, 0, 5000],
    37113: [0, 0],
    47075: [0, 5000],
    47077: [0, 5000],
    47100: 0,
    47247: [0, 0],
    47249: [0, 0],
}


def run(body: str, registers: dict | None = None, fail_writes: bool = False) -> dict[str, str]:
    regs = SITE if registers is None else registers
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = "
        + ("{" + ", ".join(str(v) for v in val) + "}"
           if isinstance(val, list) else str(val))
        for addr, val in regs.items())
    refuse = 'host._modbus_write_error = "modbus exception function=0x06 code=0x02"' if fail_writes else ""
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{setup}
dofile("{DRIVER}")
driver_init({{}})
driver_poll()
{refuse}
{body}
local function u32(addr)
    local hi = host._modbus_registers.holding[addr]
    local lo = host._modbus_registers.holding[addr + 1]
    if type(hi) == "table" then return hi[1] * 65536 + (hi[2] or 0) end
    return (hi or 0) * 65536 + (lo or 0)
end
print("MAX_CHARGE " .. tostring(u32(47075)))
print("MAX_DISCHARGE " .. tostring(u32(47077)))
print("FORCIBLE " .. tostring(host._modbus_registers.holding[47100]))
print("FORCE_CHARGE " .. tostring(u32(47247)))
print("FORCE_DISCHARGE " .. tostring(u32(47249)))
print("PERIOD " .. tostring(host._modbus_registers.holding[47083]))
print("KIND " .. tostring(host._modbus_registers.holding[47246]))
print("WRITES " .. tostring(host._modbus_write_attempts))
print("READ_ONLY " .. tostring(DRIVER.read_only))
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = {}
    for line in result.stdout.strip().splitlines():
        if " " in line:
            key, value = line.split(" ", 1)
            out[key] = value
    return out


def test_huawei_is_a_control_driver() -> None:
    out = run('print("VERSION " .. DRIVER.version)')
    assert out["READ_ONLY"] == "nil"


def test_huawei_charge_writes_forcible_charge() -> None:
    out = run('''
local ok = driver_command("battery", 1500, {})
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["FORCIBLE"] == "1"
    assert out["FORCE_CHARGE"] == "1500"
    assert out["PERIOD"] == "1440"
    assert out["KIND"] == "0"
    assert out["MAX_CHARGE"] == "5000"
    assert out["MAX_DISCHARGE"] == "5000"


def test_huawei_discharge_writes_forcible_discharge() -> None:
    out = run('''
local ok = driver_command("battery", -2000, {})
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["FORCIBLE"] == "2"
    assert out["FORCE_DISCHARGE"] == "2000"
    assert out["MAX_CHARGE"] == "5000"


def test_huawei_zero_watts_holds_and_does_not_release() -> None:
    out = run('''
local ok = driver_command("battery", 0, {})
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["FORCIBLE"] == "0"
    assert out["MAX_CHARGE"] == "0"
    assert out["MAX_DISCHARGE"] == "0"


def test_huawei_charge_never_exceeds_core_or_rating() -> None:
    out = run('''
local ok = driver_command("battery", 9000, {})
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["FORCE_CHARGE"] == "5000"


def test_huawei_default_mode_restores_ceilings_after_hold() -> None:
    out = run('''
assert(driver_command("battery", 0, {}))
local ok = driver_default_mode()
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["FORCIBLE"] == "0"
    assert out["MAX_CHARGE"] == "5000"
    assert out["MAX_DISCHARGE"] == "5000"


def test_huawei_release_restores_ceilings_after_hold() -> None:
    out = run('''
assert(driver_command("battery", 0, {}))
local ok = driver_release()
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["MAX_CHARGE"] == "5000"
    assert out["MAX_DISCHARGE"] == "5000"


def test_huawei_charge_after_hold_restores_ceilings_first() -> None:
    out = run('''
assert(driver_command("battery", 0, {}))
local ok = driver_command("battery", 1200, {})
print("OK " .. tostring(ok))
''')
    assert out["OK"] == "true"
    assert out["FORCIBLE"] == "1"
    assert out["FORCE_CHARGE"] == "1200"
    assert out["MAX_CHARGE"] == "5000"
    assert out["MAX_DISCHARGE"] == "5000"


def test_huawei_refused_command_returns_false() -> None:
    out = run('''
local ok = driver_command("battery", 1500, {})
print("OK " .. tostring(ok))
''', fail_writes=True)
    assert out["OK"] == "false"


def test_huawei_no_battery_refuses_command() -> None:
    regs = dict(SITE)
    regs[37007] = [0, 0, 0, 0]
    out = run('''
local ok = driver_command("battery", 1500, {})
print("OK " .. tostring(ok))
''', registers=regs)
    assert out["OK"] == "false"
    assert out["FORCIBLE"] == "0"
    assert out["WRITES"] == "0"


def test_huawei_default_mode_settles_when_writes_are_refused() -> None:
    out = run('''
local writes = {}
for i = 1, 8 do
    local before = host._modbus_write_attempts
    local ok = driver_default_mode()
    writes[#writes + 1] = host._modbus_write_attempts - before
    print("RET" .. i .. " " .. tostring(ok))
end
print("LAST " .. tostring(writes[#writes]))
''', fail_writes=True)
    assert out["LAST"] == "0"
    assert out["RET8"] == "true"


def test_huawei_commanded_default_mode_retries_are_bounded() -> None:
    script_body = '''
assert(driver_command("battery", 0, {}) ~= false)
host._modbus_write_error = "modbus exception function=0x06 code=0x02"
local writes = {}
for i = 1, 4 do
    local before = host._modbus_write_attempts
    local ok = driver_default_mode()
    writes[#writes + 1] = host._modbus_write_attempts - before
    print("RET" .. i .. " " .. tostring(ok))
end
print("W1 " .. writes[1])
print("W2 " .. writes[2])
print("W4 " .. writes[4])
'''
    out = run(script_body)
    assert out["RET1"] == "false"
    assert int(out["W1"]) > 0
    assert out["W2"] == "0"
    assert out["RET2"] == "false"
    assert out["W4"] == "0"
