"""Ferroamp caps at the EnergyHub's limit, scales by measured delivery and reports each ESO."""
from pathlib import Path
import subprocess


def test_ferroamp_delivery():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_ferroamp_delivery.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
