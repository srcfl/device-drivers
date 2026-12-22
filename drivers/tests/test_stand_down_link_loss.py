"""A stand-down lost on the link is false and goes out again on the next call."""
from pathlib import Path
import subprocess

import pytest

DRIVERS = [
    "atmoce", "sigenergy", "solinteg",
    "solaredge", "solaredge_legacy", "solaredge_pv", "sma_pv",
    "50-125k-svk", "50-125k-svk-slew", "50-125k-svk-ac-slew", "deye-svk", "konja-261-svk",
]


@pytest.mark.parametrize("driver", DRIVERS)
def test_stand_down_link_loss(driver: str) -> None:
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_stand_down_link_loss.lua", driver],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
