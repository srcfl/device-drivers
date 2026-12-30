"""Registers of eight energy meters, as their makers' documents define them.

One home, seen by every meter: 2800, 1200 and 700 W on the three phases, first
bought and then sold. Each entry holds the raw registers a meter would have
then, keyed by the address sent on the wire, and what the driver must make of
them. The sources are listed in each driver's manifest. The numbers are worked
out from those documents, not captured from a meter.

Used by test_meter_register_maps.py and test_meter_wakes.py.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field


def _words(data: bytes) -> list[int]:
    return list(struct.unpack(f">{len(data) // 2}H", data))


def f32(value: float) -> list[int]:
    return _words(struct.pack(">f", value))


def f64(value: float) -> list[int]:
    return _words(struct.pack(">d", value))


def i32(value: float) -> list[int]:
    """High word first."""
    return _words(struct.pack(">i", round(value)))


def i32_low_first(value: float) -> list[int]:
    return i32(value)[::-1]


def i64(value: int) -> list[int]:
    return _words(struct.pack(">q", value))


VOLTS = (230.1, 231.2, 229.3)
AMPS = (12.34, 5.67, 3.21)
WATTS = (2800, 1200, 700)

READING = {
    "W": 4700, "L1_W": 2800, "L2_W": 1200, "L3_W": 700,
    "L1_V": 230.1, "L2_V": 231.2, "L3_V": 229.3,
    "L1_A": 12.34, "L2_A": 5.67, "L3_A": 3.21,
    "Hz": 49.9, "total_import_Wh": 12_345_000, "total_export_Wh": 678_000,
}


@dataclass(frozen=True)
class Meter:
    driver: str
    model: str
    total: int                       # where total power is
    others: tuple[int, ...]          # the other measurements the driver reads
    steady: dict[int, list[int]]     # the same whichever way power flows
    power: dict[int, tuple]          # address -> (encoder, raw value on import)
    reading: dict[str, float] = field(default_factory=lambda: READING)
    # address -> (word while the home buys, word while it sells)
    flags: dict[int, tuple[int, int]] = field(default_factory=dict)

    def registers(self, sign: int = 1) -> dict[int, int]:
        """Address -> word. sign is 1 while the home buys, -1 while it sells."""
        blocks = dict(self.steady)
        for address, (encode, raw) in self.power.items():
            blocks[address] = encode(sign * raw)
        for address, (buys, sells) in self.flags.items():
            blocks[address] = [buys if sign > 0 else sells]
        out: dict[int, int] = {}
        for address, words in blocks.items():
            for offset, word in enumerate(words):
                assert address + offset not in out, hex(address + offset)
                out[address + offset] = word
        return out

    def expected(self, sign: int = 1) -> dict[str, float]:
        return {k: v * sign if k == "W" or k.endswith("_W") else v
                for k, v in self.reading.items()}


def three(address: int, step: int, encode, values) -> dict[int, list[int]]:
    return {address + i * step: encode(v) for i, v in enumerate(values)}


def three_power(address: int, encode, scale: float) -> dict[int, tuple]:
    return {address + i * 2: (encode, v * scale) for i, v in enumerate(WATTS)}


def _carlo_gavazzi(model: str, code: int, hz: int, bought: int, sold: int,
                   extra: dict[int, list[int]]) -> Meter:
    return Meter(
        "carlo_gavazzi", model, total=0x28,
        others=(0x00, 0x0C, 0x12, hz, bought, sold),
        steady={
            0x0B: [code],
            **three(0x00, 2, i32_low_first, (2301, 2312, 2293)),
            **three(0x0C, 2, i32_low_first, (12340, 5670, 3210)),
            hz: [499],
            bought: i32_low_first(123450),
            sold: i32_low_first(6780),
            **extra,
        },
        power={0x28: (i32_low_first, 47000),
               **three_power(0x12, i32_low_first, 10)})


EM24_RS485 = _carlo_gavazzi(
    "EM24-DIN", 47, hz=0x37, bought=0x3E, sold=0x5C,
    extra={0x42: i32_low_first(111)})                 # partial, resettable
EM340 = _carlo_gavazzi("EM340", 341, hz=0x33, bought=0x34, sold=0x4E, extra={})

CVM_C10 = Meter(
    "circutor", "CVM-C10", total=0x30,
    others=(0x00, 0x10, 0x20, 0x3C, 0xDC, 0xF0),
    steady={
        **three(0x00, 0x10, i32, (2301, 2312, 2293)),
        **three(0x02, 0x10, i32, (12340, 5670, 3210)),
        0x3C: i32(4990),
        0xDC: i32(12345), 0xDE: i32(678),
        0xF0: i32(678), 0xF2: i32(90),
    },
    power={0x04: (i32, 2800), 0x14: (i32, 1200), 0x24: (i32, 700),
           0x30: (i32, 4700)},
    reading={**READING, "total_import_Wh": 12_345_678, "total_export_Wh": 678_090},
    flags={0x07D1: (0b0101, 0b0110)})                 # consumed or generated

DTSU666 = Meter(
    "chint", "DTSU666", total=0x2012,
    others=(0x2006, 0x200C, 0x2014, 0x2044, 0x101E, 0x1028),
    steady={
        0x0006: [1], 0x0007: [10],                    # ratios 1 and 1.0
        **three(0x2000, 2, f32, (3995.0, 3988.0, 3979.0)),        # line voltages
        **three(0x2006, 2, f32, (2301.0, 2312.0, 2293.0)),
        **three(0x200C, 2, f32, (12340.0, 5670.0, 3210.0)),
        0x2044: f32(4990.0),
        0x101E: f32(12345.0), 0x1028: f32(678.0),
    },
    power={0x2012: (f32, 47000.0), **three_power(0x2014, f32, 10.0)})

DDSU666 = Meter(
    "chint", "DDSU666", total=0x2004,
    others=(0x2000, 0x2002, 0x200E, 0x4000, 0x400A),
    steady={
        0x0006: [12],                                 # its address, no ratio
        0x2000: f32(230.1), 0x2002: f32(12.34),
        0x2006: f32(0.4), 0x200A: f32(0.98), 0x200E: f32(49.9),
        0x4000: f32(12345.0), 0x400A: f32(0.0),
    },
    power={0x2004: (f32, 2.8)},
    reading={"W": 2800, "L1_W": 2800, "L1_V": 230.1, "L1_A": 12.34, "Hz": 49.9,
             "total_import_Wh": 12_345_000, "total_export_Wh": 0})

IEM3155 = Meter(
    "schneider_meter", "iEM3155", total=3059,
    others=(2999, 3027, 3053, 3109, 3203, 3207),
    steady={
        **three(2999, 2, f32, AMPS), **three(3027, 2, f32, VOLTS),
        3109: f32(49.9), 3203: i64(12_345_000), 3207: i64(678_000),
    },
    power={3059: (f32, 4.7), **three_power(3053, f32, 0.001)})

UMG = Meter(
    "janitza", "UMG 604-PRO", total=19026,
    others=(19000, 19012, 19020, 19050, 19068, 19076),
    steady={
        **three(19000, 2, f32, VOLTS),
        **three(19006, 2, f32, (399.5, 398.8, 397.9)),            # line voltages
        **three(19012, 2, f32, AMPS),
        19050: f32(49.9),
        # Per phase, then the sum: consumed from 19062, delivered from 19070.
        19062: f32(5_000_000.0), 19064: f32(4_000_000.0), 19066: f32(3_345_000.0),
        19068: f32(12_345_000.0),
        19070: f32(300_000.0), 19072: f32(200_000.0), 19074: f32(178_000.0),
        19076: f32(678_000.0),
    },
    power={19026: (f32, 4700.0), **three_power(19020, f32, 1.0)})

DTSD1352 = Meter(
    "acrel", "DTSD1352", total=0x16A,
    others=(0x61, 0x64, 0x77, 0x164, 0x0A, 0x14),
    steady={
        0x00: i32(1_302_300),                         # both directions
        0x0A: i32(1_234_500), 0x14: i32(67_800),
        0x61: [2301, 2312, 2293], 0x64: [1234, 567, 321], 0x77: [4990],
        0x8D: [1], 0x8E: [1],
    },
    power={0x16A: (i32, 4700), **three_power(0x164, i32, 1)})

COUNTIS_E34 = Meter(
    "socomec", "Countis E34", total=50536,
    others=(50520, 50526, 50528, 50544, 50770, 50776),
    steady={
        **three(50520, 2, i32, (23010, 23120, 22930)),
        50526: i32(4990),
        **three(50528, 2, i32, (12340, 5670, 3210)),
        50540: i32(480),                              # apparent power
        50770: i32(12345), 50776: i32(678),
        50780: i32(99), 50786: i32(88),               # partial counters
    },
    power={50536: (i32, 470), **three_power(50544, i32, 0.1)})

PAC3200 = Meter(
    "siemens_pac", "PAC3200", total=65,
    others=(1, 13, 25, 55, 801, 809),
    steady={
        **three(1, 2, f32, VOLTS), **three(13, 2, f32, AMPS), 55: f32(49.9),
        801: f64(12_000_000.0), 805: f64(345_000.0),              # tariffs 1, 2
        809: f64(600_000.0), 813: f64(78_000.0),
    },
    power={65: (f32, 4700.0), **three_power(25, f32, 1.0)})

METERS = [EM24_RS485, EM340, CVM_C10, DTSU666, DDSU666, IEM3155, UMG, DTSD1352,
          COUNTIS_E34, PAC3200]


def lua_registers(registers: dict[int, int]) -> str:
    """Lua that fills the mock. Every other register holds 0x4321, so a read of
    the wrong one shows."""
    lines = ["local regs = {}",
             "for addr = 0, 65535 do regs[addr] = 0x4321 end"]
    lines += [f"regs[{a}] = {w}" for a, w in sorted(registers.items())]
    lines += ["host._modbus_registers.holding = regs",
              "host._modbus_registers.input = regs"]
    return "\n".join(lines) + "\n"
