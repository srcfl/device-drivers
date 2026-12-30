"""unit_ids: the Modbus Unit IDs a look for devices asks a driver on.

FTW's look at the network asked a Modbus driver on one Unit ID, the one it is
set up with (connection_defaults.unit_id). An SMA is on 3 from the factory,
and one that an installer moved to 1 was not recognised. A driver may now
name the Unit IDs its device may answer on in its DRIVER table. FTW asks it
on each and sets the device up on the one where it answered. A driver that
names none is asked where it is set up, or on 1.

Core reads the list from two places: the DRIVER table of a bundled copy, and
the generated header of a signed copy, which carries no connection_defaults.
It reads both with one pattern (go/internal/drivers/catalog.go, pickInts),
anchored at the start of a line. These tests hold the list to what that
pattern reads, and check that the signed header carries it.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

from ftw_repository import _load_channel  # noqa: E402
from manifest_parser import DISCOVERY_UNIT_IDS_AT_MOST, discovery_unit_ids  # noqa: E402
from validate_manifest import validate_manifest  # noqa: E402

LUA_DIR = ROOT / "drivers" / "lua"
DRIVERS = sorted(p.stem for p in (ROOT / "manifests").glob("*.yaml"))

# Core's own patterns, copied from go/internal/drivers/catalog.go.
CORE_BLOCK = re.compile(r"^[ \t]*DRIVER\s*=\s*\{(.*?)\n\}", re.M | re.S)
CORE_ALIAS = re.compile(r"^\s*DRIVER\s*=\s*([A-Za-z_][A-Za-z0-9_]*)\s*$", re.M)
CORE_PICK = re.compile(r"^\s*unit_ids\s*=\s*\{([^}]*)\}", re.M)

# An SMA answers on Unit ID 3 from the factory, and on 1 where it was set to
# that. A Victron GX device's system service is Unit ID 100; it names its one
# Unit ID so that a signed copy, whose header has no connection_defaults, is
# asked there too. Losing one is a regression.
NAMED = {
    "sma": [1, 3],
    "sma_pv": [1, 3],
    "victron": [100],
}


def core_reads(text: str) -> list[int]:
    """The Unit IDs Core reads from a file, the way extractDriverBlock and
    pickInts do: the last DRIVER assignment wins, an alias names a local
    table, and anything that is not a Unit ID is left out."""
    inline = list(CORE_BLOCK.finditer(text))
    alias = list(CORE_ALIAS.finditer(text))
    block = inline[-1].group(1) if inline else ""
    if alias and (not inline or alias[-1].start() > inline[-1].start()):
        name = re.escape(alias[-1].group(1))
        match = re.search(rf"local\s+{name}\s*=\s*\{{(.*?)\n\}}", text, re.S)
        block = match.group(1) if match else ""
    found = CORE_PICK.search(block)
    units: list[int] = []
    for item in (found.group(1).split(",") if found else []):
        item = item.strip()
        if item.isdigit() and 1 <= int(item) <= 255 and int(item) not in units:
            units.append(int(item))
    return units


def driver(body: str) -> str:
    return f'DRIVER = {{\n  id = "x",\n{body}\n}}\n\nPROTOCOL = "modbus"\n'


@pytest.mark.parametrize("driver_id", DRIVERS)
def test_every_named_list_is_one_core_can_read(driver_id: str) -> None:
    source = (LUA_DIR / f"{driver_id}.lua").read_text(encoding="utf-8")
    units, problem = discovery_unit_ids(source)
    assert not problem, f"{driver_id}: {problem}"
    assert core_reads(source) == units


def test_the_drivers_that_name_unit_ids_keep_them() -> None:
    for driver_id, units in NAMED.items():
        source = (LUA_DIR / f"{driver_id}.lua").read_text(encoding="utf-8")
        assert discovery_unit_ids(source) == (units, ""), driver_id


@pytest.mark.parametrize(
    ("body", "units"),
    [
        ("", []),
        ("  unit_ids = { 1, 3 },", [1, 3]),
        ("  unit_ids     = {3,1}, -- the factory's first", [3, 1]),
        ("  unit_ids = { 247, },", [247]),
        ("  -- unit_ids = { 2 },", []),
        ('  description = "Answers on two Unit IDs.",', []),
        ("  unit_ids = { 1, 3 },\n  connection_defaults = { port = 502, unit_id = 3 },",
         [1, 3]),
        ("  unit_ids = { 1, 100 },\n  connection_defaults = {\n    port    = 502,\n"
         "    unit_id = 100, -- the GX device\n  },", [1, 100]),
        ("  ports = { 502, 6607 },\n  unit_ids = { 1, 3 },", [1, 3]),
        # A driver that names none keeps the Unit ID it is set up with.
        ("  connection_defaults = { port = 502, unit_id = 3 },", []),
    ],
)
def test_a_valid_list_or_none(body: str, units: list[int]) -> None:
    assert discovery_unit_ids(driver(body)) == (units, "")


@pytest.mark.parametrize(
    ("body", "problem"),
    [
        ("  unit_ids = {},", "empty"),
        ("  unit_ids = 3,", "one table of whole numbers"),
        ('  unit_ids = { "3" },', "whole number"),
        ("  unit_ids = { 1, sma_unit },", "whole number"),
        ("  unit_ids = { 0 },", "1 to 255"),
        ("  unit_ids = { 256 },", "1 to 255"),
        ("  unit_ids = { 3, 3 },", "more than once"),
        ("  unit_ids = {\n    1,\n    3,\n  },", "on one line"),
        ("  unit_ids = { 1 },\n  unit_ids = { 3 },", "declares unit_ids more than once"),
        ("  unit_ids = { " + ", ".join(str(1 + n) for n in range(DISCOVERY_UNIT_IDS_AT_MOST + 1))
         + " },", "keep it to"),
        # Core would not read a list that hides inside another table.
        ("  connection_defaults = { unit_id = 3, unit_ids = { 1, 3 } },", "line of its own"),
        ("  connection_defaults = {\n    unit_id = 3,\n    unit_ids = { 1, 3 },\n  },",
         "top of the DRIVER table"),
        # The Unit ID the driver is set up with is one its device answers on.
        ("  unit_ids = { 1 },\n  connection_defaults = { port = 502, unit_id = 3 },",
         "leaves out 3"),
    ],
)
def test_a_list_core_would_misread_is_refused(body: str, problem: str) -> None:
    units, reason = discovery_unit_ids(driver(body))
    assert units == []
    assert problem in reason


def test_a_list_outside_the_driver_table_is_refused() -> None:
    _, reason = discovery_unit_ids('unit_ids = { 1, 3 }\nPROTOCOL = "modbus"\n')
    assert "DRIVER table" in reason


def test_the_validator_reports_a_bad_list(tmp_path: Path) -> None:
    drivers = tmp_path / "lua"
    drivers.mkdir()
    (drivers / "sma.lua").write_text(
        driver("  unit_ids = { 3, 999 },"), encoding="utf-8")
    errors = validate_manifest(ROOT / "manifests" / "sma.yaml", drivers)
    assert any("unit_ids holds 999" in e for e in errors), errors


def one_driver_channel(tmp_path: Path, driver_id: str) -> dict:
    repo = tmp_path / "repo"
    (repo / "drivers" / "lua").mkdir(parents=True)
    (repo / "manifests").mkdir()
    for sub, suffix in (("drivers/lua", ".lua"), ("manifests", ".yaml")):
        (repo / sub / f"{driver_id}{suffix}").write_bytes(
            (ROOT / sub / f"{driver_id}{suffix}").read_bytes())
    config = repo / "ftw-channel.json"
    config.write_text(json.dumps(
        {"schema_version": 1, "include_all": True, "release_mode": "per_driver"}))
    return _load_channel(config, repo)[0]


@pytest.mark.parametrize("driver_id", sorted(NAMED))
def test_the_signed_header_carries_the_unit_ids(tmp_path: Path, driver_id: str) -> None:
    # Core reads only this header from a signed copy. connection_defaults
    # stays in the source's own DRIVER table further down, so without this
    # list a signed SMA driver would be asked on Unit ID 1 alone.
    entry = one_driver_channel(tmp_path, driver_id)
    artifact = entry["raw"].decode("utf-8")
    header = artifact.split("DRIVER = __sourceful_ftw_metadata", 1)[0]
    units = NAMED[driver_id]

    assert entry["metadata"]["unit_ids"] == units
    assert f"    unit_ids = {{ {', '.join(map(str, units))} }}," in header
    assert core_reads(artifact) == units


def test_a_driver_that_names_no_unit_ids_keeps_its_header(tmp_path: Path) -> None:
    # Published versions must not change bytes, so a driver that names no
    # Unit IDs gets no new field.
    entry = one_driver_channel(tmp_path, "sungrow")
    assert "unit_ids" not in entry["metadata"]
    assert "\n    unit_ids = " not in entry["raw"].decode("utf-8")


def test_a_bad_list_stops_the_channel_build(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "drivers" / "lua").mkdir(parents=True)
    (repo / "manifests").mkdir()
    source = (LUA_DIR / "sma.lua").read_text(encoding="utf-8")
    assert "  unit_ids     = { 1, 3 },\n" in source
    (repo / "drivers" / "lua" / "sma.lua").write_text(
        source.replace("  unit_ids     = { 1, 3 },\n", "  unit_ids     = { 1 },\n"),
        encoding="utf-8")
    (repo / "manifests" / "sma.yaml").write_bytes(
        (ROOT / "manifests" / "sma.yaml").read_bytes())
    config = repo / "ftw-channel.json"
    config.write_text(json.dumps(
        {"schema_version": 1, "include_all": True, "release_mode": "per_driver"}))
    with pytest.raises(Exception, match="leaves out 3"):
        _load_channel(config, repo)
