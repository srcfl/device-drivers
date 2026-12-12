"""solis_string: a silent inverter comes back, and a failed read is never 0.

Up to 1.1.3 the driver treated its power block 3004-3009 like any optional
block: three misses and it stopped asking until a restart, then sent 0 W.
An inverter that went quiet for three polls, at night or while the link was
down, would read 0 W from then on. An owner on an S5-GC20K found it in the
code after two outages, both right after an FTW restart.

Now the power block is asked on every poll and the driver sends nothing while
it is silent. The detail blocks (3021, 3033, 3040) keep the three-try rule
from docs/WRITING-A-DRIVER.md, are not asked while the power block is silent,
and get three fresh tries when it answers again.

The register values are synthetic, not a capture.
"""

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "solis_string.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

POWER, DC, AC, STATUS = 3004, 3021, 3033, 3040
ALL_BLOCKS = (POWER, DC, AC, STATUS)

REGISTERS = {
    POWER: [0, 4200, 0, 4400, 0, 12345],   # 4200 W AC, 4400 W DC, 12345 kWh
    DC: [6000, 52, 5900, 51, 0, 0, 0, 0],
    AC: [2301, 2302, 2303, 61, 62, 63],
    STATUS: [3, 412, 5001, 3],
}

FIELDS = ["w", "dc_w", "lifetime_wh", "mppt1_v", "mppt1_a", "l1_v", "l1_a",
          "hz", "temp_c", "status", "mode"]
METRICS = ["pv_dc_w", "pv_mppt1_v", "inverter_l1_a", "grid_hz"]


def _lua_list(values) -> str:
    return "{" + ", ".join(str(v) for v in values) + "}"


def run(steps: list[tuple[int, ...]]) -> list[dict]:
    """Poll once per step; each step names the blocks that fail that poll."""
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {_lua_list(vals)}"
        for addr, vals in REGISTERS.items())
    plan = "{" + ", ".join(_lua_list(step) for step in steps) + "}"
    fields = ", ".join(f'"{f}"' for f in FIELDS)
    metrics = ", ".join(f'"{m}"' for m in METRICS)
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{setup}
dofile("{DRIVER}")
driver_init({{}})
for i, failing in ipairs({plan}) do
    host._modbus_read_fail_addresses = {{}}
    for _, addr in ipairs(failing) do
        host._modbus_read_fail_addresses[addr] = "timeout"
    end
    host._emitted = {{}}
    host._metrics = {{}}
    host._calls = {{}}
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
    local reads = {{}}
    for _, call in ipairs(host._calls) do
        if call.func == "modbus_read" then reads[#reads + 1] = call.args[1] end
    end
    print("POLL " .. i)
    print("READS " .. table.concat(reads, ","))
    local pv = host._emitted.pv
    print("EMITS " .. (pv and #pv or 0))
    for _, f in ipairs({{{fields}}}) do
        if pv and pv[1][f] ~= nil then print("F " .. f .. " " .. tostring(pv[1][f])) end
    end
    for _, m in ipairs({{{metrics}}}) do
        if host._metrics[m] then print("M " .. m .. " " .. tostring(host._metrics[m].value)) end
    end
end
'''
    result = subprocess.run([str(LUA), "-"], input=script,
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr

    polls: list[dict] = []
    for line in result.stdout.splitlines():
        kind, _, rest = line.partition(" ")
        if kind == "POLL":
            polls.append({"reads": [], "emits": 0, "fields": {}, "metrics": {}})
        elif kind == "READS":
            polls[-1]["reads"] = [int(a) for a in rest.split(",") if a]
        elif kind == "EMITS":
            polls[-1]["emits"] = int(rest)
        elif kind == "F":
            name, value = rest.split(" ", 1)
            polls[-1]["fields"][name] = float(value)
        elif kind == "M":
            name, value = rest.split(" ", 1)
            polls[-1]["metrics"][name] = float(value)
    assert len(polls) == len(steps)
    return polls


def test_inverter_that_went_quiet_reports_again() -> None:
    silent, day = ALL_BLOCKS, ()
    polls = run([silent] * 6 + [day] * 2)

    for p in polls[:6]:
        assert p["emits"] == 0, "a silent inverter must not read as 0 W"
        assert p["metrics"] == {}
        assert p["reads"] == [POWER], "detail blocks are not asked while it is silent"

    for p in polls[6:]:
        assert p["emits"] == 1
        assert p["fields"]["w"] == -4200
        assert p["fields"]["dc_w"] == 4400
        assert p["fields"]["lifetime_wh"] == 12_345_000
        assert p["fields"]["mppt1_v"] == pytest.approx(600.0)
        assert p["fields"]["hz"] == pytest.approx(50.01)
        assert p["reads"] == [POWER, DC, AC, STATUS]


def test_absent_detail_block_is_left_out_and_left_alone() -> None:
    polls = run([(DC,)] * 8)

    for i, p in enumerate(polls):
        assert p["emits"] == 1
        assert p["fields"]["w"] == -4200
        assert "mppt1_v" not in p["fields"] and "mppt1_a" not in p["fields"]
        assert "pv_mppt1_v" not in p["metrics"]
        assert p["fields"]["l1_v"] == pytest.approx(230.1)
        assert (DC in p["reads"]) == (i < 3), "three tries, then stop asking"


def test_absent_detail_block_gets_fresh_tries_after_an_outage() -> None:
    polls = run([(DC,)] * 4 + [ALL_BLOCKS] * 2 + [(DC,)] * 5)

    asked = [DC in p["reads"] for p in polls]
    assert asked == [True, True, True, False,
                     False, False,
                     True, True, True, False, False]


def test_failed_status_block_sends_no_frequency_or_temperature() -> None:
    p = run([(STATUS,)])[0]
    for field in ("hz", "temp_c", "status", "mode"):
        assert field not in p["fields"]
    assert "grid_hz" not in p["metrics"]
    assert p["fields"]["mppt1_v"] == pytest.approx(600.0)


def test_phase_current_is_tenths_of_an_amp() -> None:
    # Solis's Modbus map gives 33036-33038 (phase current) in 0.1 A, the
    # same scale 1.1.3 used. 61 is 6.1 A.
    p = run([()])[0]
    assert p["fields"]["l1_a"] == pytest.approx(6.1)
    assert p["metrics"]["inverter_l1_a"] == pytest.approx(6.1)
