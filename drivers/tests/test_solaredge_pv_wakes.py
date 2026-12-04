"""solaredge_pv: the inverter is read again once it answers, without a restart.

Up to 1.2.3 the MPPT registers (40123, 40140, 40160) were left alone until
restart after three misses. The harness starts the inverter asleep,
silences it mid-session, and refuses each register in turn; every one must
be asked again within five minutes.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_solaredge_pv_picks_the_device_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/solaredge_pv.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
