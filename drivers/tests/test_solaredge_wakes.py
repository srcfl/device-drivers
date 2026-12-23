"""solaredge: the inverter is read again once it answers, without a restart.

Up to 2.1.1 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. A scale factor that did not answer read as 0 and was
accepted after five polls, so after such a start every value went out
unscaled. A register that did not answer was sent as zero.

Since 2.1.2 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A scale factor stays
unknown until it answers, and a value without its factor is left out. PV and
meter go out only when their power answered. The serial is read last.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "solaredge.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"
SF_MINUS_1 = 0xFFFF
SF_MINUS_2 = 0xFFFE

SITE = {
    40083: 31500, 40084: SF_MINUS_1,     # AC 3150.0 W
    40085: 5001, 40086: SF_MINUS_2,      # 50.01 Hz
    40140: 850, 40141: 3900,             # MPPT1 raw
    40123: SF_MINUS_2, 40124: SF_MINUS_1,  # 8.50 A, 390.0 V
    40100: 3300, 40101: 0,               # the inverter's own DC power, 3300 W
    40188: 203,                          # SunSpec model 203: a meter
    40206: 12000, 40210: SF_MINUS_1,     # meter 1200.0 W out → -1200 W
    40207: 6000, 40208: 4000, 40209: 2000,
    40196: 2301, 40197: 2302, 40198: 2303, 40203: SF_MINUS_1,
}


def run(body: str, registers: dict[int, int] | None = None) -> dict[str, str]:
    regs = SITE | (registers or {})
    setup = "\n".join(
        f"host._modbus_registers.input[{addr}] = {value}"
        for addr, value in regs.items())
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
{setup}
dofile("{DRIVER}")
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function report(tag)
  for _, der in ipairs({{"pv", "meter"}}) do
    local list = host._emitted[der] or {{}}
    print(tag .. "." .. der .. ".count " .. #list)
    if #list > 0 then
      for k, v in pairs(list[#list]) do
        if type(v) ~= "table" then print(tag .. "." .. der .. "." .. k .. " " .. tostring(v)) end
      end
    end
  end
  for name, m in pairs(host._metrics) do print(tag .. ".metric." .. name .. " " .. tostring(m.value)) end
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_solaredge_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/solaredge.lua", "drivers/tests/solaredge_wakes_fixture.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_solaredge_scales_values_after_a_silent_start() -> None:
    # Ten silent polls: more than the five the old driver gave its scale
    # factors before it accepted them as 0.
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''')
    assert out["asleep.pv.count"] == "0"
    assert out["asleep.meter.count"] == "0"
    assert float(out["awake.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["awake.pv.mppt1_a"]) == pytest.approx(8.5)
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(390.0)
    assert float(out["awake.meter.w"]) == pytest.approx(-1200.0)
    assert float(out["awake.meter.hz"]) == pytest.approx(50.01)


def test_solaredge_value_without_its_scale_factor_is_left_out() -> None:
    marks = "\n".join(f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"'
                      for a in (40124, 40086, 40203))
    out = run(f'''
{marks}
driver_init({{}})
poll(2)
report("p")
''')
    for key in ("pv.mppt1_v", "metric.pv_mppt1_v", "meter.hz",
                "metric.grid_hz", "meter.l1_v", "metric.meter_l1_v"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.mppt1_a"]) == pytest.approx(8.5)


def test_solaredge_scale_factor_that_answers_late_is_used() -> None:
    out = run(f'''
host._modbus_read_fail_addresses[40084] = "{REFUSAL}"
driver_init({{}})
poll(2)
report("missing")
host._modbus_read_fail_addresses[40084] = nil
poll(1)
report("late")
''')
    assert out["missing.pv.count"] == "0"
    assert float(out["late.pv.w"]) == pytest.approx(-3150.0)


@pytest.mark.parametrize("failed, kind", [(40083, "pv"), (40084, "pv"),
                                           (40188, "meter"),
                                           (40206, "meter"), (40210, "meter")])
def test_solaredge_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
host._modbus_read_fail_addresses[{failed}] = "{REFUSAL}"
driver_init({{}})
poll(1)
report("p")
''')
    other = "meter" if kind == "pv" else "pv"
    assert out[f"p.{kind}.count"] == "0"
    assert out[f"p.{other}.count"] == "1"


def test_solaredge_fields_that_do_not_answer_are_left_out() -> None:
    marks = "\n".join(f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"'
                      for a in (40085, 40093, 40103, 40140, 40160, 40191,
                                40196, 40207, 40226, 40234))
    out = run(f'''
{marks}
driver_init({{}})
poll(1)
report("p")
''')
    for key in ("pv.mppt1_a", "pv.mppt2_v", "pv.lifetime_wh", "pv.temp_c",
                "meter.hz", "meter.l1_a", "meter.l1_v", "meter.l1_w",
                "meter.import_wh", "meter.export_wh", "metric.grid_hz",
                "metric.inverter_temp_c", "metric.meter_l1_w",
                "metric.meter_l1_v", "metric.pv_mppt1_a"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["p.meter.w"]) == pytest.approx(-1200.0)


def test_solaredge_grid_power_is_the_meters_not_the_inverters() -> None:
    # 40100 is DC power in the inverter's own block. Sent as grid power it
    # read as an export the size of the solar production.
    out = run('''
driver_init({})
poll(1)
report("p")
''')
    phases = [float(out[f"p.meter.l{n}_w"]) for n in (1, 2, 3)]
    assert phases == pytest.approx([-600.0, -400.0, -200.0])
    assert float(out["p.meter.w"]) == pytest.approx(sum(phases))


@pytest.mark.parametrize("model", [0, 1, 160, 0xFFFF])
def test_solaredge_without_a_meter_sends_no_grid_power(model: int) -> None:
    out = run('''
driver_init({})
poll(2)
report("p")
''', {40188: model})
    assert out["p.meter.count"] == "0"
    assert not [key for key in out if key.startswith("p.metric.meter_")]
    assert float(out["p.pv.w"]) == pytest.approx(-3150.0)


def test_solaredge_meter_fitted_later_is_read_with_its_own_scale() -> None:
    out = run(f'''
host._modbus_registers.input[40210] = 0
driver_init({{}})
poll(2)
report("without")
host._modbus_registers.input[40188] = 203
host._modbus_registers.input[40210] = {SF_MINUS_1}
poll(1)
report("with")
''', {40188: 0})
    assert out["without.meter.count"] == "0"
    assert float(out["with.meter.w"]) == pytest.approx(-1200.0)


def test_solaredge_meter_power_not_implemented_is_left_out() -> None:
    out = run('''
driver_init({})
poll(1)
report("p")
''', {40206: 0x8000})
    assert out["p.meter.count"] == "0"


def test_solaredge_single_phase_meter_sends_only_its_own_phase() -> None:
    # Model 201 leaves L2 and L3 as 0x8000. Decoded, that read as 32768 A of
    # import on phases the home does not have.
    unused = {addr: 0x8000 for addr in (40192, 40193, 40197, 40198,
                                        40208, 40209)}
    out = run('''
driver_init({})
poll(1)
report("p")
''', unused | {40188: 201, 40191: 52, 40194: SF_MINUS_1, 40207: 12000})
    assert float(out["p.meter.w"]) == pytest.approx(-1200.0)
    assert float(out["p.meter.l1_w"]) == pytest.approx(-1200.0)
    assert float(out["p.meter.l1_a"]) == pytest.approx(-5.2)
    assert float(out["p.meter.l1_v"]) == pytest.approx(230.1)
    for phase in ("l2", "l3"):
        for unit in ("w", "a", "v"):
            assert f"p.meter.{phase}_{unit}" not in out
            assert f"p.metric.meter_{phase}_{unit}" not in out


@pytest.mark.parametrize("addr, missing, kept", [
    (40226, "export_wh", "import_wh"), (40234, "import_wh", "export_wh")])
def test_solaredge_energy_counter_not_implemented_is_left_out(
        addr: int, missing: str, kept: str) -> None:
    counters = {40226: 1, 40227: 0, 40234: 1, 40235: 0, 40242: 0}
    out = run('''
driver_init({})
poll(1)
report("p")
''', counters | {addr: 0xFFFF, addr + 1: 0xFFFF})
    assert f"p.meter.{missing}" not in out
    assert float(out[f"p.meter.{kept}"]) == 65536


def test_solaredge_power_not_implemented_is_no_consumption() -> None:
    # 0x8000 decodes to -32768, which went out as a solar plant drawing 32 kW.
    out = run('''
driver_init({})
poll(1)
report("p")
''', {40083: 0x8000, 40103: 0x8000})
    assert out["p.pv.count"] == "0"
    assert "p.metric.inverter_temp_c" not in out
    assert float(out["p.meter.w"]) == pytest.approx(-1200.0)


@pytest.mark.parametrize("factor", [0x8000, 0x536F])
def test_solaredge_value_with_no_real_scale_factor_is_left_out(factor: int) -> None:
    # Sent unscaled, 3150.0 W read as 31500 W and 1200.0 W as 12000 W.
    out = run('''
driver_init({})
poll(1)
report("p")
''', {40084: factor, 40210: factor})
    assert out["p.pv.count"] == "0"
    assert out["p.meter.count"] == "0"


def test_solaredge_zero_needs_no_scale_factor() -> None:
    out = run('''
driver_init({})
poll(1)
report("p")
''', {40083: 0, 40084: 0x8000})
    assert float(out["p.pv.w"]) == 0


def test_solaredge_meter_name_is_no_string_reading() -> None:
    # With a meter and no MPPT model, the meter's common block starts at 40121:
    # its maker's name covers the MPPT factors and its model name the strings.
    def text(addr: int, value: str) -> dict[int, int]:
        raw = value.encode().ljust(32, b"\0")
        return {addr + i: raw[2 * i] * 256 + raw[2 * i + 1] for i in range(16)}

    out = run('''
driver_init({})
poll(1)
report("p")
''', {40121: 1, 40122: 65} | text(40123, "WattNode") | text(40139, "WND-3Y-400-MB")
    | {40160: 0x3431, 40161: 0x3233})
    for string in ("mppt1", "mppt2"):
        for unit in ("a", "v"):
            assert f"p.pv.{string}_{unit}" not in out
            assert f"p.metric.pv_{string}_{unit}" not in out
    assert float(out["p.pv.w"]) == pytest.approx(-3150.0)
    assert float(out["p.meter.w"]) == pytest.approx(-1200.0)
