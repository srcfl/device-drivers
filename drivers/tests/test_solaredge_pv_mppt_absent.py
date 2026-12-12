"""solaredge_pv: an MPPT register that does not answer gives no reading.

MPPT current and voltage live in SolarEdge's own block past Model 103, and
many inverters lack it. Up to 1.2.3 a missing register or scale factor was
sent as 0 V and 0 A, and once given up it was never asked again. The harness
refuses the block, its scale factors and one string, then lets it answer.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_solaredge_pv_reports_no_mppt_it_did_not_read() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_solaredge_pv_mppt_absent.lua",
         "drivers/lua/solaredge_pv.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
