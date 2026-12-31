"""CTEK: a resume and an order never offer the car more than Core allowed."""
from pathlib import Path
import subprocess

import pytest

from conftest import LUAS


@pytest.mark.parametrize("lua", LUAS)
@pytest.mark.parametrize("driver", ["ctek", "ctek_v2", "ctek_hybrid"])
def test_ctek_control(driver: str, lua: str) -> None:
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [lua, "drivers/tests/lua_harness/test_ctek_control.lua", driver],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
