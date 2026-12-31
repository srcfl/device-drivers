"""tibber: an open stream that has gone quiet is opened again.

A connection can stay open at this end and be dead at the other, for example
after the router restarted. Up to 1.1.4 the driver reconnected only when the
stream closed, so it could wait for ever.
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


def run(body: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._ws_granted = true
host._millis_step = 0
host._millis_counter = 1000000
dofile("{ROOT}/drivers/lua/tibber.lua")
driver_init({{api_key = "test-token", home_id = "home-1"}})
local function reading(fields)
  host._ws_inbox = {{ '{{"type":"next","id":"lm","payload":{{"data":{{"liveMeasurement":' ..
    fields .. "}}}}}}" }}
end
local function run_for(seconds, each)
  for _ = 1, seconds / 2 do
    host._millis_counter = host._millis_counter + 2000
    if each then each() end
    driver_poll()
  end
end
local function opened()
  local n = 0
  for _, call in ipairs(host._calls) do if call.func == "ws_open" then n = n + 1 end end
  return n
end
driver_poll()
host._ws_inbox = {{ '{{"type":"connection_ack"}}' }}
driver_poll()
{body}
'''
    result = subprocess.run([str(LUA), "-"], input=script,
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1) for line in result.stdout.strip().splitlines())


def test_tibber_a_quiet_stream_is_opened_again() -> None:
    out = run('''
reading('{"power":1200}'); driver_poll()
run_for(80)
print("waiting " .. opened())
run_for(30)
print("again " .. opened())
host._ws_inbox = { '{"type":"connection_ack"}' }
driver_poll()
reading('{"power":700}'); driver_poll()
print("w " .. host._emitted.meter[#host._emitted.meter].w)''')
    assert (out["waiting"], out["again"]) == ("1", "2")
    assert float(out["w"]) == 700


def test_tibber_a_live_stream_is_left_open() -> None:
    out = run('''
run_for(600, function() reading('{"power":1200}') end)
print("opened " .. opened())''')
    assert out["opened"] == "1"


def test_tibber_a_pulse_that_stays_off_is_not_hammered() -> None:
    # 90 s of silence and a wait of up to 60 s for each new try.
    out = run("run_for(3600)\nprint('opened ' .. opened())")
    assert int(out["opened"]) <= 3600 / 90


def test_tibber_a_reading_without_power_is_left_out() -> None:
    out = run('''
reading('{"powerProduction":null,"voltagePhase1":230}'); driver_poll()
print("count " .. #(host._emitted.meter or {}))''')
    assert out["count"] == "0"
