"""Sigenergy control: a refused write is reported, and so is a refused stand-down."""
from pathlib import Path
import subprocess


def test_sigenergy_control():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_sigenergy_control.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
