"""Tibber's accumulated fields are not lifetime meter counters.

accumulatedConsumption and accumulatedProduction start again at 0 each
midnight. Sent as import_wh and export_wh, they made the site meter's
lifetime counters fall to 0 once a day. Nothing the driver cites names a
lifetime counter, so it sends none.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


def test_tibber_sends_power_and_no_daily_totals_as_counters() -> None:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._ws_granted = true
dofile("{ROOT}/drivers/lua/tibber.lua")
driver_init({{api_key = "test-token", home_id = "home-1"}})
driver_poll()
host._ws_inbox = {{
  '{{"type":"connection_ack"}}',
  '{{"type":"next","id":"lm","payload":{{"data":{{"liveMeasurement":' ..
  '{{"power":1200,"powerProduction":200,' ..
  '"accumulatedConsumption":3.5,"accumulatedProduction":0.4}}}}}}}}',
}}
driver_poll()
local m = (host._emitted.meter or {{}})[1] or {{}}
print("W " .. tostring(m.w))
print("IMPORT " .. tostring(m.import_wh))
print("EXPORT " .. tostring(m.export_wh))
print("ASKS " .. tostring(table.concat(host._ws_sent, " "):find("accumulated") ~= nil))
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = dict(line.split(" ", 1) for line in result.stdout.strip().splitlines())
    assert float(out["W"]) == 1000, out
    assert out["IMPORT"] == "nil", out
    assert out["EXPORT"] == "nil", out
    assert out["ASKS"] == "false", "the subscription still asks for daily totals"
