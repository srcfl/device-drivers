"""The P1 drivers emit only what a frame carries, and read the frames they get."""
from pathlib import Path
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.mark.parametrize("scenario", [
    "short-list", "no-counters", "dsmr", "binary-not-dsmr", "gcm", "wrong-key",
    "flag-byte-in-data",
])
def test_p1_frames(scenario):
    result = subprocess.run(
        [str(ROOT / "lua55"), "drivers/tests/lua_harness/test_p1_frames.lua", scenario],
        cwd=ROOT, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
