"""wiser_room decodes one room of what a Wiser Hub R gen 2 returned."""

from pathlib import Path
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_wiser_room_decodes_hub_domain():
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wiser_room.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "PASS" in result.stdout


def test_wiser_room_override_is_set_and_dropped():
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wiser_room_control.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "PASS" in result.stdout
