"""The four P1 drivers keep their shared code as identical text.

The host loads one file per driver, so each P1 driver carries its own copy of
the parsers and the emit. Change a shared function in every file that holds it.
"""
from pathlib import Path
import re

import pytest

LUA = Path(__file__).resolve().parents[1] / "lua"

DLMS = ("p1_meter", "p1_hdlc", "p1_encrypted")
SHARED = {
    "byte": DLMS,
    "u16be": DLMS,
    "u32be": DLMS,
    "i32be": DLMS,
    "i16be": DLMS,
    "DLMS_OBIS": DLMS,
    "parse_hdlc_frame": DLMS,
    "COSEM_SIZE": DLMS,
    "decode_cosem": DLMS,
    "parse_dlms_apdu": DLMS,
    "decrypt_gcm": ("p1_meter", "p1_encrypted"),
    "OBIS": ("p1_meter", "p1_dsmr"),
    "parse_dsmr": ("p1_meter", "p1_dsmr"),
    "net_w": ("p1_meter", "p1_hdlc", "p1_encrypted", "p1_dsmr"),
    "emit_meter": ("p1_meter", "p1_hdlc", "p1_encrypted", "p1_dsmr"),
}


def definition(source, name):
    """The text of a top-level local function or table, up to its closing line."""
    match = re.search(
        rf"^local function {name}\(.*?^end$|^local {name} = \{{.*?^\}}$",
        source, re.M | re.S)
    return match.group(0) if match else None


@pytest.mark.parametrize("name", sorted(SHARED))
def test_p1_shared_code_is_identical(name):
    copies = {}
    for driver in SHARED[name]:
        text = definition((LUA / f"{driver}.lua").read_text(encoding="utf-8"), name)
        assert text, f"{driver}.lua no longer defines {name}"
        copies[driver] = text
    first, reference = next(iter(copies.items()))
    for driver, text in copies.items():
        assert text == reference, f"{name} in {driver}.lua differs from {first}.lua"
