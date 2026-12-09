"""SolarEdge: the serial number reaches Core once the inverter gives it.

The serial was read before the Model 103 block and, after three misses,
never again until restart. An inverter asleep or held by another Modbus
client at start-up therefore stayed known only by its address, and Core's
forecast identity check, which matches the serial in its saved receipt,
stayed pending. The harness script polls the driver through both cases.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

DRIVERS = ["solaredge_pv", "solaredge_legacy"]


@pytest.mark.parametrize("driver", DRIVERS, ids=DRIVERS)
def test_serial_reported_after_inverter_answers(driver: str) -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_solaredge_serial_retry.lua",
         f"drivers/lua/{driver}.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout
