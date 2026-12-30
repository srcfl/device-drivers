"""solis: letting go of the battery really lets go.

Forced charge and discharge sit in 43135, apart from the operating mode in
43110. Up to 2.3.0 standing down wrote only 43110, so an inverter told to
discharge went on discharging after FTW had stopped. It also wrote
self-consumption at every start, over a backup mode the owner had chosen.

The registers follow homeassistant-solax-modbus (plugin_solis.py: 43135
"Battery control override", 0 off, 1 force charge, 2 force discharge). The
values are synthetic, and no Solis has run this.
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

BITS, OVERRIDE = 43110, 43135
FORCED, SELF_USE, BACKUP = 96, 33, 51


def run(body: str, bits: int = SELF_USE, override: int = 0) -> dict[str, str]:
    """A simulated inverter: what is written to a register is read back."""
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
local h = host._modbus_registers.holding
h[{BITS}] = {{{bits}}}; h[{OVERRIDE}] = {{{override}}}
local write = host.modbus_write
local writes = {{}}
local refuse = nil
host.modbus_write = function(addr, value)
  if addr == refuse then return "modbus exception function=0x06 code=0x04" end
  writes[#writes + 1] = addr .. "=" .. value
  local err = write(addr, value)
  h[addr] = {{value}}
  return err
end
dofile("{DRIVER}")
driver_init({{}})
local function show(tag)
  print(tag .. ".bits " .. h[{BITS}][1])
  print(tag .. ".override " .. h[{OVERRIDE}][1])
  print(tag .. ".writes " .. table.concat(writes, " "))
  writes = {{}}
end
{body}
'''
    result = subprocess.run([str(LUA), "-"], input=script,
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict((line + " ").split(" ", 1)
                for line in result.stdout.splitlines())


@pytest.mark.parametrize("watts, override", [(3000, 1), (-5000, 2)])
@pytest.mark.parametrize("stop", ["driver_default_mode()", "driver_command('deinit')"])
def test_solis_standing_down_ends_a_forced_order(watts, override, stop) -> None:
    out = run(f'''
assert(driver_command("battery", {watts}))
show("order")
assert({stop} == true)
show("stop")''')
    assert (int(out["order.bits"]), int(out["order.override"])) == (FORCED, override)
    assert (int(out["stop.bits"]), int(out["stop.override"])) == (SELF_USE, 0)
    # The override first: until it is off the battery still follows FTW.
    assert out["stop.writes"].split() == [f"{OVERRIDE}=0", f"{BITS}={SELF_USE}"]


def test_solis_the_owners_mode_comes_back() -> None:
    out = run('''
assert(driver_command("battery", 3000))
assert(driver_default_mode())
show("stop")
assert(driver_command("battery", -1000))
driver_cleanup()
show("cleanup")''', bits=BACKUP)
    for tag in ("stop", "cleanup"):
        assert (int(out[f"{tag}.bits"]), int(out[f"{tag}.override"])) == (BACKUP, 0)


def test_solis_a_start_leaves_the_owners_inverter_alone() -> None:
    out = run('assert(driver_default_mode())\nshow("start")', bits=BACKUP)
    assert out["start.writes"].strip() == ""


def test_solis_a_start_ends_what_an_earlier_run_left() -> None:
    out = run('assert(driver_default_mode())\nshow("start")', bits=FORCED, override=2)
    assert (int(out["start.bits"]), int(out["start.override"])) == (SELF_USE, 0)


def test_solis_unreadable_mode_registers_are_written_all_the_same() -> None:
    out = run(f'''
host._modbus_read_fail_addresses[{BITS}] = "timeout"
host._modbus_read_fail_addresses[{OVERRIDE}] = "timeout"
assert(driver_default_mode())
show("stop")''', bits=FORCED, override=2)
    assert (int(out["stop.bits"]), int(out["stop.override"])) == (SELF_USE, 0)


@pytest.mark.parametrize("refused", [BITS, OVERRIDE])
def test_solis_a_refused_stop_is_reported(refused: int) -> None:
    out = run(f'''
assert(driver_command("battery", -5000))
refuse = {refused}
print("refused " .. tostring(driver_default_mode()))
refuse = nil
print("again " .. tostring(driver_default_mode()))
show("stop")''')
    assert (out["refused"].strip(), out["again"].strip()) == ("false", "true")
    assert (int(out["stop.bits"]), int(out["stop.override"])) == (SELF_USE, 0)


@pytest.mark.parametrize("raw", [2000, -2000])
@pytest.mark.parametrize("direction, watts", [(0, 2000), (1, -2000)])
def test_solis_battery_direction_comes_from_33135(raw, direction, watts) -> None:
    # Some firmware signs 33149 as well; the sign must not turn twice.
    hi, lo = divmod(raw & 0xFFFFFFFF, 65536)
    out = run(f'''
local i = host._modbus_registers.input
i[33133] = {{520, 380, {direction}, 0, 0, 0, 60}}
i[33135] = {{{direction}}}
i[33149] = {{{hi}, {lo}}}
driver_poll()
local b = host._emitted.battery
print("w " .. tostring(b[#b].w or b[#b].W))''')
    assert float(out["w"]) == watts
