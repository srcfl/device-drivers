"""Every driver must call only host functions some host actually provides.

FTW and Blixt L1 spell several functions differently — `modbus_write` against
`write`, `millis` against `now_ms`. Neither spelling is wrong: each is the real
API of a shipping host, and a host that wants the other dialect's drivers adds
aliases, which FTW did in v1.11.4-beta.7. What no host can rescue is a call to
a name that exists nowhere. The catalog once had 35 drivers calling decode
helpers that lived only in the test mock; they passed every test here and would
have failed on hardware.
"""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
LUA = ROOT / "lua55"
PROFILE = json.loads((ROOT / "spec" / "host-api-profile.json").read_text(encoding="utf-8"))

# Calls only. A driver may also assign to host.<name> — esphome_dsmr replaces
# host.serial_write with a deny stub to harden itself — which is the opposite
# of relying on the host to provide it.
HOST_CALL = re.compile(r"\bhost\.(\w+)\s*\(")


def allowed_functions(profile_name: str) -> set[str]:
    groups = PROFILE["profiles"][profile_name]["functions"]
    return {fn for group in groups.values() for fn in group}


LINUX_EDGE = allowed_functions("linux-edge")
# FTW's spelling on the left, Blixt L1's on the right. Both sides are real.
DIALECT = PROFILE["deprecated"]["ftw_to_blixt"]
PENDING = set(PROFILE["pending"]["functions"])

CATALOG = sorted((ROOT / "drivers" / "lua").glob("*.lua"))

LOG_CALL = re.compile(r"\bhost\.log\s*\(")
# A level, or a variable that holds one, and then a message.
LOG_ARGUMENTS = re.compile(
    r"\s*(?:([\"'])(?:debug|info|warn|error)\1|[A-Za-z_]\w*)\s*,")


def called_functions(path: Path) -> set[str]:
    return set(HOST_CALL.findall(path.read_text(encoding="utf-8", errors="replace")))


@pytest.mark.parametrize("path", CATALOG, ids=lambda p: p.stem)
def test_driver_calls_only_functions_a_host_provides(path: Path) -> None:
    called = called_functions(path)
    unknown = called - LINUX_EDGE - set(DIALECT) - set(DIALECT.values())

    assert not unknown, (
        f"{path.relative_to(ROOT)} calls host functions no host provides: "
        f"{sorted(unknown)}. Add them to spec/host-api-profile.json once a "
        f"host implements them, or fix the call."
        + (f" {sorted(unknown & PENDING)} are listed as pending, so decide "
           f"before shipping a driver that needs them."
           if unknown & PENDING else ""))


@pytest.mark.parametrize("path", CATALOG, ids=lambda p: p.stem)
def test_driver_does_not_mix_both_spellings_of_one_function(path: Path) -> None:
    """One driver, one dialect. Both names of the same function means a mistake."""
    called = called_functions(path)
    for ftw_name, blixt_name in DIALECT.items():
        assert not (ftw_name in called and blixt_name in called), (
            f"{path.relative_to(ROOT)} calls both {ftw_name} and {blixt_name}. "
            f"They are one host function under two names; pick one.")


def log_calls_without_a_level(source: str) -> list[int]:
    """Line numbers of every host.log call that does not open with a level."""
    # Blank the comment lines, so the line numbers still hold.
    code = re.sub(r"(?m)^[ \t]*--.*$", "", source)
    return [code.count("\n", 0, call.start()) + 1
            for call in LOG_CALL.finditer(code)
            if not LOG_ARGUMENTS.match(code, call.end())]


@pytest.mark.parametrize("path", CATALOG, ids=lambda p: p.stem)
def test_driver_gives_every_log_call_a_level(path: Path) -> None:
    """FTW raises on host.log(message), which ends the init or poll it is in.

    deye-svk logged that way and never started from FTW's bundled copy. The
    signed channel hides the fault: its prefix wraps host.log.
    """
    lines = log_calls_without_a_level(path.read_text(encoding="utf-8"))
    assert not lines, (
        f"{path.relative_to(ROOT)} calls host.log without a level on lines "
        f"{lines}. Write host.log(\"info\", message), or \"debug\", \"warn\" "
        "or \"error\".")


def test_the_log_check_sees_the_calls_it_must() -> None:
    source = "\n".join((
        'host.log("info", "ok")',
        "host.log(level, message)",
        'host.log("warn", string.format(',
        '    "%d", 1))',
        '-- host.log("a comment")',
        'host.log("no level")',
        'host.log("SN: " .. sn)',
        "host.log(string.format(",
        '    "%d, %d", 1, 2))',
        'host.log("message first", "info")',
    ))
    assert log_calls_without_a_level(source) == [6, 7, 8, 10]


@pytest.mark.skipif(not LUA.exists(), reason="run make check to build ./lua55")
def test_the_host_mock_refuses_a_log_call_without_a_message() -> None:
    result = subprocess.run(
        [str(LUA), "-e",
         'dofile("drivers/tests/lua_harness/host_mock.lua") '
         'host.log("info", "kept") '
         'local ok, err = pcall(host.log, "no level") '
         'print(ok, err, #host._logs)'],
        cwd=ROOT, text=True, capture_output=True, check=False)
    assert result.returncode == 0, result.stderr
    assert result.stdout.startswith("false\t"), result.stdout
    assert "bad argument #2 to log (string expected, got nil)" in result.stdout
    assert result.stdout.endswith("\t1\n"), result.stdout


def test_both_sides_of_the_dialect_map_are_real_names() -> None:
    """A dialect entry that names something no host has would hide a typo."""
    blixt_side = set(DIALECT.values())
    unknown = blixt_side - LINUX_EDGE
    assert not unknown, (
        f"the dialect map points at {sorted(unknown)}, which the profile does "
        "not define. Either add them or fix the map.")
