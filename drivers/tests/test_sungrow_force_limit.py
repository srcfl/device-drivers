"""A battery order may go up to the inverter's own rated power.

Up to 1.7.4 every order above 5000 W went out as 5000 W and came back as a
success, so an SH10RT gave half of what FTW ordered. The limit is now the rated
AC power from input 5000. It stays 5000 W until that is read, on smaller models,
and for five minutes after the inverter refused a higher power.

The write order, 13049, 13050, 13051, is unchanged (issue #164).
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "sungrow.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

CHARGE, DISCHARGE = 0xAA, 0xBB


def run(rated: str, body: str) -> list[str]:
    """Start a hybrid with this value in input 5000 and return printed lines.

    ``order(watts)`` prints the answer and the writes. ``refuse_above(watts,
    error)`` makes 13051 refuse anything higher.
    """
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
host._modbus_registers.input[4999] = {{0x0E0E}}
{rated}
local plain_write = host.modbus_write
function refuse_above(watts, err)
    host.modbus_write = function(addr, value)
        if addr == 13051 and value > watts then
            host._modbus_write_error = err
            local out = plain_write(addr, value)
            host._modbus_write_error = nil
            return out
        end
        return plain_write(addr, value)
    end
end
function order(watts)
    local before = #host._calls
    local ok = driver_command("battery", watts, {{}})
    local out = {{ tostring(ok) }}
    for i = before + 1, #host._calls do
        local call = host._calls[i]
        if call.func == "modbus_write" then
            out[#out + 1] = string.format("%d=%d", call.args[1], call.args[2])
        end
    end
    print(table.concat(out, " "))
end
dofile("{DRIVER}")
driver_init({{}})
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout.strip().splitlines()


def rated(raw: int) -> str:
    return f"host._modbus_registers.input[5000] = {{{raw}}}"


def wrote(cmd: int, *watts: int) -> str:
    return " ".join(["true", "13049=2", f"13050={cmd}"] + [f"13051={w}" for w in watts])


@pytest.mark.parametrize(("raw", "ordered", "sent"), [
    (100, 10000, 10000),    # SH10RT: the whole order
    (100, 12000, 10000),    # above the rating: the rating
    (80, 7300, 7300),       # SH8.0RT
    (80, 9000, 8000),
    (250, 25000, 25000),    # SH25T
    (100, 3000, 3000),
    (50, 7000, 5000),       # SH5.0RT, as before
    (36, 5000, 5000),       # SH3.6RS, as before
    (0, 9000, 5000),        # a rating of 0 is no rating
    (0xFFFF, 9000, 5000),   # "not known"
    (700, 90000, 5000),     # 70 kW does not fit in 13051
])
def test_the_limit_is_the_rated_power(raw: int, ordered: int, sent: int) -> None:
    assert run(rated(raw), f"order({ordered}) order({-ordered})") == [
        wrote(CHARGE, sent), wrote(DISCHARGE, sent)]


def test_5000_w_until_the_rated_power_is_read() -> None:
    out = run('host._modbus_read_fail_addresses[5000] = "modbus transport failure: i/o timeout"', '''
order(9000)
host._modbus_read_fail_addresses[5000] = nil
host._modbus_registers.input[5000] = {100}
host._millis_counter = host._millis_counter + 60000
driver_poll()
order(9000)
''')
    assert out == [wrote(CHARGE, 5000), wrote(CHARGE, 9000)]


def test_a_refused_power_goes_out_once_more_at_5000_w() -> None:
    out = run(rated(100), '''
refuse_above(6000, "modbus exception function=0x06 code=0x04")
order(9000)
order(-9000)
host._millis_counter = host._millis_counter + 299000
order(9000)
host._millis_counter = host._millis_counter + 2000
order(9000)
refuse_above(20000, "")
host._millis_counter = host._millis_counter + 301000
order(9000)
''')
    assert out == [
        wrote(CHARGE, 9000, 5000),
        wrote(DISCHARGE, 5000),     # not asked again on every order
        wrote(CHARGE, 5000),
        wrote(CHARGE, 9000, 5000),  # five minutes later it is
        wrote(CHARGE, 9000),        # and taken
    ]


def test_a_power_refused_at_5000_w_too_is_a_failed_order() -> None:
    out = run(rated(100), '''
refuse_above(1450, "modbus exception function=0x06 code=0x04")
order(9000)
order(4000)
''')
    assert out == [
        "false 13049=2 13050=170 13051=9000 13051=5000",
        "false 13049=2 13050=170 13051=4000",
    ]


def test_a_write_lost_on_the_link_is_not_a_refusal() -> None:
    out = run(rated(100), '''
refuse_above(6000, "modbus transport failure: i/o timeout")
order(9000)
refuse_above(20000, "")
order(9000)
''')
    assert out == ["false 13049=2 13050=170 13051=9000", wrote(CHARGE, 9000)]


def test_0_w_and_the_release_are_unchanged() -> None:
    out = run(rated(100), '''
order(9000)
order(0)
local before = #host._calls
print(tostring(driver_default_mode()))
for i = before + 1, #host._calls do
    local call = host._calls[i]
    if call.func == "modbus_write" then print(call.args[1] .. "=" .. call.args[2]) end
end
''')
    assert out[1:] == ["true 13049=2 13050=204 13051=0", "true", "13050=204", "13051=0", "13049=0"]
