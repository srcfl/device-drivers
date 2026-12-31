"""A float register that holds no value is left out, whatever Lua the host runs.

./lua55 has 32-bit numbers. FTW and Blixt L1 have 64-bit ones, where float32's
largest value times 1000 is a number and not infinity, so each case runs under
both (docs/WRITING-A-DRIVER.md, "Numbers").
"""

from __future__ import annotations

import subprocess

import pytest

from conftest import LUAS, REPO_ROOT

DRIVERS = ["acuvim", "chint", "etrel", "janitza", "schneider_meter", "sdm630",
           "siemens_pac"]


@pytest.mark.parametrize("lua", LUAS)
@pytest.mark.parametrize("driver", DRIVERS)
def test_float_without_a_value_is_left_out(driver: str, lua) -> None:
    result = subprocess.run(
        [lua, "drivers/tests/lua_harness/test_float_no_value.lua", driver],
        cwd=REPO_ROOT, text=True, capture_output=True, check=False)
    assert result.returncode == 0, result.stdout + result.stderr
