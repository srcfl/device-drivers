"""V2X chargers: a disconnected car, and a stand-down that was not sent.

The Ferroamp DC2 driver looked for "connected" in the charger's state before
"disconnected", which holds the same word, so a car that had left read as
connected. The Ambibox driver dropped the error when its 0 W could not be
sent, so FTW took the charger as stood down.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVERS = ROOT / "drivers" / "lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def run(driver: str, body: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
dofile("{DRIVERS / driver}")
driver_init({{}})
{body}
'''
    result = subprocess.run([str(LUA), "-"], input=script,
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1) for line in result.stdout.strip().splitlines())


@pytest.mark.parametrize("state, connected", [
    ("Disconnected", "false"), ("Connected", "true"), ("Charging", "true"),
    ("Discharging", "true"), ("Idle", "false")])
def test_ferroamp_dc2_v2x_connected_follows_the_state(
        state: str, connected: str) -> None:
    out = run("ferroamp_dc2_v2x.lua", f'''
host._mqtt_buffer = {{
  {{topic = "dc2/v2x/pecc", payload = '{{"PECCStatus2":{{"measuredVoltage":400,"measuredCurrent":0}}}}'}},
  {{topic = "dc2/v2x/system", payload = '{{"State":"{state}"}}'}},
}}
driver_poll()
local charger = host._emitted.v2x_charger[1]
print("connected " .. tostring(charger.connected))''')
    assert out["connected"] == connected


@pytest.mark.parametrize("driver", ["ambibox_v2x.lua", "ferroamp_dc2_v2x.lua"])
def test_v2x_stand_down_that_was_not_sent_is_reported(driver: str) -> None:
    # FTW's host returns nothing when it sends, and the error text when not.
    out = run(driver, '''
host.mqtt_publish = function() end
local sent = driver_default_mode()
print("sent " .. tostring(sent))
host.mqtt_publish = function() return "not connected" end
local refused = driver_default_mode()
print("refused " .. tostring(refused))''')
    assert out["sent"] == "nil"
    assert out["refused"] == "not connected"
