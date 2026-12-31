"""Eight energy meters read the registers their makers' documents name.

The registers are in meter_maps.py. The drivers used to read other ones: some
sent apparent power, a phase current or a line voltage as the home's power. FTW
guards the main fuse with these numbers, so a meter that cannot be told apart,
or whose power has no known scale, sends nothing.

None of this has run on a meter.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from conftest import LUAS
from meter_maps import (
    COUNTIS_E34, CVM_C10, DDSU666, DTSD1352, DTSU666, EM24_RS485, EM340, IEM3155,
    METERS, PAC3200, Meter, f32, f64, i32, i64, lua_registers)

ROOT = Path(__file__).resolve().parents[2]
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
REFUSAL = "modbus exception function=0x03 code=0x02"


def poll(lua, driver: str, registers: dict[int, int], refuse=(),
         then: str = "") -> dict[str, float] | None:
    """What the second of two polls sent, or None. `then` runs between them."""
    refusals = "\n".join(
        f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"' for a in refuse)
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{lua_registers(registers)}
{refusals}
-- The driver's own table, without the short names the mock adds.
local sent = {{}}
host.emit = function(kind, reading)
  assert(kind == "meter", kind)
  sent[#sent + 1] = reading
end
-- FTW's host lacks these; the mock has them.
local missing = {{ decode_f32 = true, decode_f32_be = true, decode_i32 = true,
  decode_u16 = true, decode_u32 = true, decode_u64 = true, scale = true }}
local driver = setmetatable({{ host = setmetatable({{}}, {{ __index =
  function(_, name) return not missing[name] and host[name] or nil end }}) }},
  {{ __index = _G }})
assert(loadfile("{ROOT}/drivers/lua/{driver}.lua", "t", driver))()
driver.driver_init({{}})
driver.driver_poll()
{then}
sent = {{}}
driver.driver_poll()
assert(#sent <= 1, "more than one reading in a poll")
if sent[1] then
  print("sent 1")
  for k, v in pairs(sent[1]) do print(k .. " " .. string.format("%.9g", v)) end
end
'''
    result = subprocess.run([str(lua), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    # host.log lines share the output; a reading is "name number".
    out = {}
    for line in result.stdout.splitlines():
        key, _, value = line.partition(" ")
        try:
            out[key] = float(value)
        except ValueError:
            continue
    return out if out.pop("sent", None) else None


def assert_reading(got: dict[str, float] | None, want: dict[str, float]) -> None:
    assert got is not None, "the driver sent nothing"
    assert set(got) == set(want)
    for name, value in want.items():
        assert got[name] == pytest.approx(value, rel=1e-6, abs=1e-6), name


def without(reading: dict[str, float], *names: str) -> dict[str, float]:
    return {k: v for k, v in reading.items() if k not in names}


every_meter = pytest.mark.parametrize(
    "meter", METERS, ids=[f"{m.driver}-{m.model}" for m in METERS])
both_luas = pytest.mark.parametrize("lua", LUAS)


@both_luas
@every_meter
@pytest.mark.parametrize("sign", [1, -1], ids=["import", "export"])
def test_reads_the_documented_registers(meter: Meter, sign: int, lua) -> None:
    assert_reading(poll(lua, meter.driver, meter.registers(sign)),
                   meter.expected(sign))


@both_luas
@every_meter
def test_sends_nothing_without_total_power(meter: Meter, lua) -> None:
    assert poll(lua, meter.driver, meter.registers(), refuse=[meter.total]) is None


@both_luas
@every_meter
def test_leaves_out_what_does_not_answer(meter: Meter, lua) -> None:
    refusals = "\n".join(
        f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"' for a in meter.others)
    got = poll(lua, meter.driver, meter.registers(), then=refusals)
    assert got is not None
    # The DDSU666 has one phase, whose power is the total.
    kept = {"W", "L1_W"} if meter is DDSU666 else {"W"}
    assert_reading(got, {k: v for k, v in meter.expected().items() if k in kept})


# Carlo Gavazzi -------------------------------------------------------------

@both_luas
@pytest.mark.parametrize("code", [45, 48, 71, 73])
def test_carlo_gavazzi_rs485_em24_codes(code: int, lua) -> None:
    registers = {**EM24_RS485.registers(), 0x0B: code}
    assert_reading(poll(lua, "carlo_gavazzi", registers), EM24_RS485.expected())


@both_luas
@pytest.mark.parametrize("code", [331, 332, 335, 336, 341, 345, 1648, 1653, 1744,
                                  1750, 1760, 1766, 1856, 1956, 2096])
def test_carlo_gavazzi_other_codes(code: int, lua) -> None:
    registers = {**EM340.registers(), 0x0B: code}
    assert_reading(poll(lua, "carlo_gavazzi", registers), EM340.expected())


@both_luas
@pytest.mark.parametrize("code", [340, 120, 0, 0xFFFF])
def test_carlo_gavazzi_sends_nothing_from_an_unknown_meter(code: int, lua) -> None:
    registers = {**EM340.registers(), 0x0B: code}
    assert poll(lua, "carlo_gavazzi", registers) is None
    assert poll(lua, "carlo_gavazzi", EM340.registers(), refuse=[0x0B]) is None


@both_luas
def test_carlo_gavazzi_past_its_range_is_no_value(lua) -> None:
    past = {0x0C: 0xFFFF, 0x0D: 0x7FFF}
    assert_reading(poll(lua, "carlo_gavazzi", {**EM340.registers(), **past}),
                   without(EM340.expected(), "L1_A"))
    past = {0x28: 0xFFFF, 0x29: 0x7FFF}
    assert poll(lua, "carlo_gavazzi", {**EM340.registers(), **past}) is None


# Circutor ------------------------------------------------------------------

def put(registers: dict[int, int], address: int, words: list[int]) -> dict[int, int]:
    return {**registers, **{address + i: w for i, w in enumerate(words)}}


@both_luas
def test_circutor_sends_nothing_when_the_sign_and_the_flag_disagree(lua) -> None:
    for power, status in ((4700, 0b0110), (-4700, 0b0101)):
        registers = put(CVM_C10.registers(), 0x30, i32(power))
        registers[0x07D1] = status
        assert poll(lua, "circutor", registers) is None


@both_luas
def test_circutor_sends_nothing_from_its_relatives(lua) -> None:
    # A CVM-E3-MINI has an energy counter at 0x3C; a CEM has none of this.
    counter = put(CVM_C10.registers(), 0x3C, i32(1_234_567))
    assert poll(lua, "circutor", counter) is None
    assert poll(lua, "circutor", CVM_C10.registers(), refuse=[0x3C]) is None
    assert poll(lua, "circutor", CVM_C10.registers(), refuse=[0x07D1]) is None
    assert poll(lua, "circutor", {**CVM_C10.registers(), 0x07D1: 0x4321}) is None


@both_luas
def test_circutor_energy_when_the_second_register_holds_every_wh(lua) -> None:
    registers = put(CVM_C10.registers(), 0xDE, i32(12_345_678))
    assert_reading(poll(lua, "circutor", registers), CVM_C10.expected())


# Chint ---------------------------------------------------------------------

@both_luas
def test_chint_dtsu666_multiplies_by_its_ratios(lua) -> None:
    registers = {**DTSU666.registers(), 0x0006: 40, 0x0007: 15}
    want = {}
    for name, value in DTSU666.expected().items():
        ratio = 1
        if name.endswith(("W", "Wh", "_A")):
            ratio *= 40
        if name.endswith(("W", "Wh", "_V")):
            ratio *= 1.5
        want[name] = value * ratio
    assert_reading(poll(lua, "chint", registers), want)


@both_luas
def test_chint_dtsu666_sends_nothing_without_its_ratios(lua) -> None:
    assert poll(lua, "chint", DTSU666.registers(), refuse=[0x0006]) is None
    for words in ({0x0006: 0}, {0x0007: 0}, {0x0006: 10000}, {0x0007: 0xFFFF}):
        assert poll(lua, "chint", {**DTSU666.registers(), **words}) is None


@both_luas
def test_chint_keeps_a_ratio_it_has_read(lua) -> None:
    refuse = f'host._modbus_read_fail_addresses[6] = "{REFUSAL}"'
    assert_reading(poll(lua, "chint", DTSU666.registers(), then=refuse),
                   DTSU666.expected())


@both_luas
def test_chint_sends_nothing_from_a_meter_it_cannot_tell(lua) -> None:
    assert poll(lua, "chint", {}) is None
    assert poll(lua, "chint", DDSU666.registers(), refuse=[0x200E]) is None
    # A DTSU666 whose frequency does not answer, with 50 mA on phase 2 where a
    # DDSU666 has 50 Hz.
    registers = put(DTSU666.registers(), 0x200E, f32(50.0))
    assert poll(lua, "chint", registers, refuse=[0x2044]) is None


@both_luas
def test_chint_ddsu666_leaves_out_import_once_it_has_exported(lua) -> None:
    registers = put(DDSU666.registers(), 0x400A, f32(678.0))
    want = without(DDSU666.expected(), "total_import_Wh")
    assert_reading(poll(lua, "chint", registers),
                   {**want, "total_export_Wh": 678_000})


# Schneider -----------------------------------------------------------------

@both_luas
def test_schneider_counts_past_32_bits(lua) -> None:
    registers = put(IEM3155.registers(), 3203, i64(12_345_000_000))
    assert_reading(poll(lua, "schneider_meter", registers),
                   {**IEM3155.expected(), "total_import_Wh": 12_345_000_000})


@both_luas
def test_schneider_leaves_out_an_energy_it_does_not_count(lua) -> None:
    for words in (i64(0), i64(-1), i64(-2**63)):
        registers = put(IEM3155.registers(), 3207, words)
        assert_reading(poll(lua, "schneider_meter", registers),
                       without(IEM3155.expected(), "total_export_Wh"))


# Acrel ---------------------------------------------------------------------

@both_luas
def test_acrel_multiplies_by_its_ratios(lua) -> None:
    registers = {**DTSD1352.registers(-1), 0x8D: 2, 0x8E: 80}
    want = {}
    for name, value in DTSD1352.expected(-1).items():
        ratio = 1
        if name.endswith(("W", "Wh", "_A")):
            ratio *= 80
        if name.endswith(("W", "Wh", "_V")):
            ratio *= 2
        want[name] = value * ratio
    assert_reading(poll(lua, "acrel", registers), want)


@both_luas
def test_acrel_sends_nothing_without_its_ratios(lua) -> None:
    assert poll(lua, "acrel", DTSD1352.registers(), refuse=[0x8D]) is None
    for words in ({0x8D: 0}, {0x8E: 0}, {0x8E: 10000}):
        assert poll(lua, "acrel", {**DTSD1352.registers(), **words}) is None


# Socomec -------------------------------------------------------------------

@both_luas
def test_socomec_frequency_in_thousandths(lua) -> None:
    # Countis E23 and E24.
    registers = put(COUNTIS_E34.registers(), 50526, i32(49900))
    assert_reading(poll(lua, "socomec", registers), COUNTIS_E34.expected())
    registers = put(COUNTIS_E34.registers(), 50526, i32(499))
    assert_reading(poll(lua, "socomec", registers),
                   without(COUNTIS_E34.expected(), "Hz"))


@both_luas
@pytest.mark.parametrize("words", [[0, 0], [0xFFFF, 0xFFFF]])
def test_socomec_leaves_out_a_reserved_counter(words, lua) -> None:
    # Diris A-10.
    registers = put(put(COUNTIS_E34.registers(), 50770, words), 50776, words)
    assert_reading(poll(lua, "socomec", registers),
                   without(COUNTIS_E34.expected(), "total_import_Wh",
                           "total_export_Wh"))


# Siemens -------------------------------------------------------------------

@both_luas
def test_siemens_sends_nothing_from_a_pac1020(lua) -> None:
    # It has its largest voltage at 55 and its largest phase power at 65.
    registers = put(PAC3200.registers(), 55, f32(403.0))
    assert poll(lua, "siemens_pac", registers) is None
    assert poll(lua, "siemens_pac", PAC3200.registers(), refuse=[55]) is None


@both_luas
def test_siemens_energy_without_a_value_is_left_out(lua) -> None:
    for value in (float("nan"), float("inf"), 1.7e308, -1.0):
        registers = put(PAC3200.registers(), 805, f64(value))
        assert_reading(poll(lua, "siemens_pac", registers),
                       without(PAC3200.expected(), "total_import_Wh"))
