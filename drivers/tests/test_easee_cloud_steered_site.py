"""FTW must stand down an Easee charger that a loadpoint uses, also at start."""
from pathlib import Path
import subprocess


def test_easee_cloud_stands_down_a_steered_charger_at_start():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_easee_cloud_steered_site.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
