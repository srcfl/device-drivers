"""ferroamp_modbus leaves out a float that answers NaN or infinity.

docs/WRITING-A-DRIVER.md, "Never fabricate" and "Numbers": the EnergyHub
uses NaN and infinity for "not present". Up to 2.2.1 the decoder turned them
into 0, so a 0 W meter or a 0 % SoC went out as a reading. Up to 2.2.3 float32's
largest value went out as 3.4e41 W in FTW, whose numbers are 64-bit, so every
case runs under both number types.
"""

import subprocess

import pytest

from conftest import LUAS, REPO_ROOT


@pytest.mark.parametrize("lua", LUAS)
@pytest.mark.parametrize("scenario", [
    "nan_grid_power",
    "inf_pv_power",
    "nan_one_phase",
    "nan_frequency_and_counter",
    "nan_battery",
    "largest_float",
    "largest_float_negative",
    "real_zero_kept",
])
def test_ferroamp_modbus_nan(scenario, lua):
    result = subprocess.run(
        [lua, "drivers/tests/lua_harness/test_ferroamp_modbus_nan.lua", scenario],
        cwd=REPO_ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
