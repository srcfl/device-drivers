"""SVK drivers keep retrying a refused safe revert, at most once a minute."""
from pathlib import Path
import subprocess

import pytest

SVK = ["50-125k-svk", "50-125k-svk-slew", "50-125k-svk-ac-slew", "deye-svk", "konja-261-svk"]


@pytest.mark.parametrize("driver", SVK)
def test_svk_default_mode_retries(driver: str) -> None:
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_svk_default_mode_retries.lua", driver],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
