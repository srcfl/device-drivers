"""fronius: the inverter is read again once it answers, without a restart.

Up to 2.3.1 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. The same start marked model 160 absent, so on a GEN24 with
a battery the driver never found the battery and took PV from model 113's DC
power, which may include the battery input.

Since 2.3.2 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. The serial is read
last, once the inverter has answered in that poll. The harness starts the
inverter silent, silences it mid-session, and refuses each register in turn,
once with every register at 100 and once on a GEN24 storage map.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from test_fronius_storage_map import site, text

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

SERIAL = 40052


def harness(*fixture: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/fronius.lua", *fixture],
        capture_output=True, text=True, cwd=ROOT)


def test_fronius_picks_the_inverter_up_again() -> None:
    result = harness()
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_fronius_finds_the_battery_after_a_silent_start(tmp_path: Path) -> None:
    regs = site(trackers=2, storage=True, cha=(500, 4000, 2000),
                tracker_w=[1500, 700], soc_raw=6000)
    for i, word in enumerate(text("28136344") + [0] * 8):
        regs[SERIAL + i] = word
    fixture = tmp_path / "gen24_storage.lua"
    fixture.write_text(
        "host._modbus_registers.holding = {\n"
        + "".join(f"  [{addr}] = {value},\n" for addr, value in regs.items())
        + "}\nhost._modbus_registers.input = {}\n")
    result = harness(str(fixture))
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
