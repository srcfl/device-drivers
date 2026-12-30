"""SMA PV: a refused release of a curtailment is reported until it holds."""
from pathlib import Path
import subprocess


def test_sma_pv_release():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_sma_pv_release.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
