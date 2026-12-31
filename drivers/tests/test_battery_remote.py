"""The driver turns remote control on by itself; FTW Core never sends ``init``.

Up to sigenergy 1.2.2, atmoce 1.1.3 and solinteg 1.2.2 only ``init`` did, so the
device took FTW's battery orders and went on running its own mode.
"""
from pathlib import Path
import subprocess

import pytest

CASES = [
    "start_writes_no_more_than_the_stand_down",
    "an_earlier_run_is_handed_back_at_start",
    "first_order_turns_remote_control_on",
    "later_orders_leave_remote_control_alone",
    "an_old_order_does_not_run_when_remote_control_comes_on",
    "release_then_an_order_turns_it_on_again",
    "cleanup_after_a_stand_down_writes_nothing",
    "a_refused_write_fails_the_first_order",
    "a_refused_write_fails_a_later_order",
    "a_refused_release_is_false_and_tried_again",
    "init_takes_control_and_the_order_does_not_repeat_it",
]


# The ATMOCE gateway drops every write before the one that turns remote control
# on, so there an old order can only be stopped by the write right after it.
RUNS = [
    (driver, case) for driver in ("sigenergy", "atmoce", "solinteg") for case in CASES
    if (driver, case) != ("atmoce", "an_old_order_does_not_run_when_remote_control_comes_on")
]


@pytest.mark.parametrize(("driver", "case"), RUNS)
def test_battery_remote(driver: str, case: str) -> None:
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [str(root / "lua55"), "drivers/tests/lua_harness/test_battery_remote.lua", driver, case],
        cwd=root, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
