"""saj: the inverter is read again once it answers, without a restart.

1.3.0 read the identity block and the BMS block on every poll, including
polls where the inverter answered nothing, and gave each three tries for
the life of the process. An inverter asleep or held by another Modbus client
at start-up used them up: the serial number never reached Core and the
battery was never reported. The harness starts the inverter asleep, silences
it mid-session, and refuses each register in turn.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_saj_picks_the_device_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/saj.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
