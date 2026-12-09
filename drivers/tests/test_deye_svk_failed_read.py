"""A failed Modbus read does not raise in deye-svk.

host.modbus_read returns (nil, err) on a failed read. detect_hv and
read_rated_w indexed the nil table, so a rated-power register that did not
answer raised inside driver_poll on every poll.
"""

from pathlib import Path
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_failed_reads_do_not_raise() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_deye_svk_failed_read.lua",
         "drivers/lua/deye-svk.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
