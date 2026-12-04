"""kostal: the inverter is read again once it answers, without a restart.

Up to 2.2.1 every read went through a guard that left a register alone until
restart after three misses. An inverter asleep or held by another Modbus
client at start-up used up every try, and the driver then sent nothing until
FTW restarted it. A register that did not answer was sent as zero, and a
scale factor that did not answer as 10^0, so its value went out unscaled.

Since 2.2.2 a miss counts only in a poll where another read answered, and a
register given up is asked again every five minutes. A value needs its
register and its scale factor; PV, battery and meter go out only when their
power answered. The serial is read last.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "kostal.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"

SITE = {
    40083: 2000, 40084: 0,          # AC power 2000 W
    40085: 5000, 40086: 0xFFFE,     # 50.00 Hz
    40260: 512, 40261: 3500,        # MPPT1 raw
    40255: 0xFFFE, 40256: 0xFFFF,   # DCA_SF -2, DCV_SF -1
    40137: 60,                      # SoC 60 %
    40138: 300,                     # battery 300 W
    40100: 0xFF38, 40210: 0,        # meter raw -200 → +200 W import
    40196: 2300, 40197: 2310, 40198: 2320, 40203: 0xFFFF,   # 230.0 V
}


def run(fail: tuple[int, ...] = (), registers: dict | None = None) -> dict[str, str]:
    regs = SITE | (registers or {})
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {value}"
        for addr, value in regs.items())
    failing = "\n".join(
        f'host._modbus_read_fail_addresses[{addr}] = "{REFUSAL}"'
        for addr in fail)
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
{setup}
{failing}
dofile("{DRIVER}")
driver_init({{}})
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
for _, der in ipairs({{"pv", "battery", "meter"}}) do
    local list = host._emitted[der] or {{}}
    print(der .. ".count " .. #list)
    if #list > 0 then
        for k, v in pairs(list[#list]) do print(der .. "." .. k .. " " .. tostring(v)) end
    end
end
for name, m in pairs(host._metrics) do print("metric." .. name .. " " .. tostring(m.value)) end
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def test_kostal_picks_the_inverter_up_again() -> None:
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/kostal.lua"],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


def test_kostal_healthy_poll() -> None:
    out = run()
    assert float(out["pv.w"]) == -2000
    assert float(out["pv.mppt1_a"]) == pytest.approx(5.12)
    assert float(out["pv.mppt1_v"]) == pytest.approx(350.0)
    assert float(out["battery.w"]) == 300
    assert float(out["battery.soc"]) == pytest.approx(0.6)
    assert float(out["meter.w"]) == 200
    assert float(out["meter.l1_v"]) == pytest.approx(230.0)
    assert float(out["meter.hz"]) == pytest.approx(50.0)


@pytest.mark.parametrize("failed, kind", [(40083, "pv"), (40084, "pv"),
                                           (40138, "battery"),
                                           (40100, "meter"), (40210, "meter")])
def test_kostal_stream_left_out_when_its_power_does_not_answer(failed: int,
                                                               kind: str) -> None:
    out = run(fail=(failed,))
    assert out[f"{kind}.count"] == "0"
    for other in {"pv", "battery", "meter"} - {kind}:
        assert out[f"{other}.count"] == "1"


def test_kostal_value_without_its_scale_factor_is_left_out() -> None:
    # Up to 2.2.1 a missing factor read as 0, so 3500 went out as 3500 V.
    out = run(fail=(40255, 40256, 40086, 40203))
    for key in ("pv.mppt1_a", "pv.mppt1_v", "metric.pv_mppt1_v",
                "metric.pv_mppt1_a", "metric.grid_hz", "meter.hz",
                "meter.l1_v", "metric.meter_l1_v"):
        assert key not in out, key
    assert float(out["pv.w"]) == -2000


def test_kostal_fields_that_do_not_answer_are_left_out() -> None:
    out = run(fail=(40260, 40261, 40137, 40085, 40196, 40191, 40207,
                    40226, 40234, 40093))
    for key in ("pv.mppt1_a", "pv.mppt1_v", "pv.lifetime_wh", "battery.soc",
                "meter.hz", "meter.l1_v", "meter.l1_a", "meter.l1_w",
                "meter.import_wh", "meter.export_wh", "metric.grid_hz",
                "metric.meter_l1_v", "metric.meter_l1_a", "metric.meter_l1_w"):
        assert key not in out, key
    assert float(out["battery.w"]) == 300


def test_kostal_not_implemented_scale_factor_is_left_out() -> None:
    out = run(registers={40256: 0x8000})
    assert "pv.mppt1_v" not in out
    assert float(out["pv.mppt1_a"]) == pytest.approx(5.12)
