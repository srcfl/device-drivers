"""Sungrow: the serial number reaches Core once the inverter gives it.

The serial was read first in a poll, with three tries for the life of the
process. An inverter asleep or held by another Modbus client at start-up used
them up while answering nothing, so it stayed known only by its address and
Core's forecast identity check stayed pending. Device-type detection gave up
the same way. The harness script polls the driver through both cases.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_sungrow_serial_reported_after_inverter_answers() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_sungrow_serial_retry.lua",
         "drivers/lua/sungrow.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
