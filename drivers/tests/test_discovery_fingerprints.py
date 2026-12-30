"""Discovery recognises SMA, Fronius, SolarEdge and Victron devices.

Until December 2026 only a few drivers had a driver_fingerprint, so FTW's
scan saw port 502 open on these and called them "something FTW does not know
yet". The registers here have the shape real devices answered with: SMA's
device class on Unit ID 3 of eleven inverters, the SunSpec common block of
Fronius and SolarEdge inverters, and the serial number of a GX device. The
serial numbers are made up.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVERS = ROOT / "drivers" / "lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

Registers = dict[int, list[int]]
NO_VALUE = [0x00FF, 0xFFFD]   # what an SMA says on a Unit ID that is not its own


def text(value: str, registers: int = 16) -> list[int]:
    padded = value.ljust(registers * 2, "\0")
    return [ord(padded[i]) * 256 + ord(padded[i + 1])
            for i in range(0, registers * 2, 2)]


def u32(value: int) -> list[int]:
    return [value >> 16, value & 0xFFFF]


def sma(device_class: int, device_type: int) -> Registers:
    return {30051: u32(device_class), 30053: u32(device_type),
            30057: u32(1901234567)}


def sunspec(maker: str, model: str, block: int, after: int = 701) -> Registers:
    return {40000: [0x5375, 0x6E53], 40004: text(maker), 40020: text(model),
            40052: text("12345678"), 40069: [block], 40121: [after]}


COMMON = (1, 65)            # every SunSpec device starts with its common block
INVERTER = (103, 50)        # three-phase inverter, integers with scale factors
METER = (203, 105)          # three-phase grid meter, integers with scale factors
MPPT = (160, 48)            # the MPPT extension model, for two strings


def chain(*models: tuple[int, int], end: bool = True) -> Registers:
    """The header of each SunSpec model, (id, length), each where the one
    before it ends, the first at 40002. 0xFFFF ends the chain."""
    registers: Registers = {}
    addr = 40002
    for model, length in models:
        registers[addr] = [model, length]
        addr += 2 + length
    if end:
        registers[addr] = [0xFFFF, 0]
    return registers


def solaredge(*after_inverter: tuple[int, int], end: bool = True) -> Registers:
    """A SolarEdge inverter and the models that follow its own."""
    return {**sunspec("SolarEdge", "SE7K", 103),
            **chain(COMMON, INVERTER, *after_inverter, end=end)}


def fingerprint(driver: str, kind: str, registers: Registers,
                refuses: tuple[int, ...] = ()) -> dict[str, str]:
    """Ask the driver. No registers at all is a device that refuses every
    read; refuses names the addresses it refuses a read of."""
    # One register to an address, so that a read may span what is given here
    # as several pieces: a driver reads the whole common block at once.
    setup = "\n".join(
        f"host._modbus_registers.{kind}[{addr + i}] = {value}"
        for addr, values in registers.items() for i, value in enumerate(values))
    if not registers:
        setup = 'host._modbus_read_error = "illegal data address"'
    setup += "".join(
        f'\nhost._modbus_read_fail_addresses[{addr}] = "illegal data address"'
        for addr in refuses)
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{setup}
dofile("{DRIVERS / driver}.lua")
local verdict, hint = driver_fingerprint({{host = "192.168.68.120", port = 502, protocol = "modbus"}})
print("verdict " .. tostring(verdict))
if hint then
  for k, v in pairs(hint) do print(k .. " " .. tostring(v)) end
end
local reads = 0
for _, c in ipairs(host._calls) do
  if c.func:find("write") then print("wrote " .. tostring(c.args[1])) end
  if c.func == "modbus_read" then reads = reads + 1 end
end
print("reads " .. reads)
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = dict(line.split(" ", 1)
               for line in result.stdout.strip().splitlines() if " " in line)
    assert "wrote" not in out
    return out


HYBRID = sma(8009, 19051)          # STP10.0-3SE-40
PV = sma(8001, 9338)               # STP50-40


@pytest.mark.parametrize("driver, registers, verdict", [
    ("sma", HYBRID, "true"),
    ("sma", sma(8007, 9326), "true"),
    ("sma", PV, "false"),
    ("sma_pv", PV, "true"),
    ("sma_pv", sma(8001, 9404), "true"),   # SB5.0-1AV-41
    ("sma_pv", HYBRID, "false"),
])
def test_sma_class_decides_the_driver(
        driver: str, registers: Registers, verdict: str) -> None:
    out = fingerprint(driver, "input", registers)
    assert out["verdict"] == verdict
    if verdict == "true":
        assert out["make"] == "SMA"
        assert out["serial"] == "1901234567"


@pytest.mark.parametrize("driver", ["sma", "sma_pv"])
@pytest.mark.parametrize("registers", [
    {},
    {30051: NO_VALUE, 30057: NO_VALUE},
    {30051: [0xFFFF, 0xFFFF], 30057: [0xFFFF, 0xFFFF]},
    {30051: u32(8001), 30057: NO_VALUE},
    {30051: u32(8009), 30057: [0xFFFF, 0xFFFF]},
    {30051: [0, 0], 30057: [0, 0]},
], ids=["silent", "wrong unit", "empty", "no serial", "empty serial", "zeros"])
def test_sma_anything_else_stays_unknown(
        driver: str, registers: Registers) -> None:
    assert fingerprint(driver, "input", registers)["verdict"] == "nil"


@pytest.mark.parametrize("model, block", [
    ("Symo GEN24 8.0", 113), ("Primo 10.0-1 208-240", 111)])
def test_fronius_is_recognised(model: str, block: int) -> None:
    out = fingerprint("fronius", "holding", sunspec("Fronius", model, block, 120))
    assert out["verdict"] == "true"
    assert out["make"] == "Fronius"
    assert out["model"] == model
    assert out["serial"] == "12345678"


def test_fronius_in_int_and_scale_factor_form_is_not_claimed() -> None:
    registers = sunspec("Fronius", "Symo GEN24 8.0", 103, 120)
    assert fingerprint("fronius", "holding", registers)["verdict"] == "nil"


@pytest.mark.parametrize("driver", ["fronius", "solaredge_pv"])
def test_another_sunspec_maker_is_not_claimed(driver: str) -> None:
    for maker in ("SMA", "SUNGROW", "Ginlong"):
        out = fingerprint(driver, "holding", sunspec(maker, "Inverter", 113))
        assert out["verdict"] == "false"


@pytest.mark.parametrize("driver", ["fronius", "solaredge_pv", "victron"])
def test_a_port_that_refuses_stays_unknown(driver: str) -> None:
    assert fingerprint(driver, "holding", {})["verdict"] == "nil"


def confidence(driver: str, kind: str, registers: Registers,
               refuses: tuple[int, ...] = ()) -> float:
    out = fingerprint(driver, kind, registers, refuses)
    assert out["verdict"] == "true"
    assert out["make"] == "SolarEdge"
    assert out["serial"] == "12345678"
    return float(out["confidence"])


# The meter's own common block follows the inverter's model at 40121, and the
# meter's model follows that at 40188: where the solaredge driver reads it.
WITH_METER = solaredge(COMMON, METER)


@pytest.mark.parametrize("meter", [201, 202, 203, 204])
def test_solaredge_with_a_grid_meter_gets_the_driver_that_reads_it(meter: int) -> None:
    registers = solaredge(COMMON, (meter, 105))
    assert confidence("solaredge", "input", registers) >= 0.9
    assert confidence("solaredge_pv", "holding", registers) < 0.9


@pytest.mark.parametrize(
    "registers",
    [
        solaredge(),                          # the chain ends after the inverter
        solaredge(end=False),                 # nothing there: zeros
        solaredge((701, 153)),                # another model, and no meter
        solaredge(MPPT),                      # two strings, and no meter
        solaredge(COMMON),                    # a meter's place, and no meter in it
        solaredge(COMMON, (213, 124)),        # a meter in the float form no driver reads
        solaredge((5, 0)),                    # a model with no length: the chain is broken
    ],
    ids=["ends", "zeros", "another-model", "mppt", "empty-meter-place", "float-meter",
         "no-length"],
)
def test_solaredge_without_a_meter_gets_the_pv_driver(registers: Registers) -> None:
    assert confidence("solaredge_pv", "holding", registers) >= 0.9
    assert confidence("solaredge", "input", registers) < 0.9


def test_solaredge_meter_is_found_where_the_chain_puts_it() -> None:
    # With the MPPT model before it the meter's model is at 40238, not 40188.
    # The solaredge driver would read other registers as the meter, so it
    # stands back, and the driver that reads the inverter is offered.
    registers = solaredge(MPPT, COMMON, METER)
    assert registers[40238] == [203, 105]
    assert fingerprint("solaredge", "input", registers)["verdict"] == "false"
    assert confidence("solaredge_pv", "holding", registers) >= 0.9


@pytest.mark.parametrize("refused", [40069, 40121, 40188])
def test_solaredge_chain_that_cannot_be_read_changes_nothing(refused: int) -> None:
    # A read the device refuses says nothing of a meter. Both drivers answer
    # as sure as they were before they could follow the chain.
    assert confidence("solaredge", "input", WITH_METER, (refused,)) >= 0.9
    assert confidence("solaredge_pv", "holding", WITH_METER, (refused,)) >= 0.9


@pytest.mark.parametrize(("driver", "kind"),
                         [("solaredge", "input"), ("solaredge_pv", "holding")])
def test_solaredge_chain_costs_few_reads(driver: str, kind: str) -> None:
    # The common block in one read, then one header for each model after it
    # up to the meter's: as many reads as when 40121 alone was looked at.
    assert int(fingerprint(driver, kind, WITH_METER)["reads"]) == 4
    assert int(fingerprint(driver, kind, solaredge())["reads"]) == 3
    # A chain with no end is not followed for ever.
    endless = {**sunspec("SolarEdge", "SE7K", 103),
               **chain(COMMON, *[(64000 + n, 1) for n in range(200)], end=False)}
    out = fingerprint(driver, kind, endless)
    assert out["verdict"] == "true"
    assert int(out["reads"]) <= 1 + 16


def test_solaredge_that_refuses_input_registers_is_still_found() -> None:
    assert fingerprint("solaredge", "input", {})["verdict"] == "nil"
    assert fingerprint("solaredge_pv", "holding", WITH_METER)["verdict"] == "true"


def test_victron_gx_is_recognised_by_its_serial() -> None:
    out = fingerprint("victron", "holding", {800: text("c0619ab01234", 6)})
    assert out["verdict"] == "true"
    assert out["serial"] == "c0619ab01234"


@pytest.mark.parametrize("value", ["", "C0619AB01234", "not a serial", "c0619ab0123"])
def test_victron_text_that_is_not_a_serial_stays_unknown(value: str) -> None:
    out = fingerprint("victron", "holding", {800: text(value, 6)})
    assert out["verdict"] == "nil"


@pytest.mark.parametrize("driver, unit", [("sma", 3), ("sma_pv", 3), ("victron", 100)])
def test_the_usual_unit_id_is_the_one_the_device_answers_on(
        driver: str, unit: int) -> None:
    source = (DRIVERS / f"{driver}.lua").read_text()
    assert re.search(r"unit_id\s*=\s*(\d+)", source).group(1) == str(unit)
