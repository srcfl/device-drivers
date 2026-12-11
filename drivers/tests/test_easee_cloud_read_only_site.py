"""FTW must not stop an Easee charger it has not steered."""
from pathlib import Path
import subprocess


def test_easee_cloud_leaves_an_unsteered_charger_alone():
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_easee_cloud_read_only_site.lua"],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
