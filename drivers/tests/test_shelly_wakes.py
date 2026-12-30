"""shelly: found on a later poll when it did not answer at start.

After a power cut FTW can be up before the Shelly is on the Wi-Fi. Up to 1.1.4
the driver looked for the device once, at start, and then sent nothing until
FTW restarted.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
RPC = "http://127.0.0.1:80/rpc/"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


@pytest.mark.parametrize("info", ['{"app":"Pro3EM"}', None],
                         ids=["named", "probed"])
def test_shelly_is_found_once_it_answers(info: str | None) -> None:
    named = f"host._http_responses[\"{RPC}Shelly.GetDeviceInfo\"] = '{info}'" if info else ""
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
dofile("{ROOT}/drivers/lua/shelly.lua")
driver_init({{host = "127.0.0.1", port = 80}})
for _ = 1, 5 do driver_poll() end
print("asleep " .. #(host._emitted.meter or {{}}))
local said = 0
for _, line in ipairs(host._logs) do
  if line:find("no meter answers", 1, true) then said = said + 1 end
end
print("said " .. said)
{named}
host._http_responses["{RPC}EM.GetStatus?id=0"] =
  '{{"a_act_power":1500,"b_act_power":800,"c_act_power":-200}}'
driver_poll()
local list = host._emitted.meter or {{}}
print("awake " .. #list)
print("w " .. tostring(list[1] and list[1].w))
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = dict(line.split(" ", 1) for line in result.stdout.strip().splitlines())
    assert (out["asleep"], out["said"], out["awake"]) == ("0", "1", "1")
    assert float(out["w"]) == 2100
