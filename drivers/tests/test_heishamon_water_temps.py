"""heishamon reports the hot water and zone 1 water temperatures."""

from pathlib import Path
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"


@pytest.mark.skipif(not LUA.exists(), reason="run make check to build ./lua55")
def test_heishamon_water_temps():
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_heishamon_water_temps.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "PASS" in result.stdout
