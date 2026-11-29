"""Grid state on the inverter stream (docs/WRITING-A-DRIVER.md, "Grid state").

A driver reports `grid_state` only from a vendor status it read in this
poll, and leaves it out otherwise. The FoxESS decode is tested beside the
rest of its capture in test_foxess_h3_smart.py.
"""

from pathlib import Path
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_konja_grid_state_from_pcs_state() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_grid_state_konja.lua",
         "drivers/lua/konja-261-svk.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
