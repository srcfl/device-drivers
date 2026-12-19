"""Huawei still reports PV and battery when register 37113 does not answer.

A site whose grid meter is a Sourceful Zap on HAN/P1 has no Huawei
DTSU666-H. The old driver treated a failed 37113 read as a silent inverter
and skipped every emit. PV and battery must still emit, 37113 must settle,
and a poll in which nothing answers must emit nothing.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "huawei.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")


SCRIPT = r'''
package.path = "drivers/tests/lua_harness/?.lua;" .. package.path
require("host_mock")
host.reset()
host._modbus_registers.holding[32064] = {0, 1800}
host._modbus_registers.holding[37001] = {0, 400}
host._modbus_registers.holding[37004] = 500
host._modbus_registers.holding[37007] = {0, 5000, 0, 5000}
host._modbus_read_fail_addresses[37113] = "Illegal Data Address"
dofile("drivers/lua/huawei.lua")
driver_init({})
local reads = {}
for i = 1, 10 do
    local before_fail = 0
    local before = #host._calls
    driver_poll()
    local failed = 0
    for j = before + 1, #host._calls do
        local c = host._calls[j]
        if c.func == "modbus_read" and c.args[1] == 37113 then
            failed = failed + 1
        end
    end
    reads[#reads + 1] = failed
end
print("PV " .. tostring(#(host._emitted.pv or {})))
print("BATTERY " .. tostring(#(host._emitted.battery or {})))
print("METER " .. tostring(#(host._emitted.meter or {})))
print("PV_W " .. tostring(host._emitted.pv[#host._emitted.pv].w))
print("BAT_W " .. tostring(host._emitted.battery[#host._emitted.battery].w))
print("LAST_READS " .. tostring(reads[10]))
print("READS " .. table.concat(reads, ","))

-- Inverter fully silent: emit nothing new.
host._modbus_read_error = "modbus transport failure: i/o timeout"
local pv_before = #(host._emitted.pv or {})
local bat_before = #(host._emitted.battery or {})
local meter_before = #(host._emitted.meter or {})
driver_poll()
print("SILENT_PV " .. tostring(#(host._emitted.pv or {}) - pv_before))
print("SILENT_BAT " .. tostring(#(host._emitted.battery or {}) - bat_before))
print("SILENT_METER " .. tostring(#(host._emitted.meter or {}) - meter_before))
'''


def test_huawei_meterless_site_still_reports_pv_and_battery() -> None:
    result = subprocess.run([str(LUA), "-e", SCRIPT],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    out = dict(line.split(" ", 1) for line in result.stdout.splitlines() if " " in line)
    assert int(out["PV"]) == 10
    assert int(out["BATTERY"]) == 10
    assert out["METER"] == "0"
    assert float(out["PV_W"]) == pytest.approx(-1800)
    assert float(out["BAT_W"]) == 400
    assert out["LAST_READS"] == "0", out["READS"]
    assert out["SILENT_PV"] == "0"
    assert out["SILENT_BAT"] == "0"
    assert out["SILENT_METER"] == "0"
