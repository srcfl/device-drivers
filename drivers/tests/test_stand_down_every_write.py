"""A refused write in a stand-down does not keep the others from going out."""
from pathlib import Path
import subprocess

import pytest

# Every driver here hands its device back with more than one write. konja writes
# one setpoint and leaves external control on, on purpose.
DRIVERS = ["atmoce", "sigenergy", "50-125k-svk", "50-125k-svk-slew", "50-125k-svk-ac-slew", "deye-svk"]


@pytest.mark.parametrize("driver", DRIVERS)
def test_stand_down_tries_every_write(driver: str) -> None:
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_stand_down_every_write.lua", driver],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
