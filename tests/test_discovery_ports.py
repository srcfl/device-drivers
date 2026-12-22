"""ports: the TCP ports a look for devices asks a driver about.

FTW's look at the network finds an open Modbus port and asks drivers what is
behind it. Until December 2026 it asked every Modbus driver about every such
port: a Huawei on 6607 was read by the SolarEdge, Solis, SMA and Victron
drivers too, and a SolarEdge on 1502 by Huawei's. A driver may now
name its device's ports in its DRIVER table, and FTW asks it about those. A
driver that names none is asked about the port it is set up with,
connection_defaults.port, or 502.

Core reads the list from two places: the DRIVER table of a bundled copy, and
the generated header of a signed copy. It reads both with one pattern
(go/internal/drivers/catalog.go, pickPorts), anchored at the start of a line.
These tests hold the list to what that pattern reads, and check that the
signed header carries it.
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
from manifest_parser import DISCOVERY_PORTS_AT_MOST, discovery_ports  # noqa: E402
from validate_manifest import validate_manifest  # noqa: E402

LUA_DIR = ROOT / "drivers" / "lua"
DRIVERS = sorted(p.stem for p in (ROOT / "manifests").glob("*.yaml"))

# Core's own patterns, copied from go/internal/drivers/catalog.go.
CORE_BLOCK = re.compile(r"^[ \t]*DRIVER\s*=\s*\{(.*?)\n\}", re.M | re.S)
CORE_ALIAS = re.compile(r"^\s*DRIVER\s*=\s*([A-Za-z_][A-Za-z0-9_]*)\s*$", re.M)
CORE_PICK = re.compile(r"^\s*ports\s*=\s*\{([^}]*)\}", re.M)

# The ports each of these devices answers on besides 502: Huawei's 6607, and
# 1502, SolarEdge's default Modbus TCP port. Losing one is a regression.
NAMED = {
    "huawei": [502, 6607],
    "solaredge": [502, 1502],
    "solaredge_pv": [502, 1502],
}


def core_reads(text: str) -> list[int]:
    """The ports Core reads from a file, the way extractDriverBlock and
    pickPorts do: the last DRIVER assignment wins, an alias names a local
    table, and anything that is not a port is left out."""
    inline = list(CORE_BLOCK.finditer(text))
    alias = list(CORE_ALIAS.finditer(text))
    block = inline[-1].group(1) if inline else ""
    if alias and (not inline or alias[-1].start() > inline[-1].start()):
        name = re.escape(alias[-1].group(1))
        match = re.search(rf"local\s+{name}\s*=\s*\{{(.*?)\n\}}", text, re.S)
        block = match.group(1) if match else ""
    found = CORE_PICK.search(block)
    ports: list[int] = []
    for item in (found.group(1).split(",") if found else []):
        item = item.strip()
        if item.isdigit() and 1 <= int(item) <= 65535 and int(item) not in ports:
            ports.append(int(item))
    return ports


def driver(body: str) -> str:
    return f'DRIVER = {{\n  id = "x",\n{body}\n}}\n\nPROTOCOL = "modbus"\n'


@pytest.mark.parametrize("driver_id", DRIVERS)
def test_every_named_list_is_one_core_can_read(driver_id: str) -> None:
    source = (LUA_DIR / f"{driver_id}.lua").read_text(encoding="utf-8")
    ports, problem = discovery_ports(source)
    assert not problem, f"{driver_id}: {problem}"
    assert core_reads(source) == ports


def test_the_drivers_with_a_second_port_keep_it() -> None:
    for driver_id, ports in NAMED.items():
        source = (LUA_DIR / f"{driver_id}.lua").read_text(encoding="utf-8")
        assert discovery_ports(source) == (ports, ""), driver_id


@pytest.mark.parametrize(
    ("body", "ports"),
    [
        ("", []),
        ("  ports = { 502, 6607 },", [502, 6607]),
        ("  ports        = {502,1502}, -- its own default", [502, 1502]),
        ("  ports = { 8899, },", [8899]),
        ("  -- ports = { 503 },", []),
        ('  description = "Listens on two ports.",', []),
        ("  ports = { 502, 6607 },\n  connection_defaults = { port = 502, unit_id = 1 },",
         [502, 6607]),
        ("  ports = { 1502 },\n  connection_defaults = {\n    port    = 1502,\n"
         "    unit_id = 1,\n  },", [1502]),
        # A driver that names no ports keeps the port it is set up with.
        ("  connection_defaults = { port = 8899, unit_id = 1 },", []),
    ],
)
def test_a_valid_list_or_none(body: str, ports: list[int]) -> None:
    assert discovery_ports(driver(body)) == (ports, "")


@pytest.mark.parametrize(
    ("body", "problem"),
    [
        ("  ports = {},", "empty"),
        ("  ports = 502,", "one table of whole numbers"),
        ('  ports = { "502" },', "whole number"),
        ("  ports = { 502, modbus_port },", "whole number"),
        ("  ports = { 502.5 },", "whole number"),
        ("  ports = { 0 },", "1 to 65535"),
        ("  ports = { 70000 },", "1 to 65535"),
        ("  ports = { 502, 502 },", "more than once"),
        ("  ports = {\n    502,\n    6607,\n  },", "on one line"),
        ("  ports = { 502 },\n  ports = { 6607 },", "declares ports more than once"),
        ("  ports = { " + ", ".join(str(500 + n) for n in range(DISCOVERY_PORTS_AT_MOST + 1))
         + " },", "keep it to"),
        # Core would not read a list that hides inside another table.
        ("  connection_defaults = { port = 502, ports = { 502, 6607 } },", "line of its own"),
        ("  connection_defaults = {\n    port = 502,\n    ports = { 502, 6607 },\n  },",
         "top of the DRIVER table"),
        # The port the driver is set up with is one its device answers on.
        ("  ports = { 6607 },\n  connection_defaults = { port = 502, unit_id = 1 },",
         "leaves out 502"),
    ],
)
def test_a_list_core_would_misread_is_refused(body: str, problem: str) -> None:
    ports, reason = discovery_ports(driver(body))
    assert ports == []
    assert problem in reason


def test_a_list_outside_the_driver_table_is_refused() -> None:
    _, reason = discovery_ports('ports = { 502, 6607 }\nPROTOCOL = "modbus"\n')
    assert "DRIVER table" in reason


def test_the_validator_reports_a_bad_list(tmp_path: Path) -> None:
    drivers = tmp_path / "lua"
    drivers.mkdir()
    (drivers / "huawei.lua").write_text(
        driver("  ports = { 502, 99999 },"), encoding="utf-8")
    errors = validate_manifest(ROOT / "manifests" / "huawei.yaml", drivers)
    assert any("ports holds 99999" in e for e in errors), errors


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
def test_the_signed_header_carries_the_ports(tmp_path: Path, driver_id: str) -> None:
    # Core reads only this header from a signed copy, never the source's own
    # DRIVER table further down, which is also where connection_defaults stays.
    entry = one_driver_channel(tmp_path, driver_id)
    artifact = entry["raw"].decode("utf-8")
    header = artifact.split("DRIVER = __sourceful_ftw_metadata", 1)[0]
    ports = NAMED[driver_id]

    assert entry["metadata"]["ports"] == ports
    assert f"    ports = {{ {', '.join(map(str, ports))} }}," in header
    assert core_reads(artifact) == ports


def test_a_driver_that_names_no_ports_keeps_its_header(tmp_path: Path) -> None:
    # Published versions must not change bytes, so a driver that names no
    # ports gets no new field.
    entry = one_driver_channel(tmp_path, "sungrow")
    assert "ports" not in entry["metadata"]
    assert "\n    ports = " not in entry["raw"].decode("utf-8")


def test_a_bad_list_stops_the_channel_build(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "drivers" / "lua").mkdir(parents=True)
    (repo / "manifests").mkdir()
    source = (LUA_DIR / "huawei.lua").read_text(encoding="utf-8")
    assert "  ports        = { 502, 6607 },\n" in source
    (repo / "drivers" / "lua" / "huawei.lua").write_text(
        source.replace("  ports        = { 502, 6607 },\n", "  ports        = { 6607 },\n"),
        encoding="utf-8")
    (repo / "manifests" / "huawei.yaml").write_bytes(
        (ROOT / "manifests" / "huawei.yaml").read_bytes())
    config = repo / "ftw-channel.json"
    config.write_text(json.dumps(
        {"schema_version": 1, "include_all": True, "release_mode": "per_driver"}))
    with pytest.raises(Exception, match="leaves out 502"):
        _load_channel(config, repo)
