"""schrack_ev: the charger is read again once it answers, without a restart.

Up to 1.1.0 every read went through a guard that left a register alone until
restart after three misses, and the model block (816) was read first in each
poll. A charger, or its Modbus TCP to RTU gateway, that was off, restarting
or held by another client at start-up used up every try, and the driver then
sent nothing and never set the model until FTW restarted it.

Since 1.1.1 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. The model is read last,
once the charger has answered in that poll. Control is unchanged.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "schrack_ev.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
MODEL = "CION Home"
FIRMWARE = "2.4.1"


def ascii_words(text: str, words: int) -> list[int]:
    raw = text.encode("ascii").ljust(words * 2, b"\x00")
    return [raw[i] << 8 | raw[i + 1] for i in range(0, words * 2, 2)]


IDENTITY = ascii_words(MODEL, 16) + ascii_words(FIRMWARE, 16)

# A car plugged in (CP B), not authorised, 16 A offered, a 32 A charger on a
# 20 A cable.
CHARGER = f'''
local h = host._modbus_registers.holding
h[100] = 0; h[101] = 16
h[120] = 0; h[121] = 1
h[126] = 16; h[127] = 32; h[128] = 20
h[139] = 66
h[150] = 0
h[816] = {{{", ".join(str(w) for w in IDENTITY)}}}
'''


def run(body: str) -> dict[str, str]:
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
{CHARGER}
dofile("{DRIVER}")
driver_init({{}})
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function wait_ms(ms) host._millis_counter = host._millis_counter + ms end
local function report(tag)
  local list = host._emitted.ev or {{}}
  print(tag .. ".count " .. #list)
  if #list > 0 then
    for k, v in pairs(list[#list]) do
      if type(v) ~= "table" then print(tag .. "." .. k .. " " .. tostring(v)) end
    end
  end
  print(tag .. ".model " .. tostring(host._model))
  print(tag .. ".logs " .. table.concat(host._logs, " || "))
end
local function refuse(addr) host._modbus_read_fail_addresses[addr] = "{REFUSAL}" end
local function answer(addr) host._modbus_read_fail_addresses[addr] = nil end
local function fresh()
  host._emitted = {{}}
  host._model = nil
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_schrack_ev_picks_the_charger_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/schrack_ev.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_schrack_ev_reads_the_charger_after_a_silent_start() -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["asleep.count"] == "0"
    assert out["asleep.model"] == "nil"
    assert out["awake.count"] == "1"
    assert out["awake.connected"] == "true"
    assert out["awake.charging"] == "false"
    assert out["awake.state_label"] == "cp_B"
    assert out["awake.reason_no_current_label"] == "not_authorised"
    assert float(out["awake.max_a"]) == 16
    assert float(out["awake.device_limit_a"]) == 20
    assert out["awake.model"] == MODEL
    assert f"firmware {FIRMWARE}" in out["awake.logs"]


def test_schrack_ev_reads_the_model_last() -> None:
    out = run('''
poll(1)
local order = {}
for _, call in ipairs(host._calls) do
  if call.func == "modbus_read" then order[#order + 1] = call.args[1] end
end
print("order " .. table.concat(order, ","))
''')
    assert out["order"] == "100,120,126,139,150,816"


def test_schrack_ev_left_out_when_order_and_car_state_do_not_answer() -> None:
    out = run('''
refuse(100)
refuse(139)
poll(2)
report("p")
''')
    assert out["p.count"] == "0"
    assert out["p.model"] == "nil"


def test_schrack_ev_fields_that_do_not_answer_are_left_out() -> None:
    out = run('''
refuse(120)
refuse(126)
refuse(150)
poll(1)
report("p")
''')
    assert out["p.count"] == "1"
    assert out["p.state_label"] == "cp_B"
    for key in ("max_a", "device_limit_a", "device_limit_age_s",
                "current_limit_a"):
        assert f"p.{key}" not in out, key


@pytest.mark.parametrize("addr, setup, key, want", [
    (100, "", "reason_no_current_label", "not_authorised"),
    (120, "host._modbus_registers.holding[120] = 1",
     "reason_no_current_label", "authorisation_void"),
    (126, "", "max_a", "16"),
    (139, "", "state_label", "cp_B"),
    (150, "host._modbus_registers.holding[150] = 7",
     "reason_no_current_label", "fault"),
    (816, "", "model", MODEL),
])
def test_schrack_ev_register_given_up_is_asked_again(
        addr: int, setup: str, key: str, want: str) -> None:
    # Three refusals while the rest answer give the register up. Once it
    # answers again it is back within five minutes, not after a restart.
    out = run(f'''
{setup}
refuse({addr})
poll(3)
answer({addr})
fresh()
poll(1)
report("soon")
wait_ms(5 * 60 * 1000)
fresh()
poll(1)
report("later")
''')
    assert out.get(f"soon.{key}") != want
    assert "asking again every 5 minutes" in out["later.logs"]
    assert "answers again" in out["later.logs"]
    if key == "max_a":
        assert float(out[f"later.{key}"]) == float(want)
    else:
        assert out[f"later.{key}"] == want
