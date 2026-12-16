"""heishamon: commands/ topic, no-op skip, and EEPROM write rate-limit."""

from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[2]


def test_heishamon_write_protection():
    result = subprocess.run(
        [str(ROOT / "lua55"), "drivers/tests/lua_harness/test_heishamon_write_protection.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
