"""Tesla Fleet API vehicle driver with charge commands through a local signer."""
from pathlib import Path
import subprocess


def run(script):
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), script],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr


def test_tesla_fleet_reads_and_commands():
    run("drivers/tests/lua_harness/test_tesla_fleet.lua")


def test_tesla_fleet_cable_and_place():
    run("drivers/tests/lua_harness/test_tesla_fleet_plug.lua")
