"""No driver changes its DRIVER table after declaring it.

FTW reads DRIVER from the file, so a change at run time has no effect there,
and Core's driver lab refuses a draft that makes one.
"""

from pathlib import Path
import re


LUA = Path(__file__).resolve().parents[1] / "lua"
WRITE = re.compile(r"^[^\n-]*\bDRIVER\s*[.\[][^=\n]*(?<![=~<>])=(?!=)", re.MULTILINE)


def test_the_pattern_finds_a_write():
    assert WRITE.search("    DRIVER.controls = {}")
    assert WRITE.search('DRIVER["version"] = "1"')
    assert not WRITE.search("if DRIVER.version == want then")
    assert not WRITE.search("-- DRIVER.controls = {}")


def test_no_driver_changes_its_declaration():
    paths = sorted(LUA.glob("*.lua"))
    assert paths
    writes = [
        f"{path.name}: {match.group(0).strip()}"
        for path in paths
        for match in WRITE.finditer(path.read_text(encoding="utf-8"))
    ]
    assert writes == []
