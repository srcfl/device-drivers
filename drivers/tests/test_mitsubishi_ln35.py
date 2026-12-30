"""mitsubishi_ln35 is a read-only CN105 Modbus TCP telemetry driver."""

from pathlib import Path
import re
import shutil
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
DRIVER = ROOT / "drivers" / "lua" / "mitsubishi_ln35.lua"


def _lua51_compiler():
    for name in ("luac5.1", "luac"):
        path = shutil.which(name)
        if not path:
            continue
        version = subprocess.run(
            [path, "-v"], text=True, capture_output=True, check=False)
        if "Lua 5.1" in version.stdout + version.stderr:
            return path
    return None


def test_mitsubishi_ln35_parses_as_lua51():
    """FTW runs drivers on gopher-lua, which only knows Lua 5.1 syntax."""
    compiler = _lua51_compiler()
    if compiler is None:
        pytest.skip("no Lua 5.1 luac on PATH")
    result = subprocess.run(
        [compiler, "-p", str(DRIVER)], text=True, capture_output=True, check=False)
    assert result.returncode == 0, result.stdout + result.stderr


def test_mitsubishi_ln35_source_is_read_only():
    source = DRIVER.read_text(encoding="utf-8")
    assert re.search(r"\bread_only\s*=\s*true\b", source)
    assert "host.modbus_write" not in source
    assert 'modbus_read' in source
    assert '"holding"' not in source


@pytest.mark.skipif(not LUA.exists(), reason="run make check to build ./lua55")
def test_mitsubishi_ln35_decodes_bridge_registers():
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_mitsubishi_ln35.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "PASS" in result.stdout
