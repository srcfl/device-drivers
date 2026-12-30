"""Replay redacted gateway responses with FTW's 64-bit millisecond clock."""

from pathlib import Path
import subprocess


def test_tesla_ble_esp32():
    root = Path(__file__).resolve().parents[2]
    subprocess.run(
        [str(root / "lua55-64"), "drivers/tests/lua_harness/test_tesla_ble_esp32.lua"],
        cwd=root, check=True,
    )
