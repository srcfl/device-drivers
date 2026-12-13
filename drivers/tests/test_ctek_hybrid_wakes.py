"""ctek_hybrid: the charger is read again once it answers, without a restart.

Up to this release the telemetry block, the control block and the serial
went through the same give-up-after-three-misses guard. A charger that was
off or held by another Modbus client at start-up used up every try, and the
driver then sent 0 W, 0 A and 0 V until FTW restarted it. The harness starts
the charger silent, silences it mid-session, and refuses each register in
turn.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_ctek_hybrid_picks_the_device_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/ctek_hybrid.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
