"""Ferroamp sends one command at a time, and a stop never waits for its turn."""
from pathlib import Path
import subprocess


def test_ferroamp_one_command():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_ferroamp_one_command.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
