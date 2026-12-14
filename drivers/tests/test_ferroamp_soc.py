"""Ferroamp sends SoC in percent; a pack under 1 % must not read as nearly full."""
from pathlib import Path
import subprocess


def test_ferroamp_soc():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_ferroamp_soc.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
