"""SolarEdge: a refused release of a curtailment is reported until it holds."""
from pathlib import Path
import subprocess

import pytest


@pytest.mark.parametrize("driver", ["solaredge", "solaredge_legacy", "solaredge_pv"])
def test_solaredge_release(driver: str) -> None:
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_solaredge_release.lua", driver],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
