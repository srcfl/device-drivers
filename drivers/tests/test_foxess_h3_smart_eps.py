"""EPS backup output and the island fault latch on the H3-Smart map.

The 2026-12-03 grid cut on a 1K5-HI-10-V1 left the grid CT at 0 W per
phase. Status 3 said off-grid and 39067 read 0x0980, which the fault
latch treated as a device fault, so FTW dropped the driver. EPS is a
separate holding block (39201..39218). It is not a stand-in for the
grid CT.

32-bit order is high word at the lower address. foxess_modbus lists the
pair the other way round because its controller shifts the first listed
address by 0 (the low word): current R is [39205, 39204], power R is
[39211, 39210]. A swapped decode of a value that uses both words is a
different number, and the tests hold the driver to the high-word-first
one.
"""

from __future__ import annotations

import math

from test_foxess_h3_smart import DRIVER, fixture_registers, run_lua

ISLAND_FAULT = 0x0980


def _i32_be(value: int) -> tuple[int, int]:
    raw = value & 0xFFFFFFFF
    return raw >> 16, raw & 0xFFFF


def _set_i32(addr: int, value: int) -> str:
    hi, lo = _i32_be(value)
    return (
        f"host._modbus_registers.holding[{addr}] = {hi}\n"
        f"host._modbus_registers.holding[{addr + 1}] = {lo}\n"
    )


# Both words nonzero, so a low-word-first decode cannot land on the same
# number. 70000 W is 0x00011170: high 1, low 4464. Swapped, that is
# 292552705. Current 65538 mA is 0x00010002.
EPS_L1_V_RAW = 2305          # 230.5 V
EPS_L2_V_RAW = 2312          # 231.2 V
EPS_L3_V_RAW = 2290          # 229.0 V
EPS_L1_A_RAW = 12345         # 12.345 A
EPS_L2_A_RAW = -2500         # -2.5 A
EPS_L3_A_RAW = 65538         # 65.538 A, both words nonzero
EPS_L1_W = 1500
EPS_L2_W = 0                 # a real zero, from a register that answered
EPS_L3_W = 70000
EPS_W = 71100                # 0x000115BC, both words nonzero
EPS_HZ_RAW = 5002            # 50.02 Hz
HOUSE_LOAD_W = 131075        # 0x00020003, both words nonzero


def eps_registers() -> str:
    lines = [
        f"host._modbus_registers.holding[39201] = {EPS_L1_V_RAW}",
        f"host._modbus_registers.holding[39202] = {EPS_L2_V_RAW}",
        f"host._modbus_registers.holding[39203] = {EPS_L3_V_RAW}",
        f"host._modbus_registers.holding[39218] = {EPS_HZ_RAW}",
        _set_i32(39204, EPS_L1_A_RAW),
        _set_i32(39206, EPS_L2_A_RAW),
        _set_i32(39208, EPS_L3_A_RAW),
        _set_i32(39210, EPS_L1_W),
        _set_i32(39212, EPS_L2_W),
        _set_i32(39214, EPS_L3_W),
        _set_i32(39216, EPS_W),
        _set_i32(39225, HOUSE_LOAD_W),
    ]
    return "\n".join(lines)


REPORT = r'''
local function last(t) return t and t[#t] or nil end
local function metric(name)
  local m = host._metrics[name]
  if m then return tostring(m.value) end
  return "nil"
end
local names = {
  "eps_l1_v", "eps_l2_v", "eps_l3_v",
  "eps_l1_a", "eps_l2_a", "eps_l3_a",
  "eps_l1_w", "eps_l2_w", "eps_l3_w",
  "eps_w", "eps_hz", "house_load_w",
}
for _, name in ipairs(names) do
  print("M_" .. name .. " " .. metric(name))
end
local inv = last(host._emitted["inverter"])
print("INV_EMITS " .. tostring(host._emitted["inverter"] and #host._emitted["inverter"] or 0))
if inv then
  print("GRID_STATE " .. tostring(inv.grid_state))
  for _, name in ipairs(names) do
    if name ~= "house_load_w" then
      print("I_" .. name .. " " .. tostring(inv[name]))
    end
  end
  print("I_house_load_w " .. tostring(inv.house_load_w))
end
local met = last(host._emitted["meter"])
if met then
  print("MET_L1V " .. tostring(met.L1_V))
  print("MET_L1W " .. tostring(met.L1_W))
  print("MET_L2W " .. tostring(met.L2_W))
  print("MET_L3W " .. tostring(met.L3_W))
  print("MET_W " .. tostring(met.W))
end
local writes = 0
local eps_reads = 0
local eps_count = "nil"
local eps_kind = "nil"
for _, c in ipairs(host._calls) do
  if c.func == "write" or c.func == "write_registers"
     or c.func == "modbus_write" or c.func == "modbus_write_multiple" then
    writes = writes + 1
  end
  if c.func == "modbus_read" and c.args[1] == 39201 then
    eps_reads = eps_reads + 1
    eps_count = tostring(c.args[2])
    eps_kind = tostring(c.args[3])
  end
end
print("WRITES " .. writes)
local first = "nil"
for _, c in ipairs(host._calls) do
  if c.func == "write" or c.func == "modbus_write" then
    first = tostring(c.args[1]) .. "=" .. tostring(c.args[2])
    break
  end
end
print("FIRST " .. first)
print("EPS_READS " .. eps_reads)
print("EPS_COUNT " .. eps_count)
print("EPS_KIND " .. eps_kind)
local raised, cleared = 0, 0
for _, c in ipairs(host._calls) do
  if c.func == "set_device_fault" then
    if c.args[1] == true then raised = raised + 1 else cleared = cleared + 1 end
  end
end
print("FAULT_RAISED " .. raised)
print("FAULT_CLEARED " .. cleared)
print("FAULTED " .. tostring(host._faulted))
print("FAULT_REASON " .. tostring(host._fault_reason))
local logs = table.concat(host._logs, " | ")
if logs == "" then logs = "-" end
print("LOGS " .. logs)
'''


def poll(extra: str = "", polls: int = 1) -> dict[str, str]:
    calls = "\n".join(
        'local ok, err = pcall(driver_poll)\n'
        'if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end'
        for _ in range(polls)
    )
    return run_lua(f'''
{fixture_registers()}
{extra}
dofile("{DRIVER}")
driver_init({{}})
{calls}
{REPORT}
''')


def _close(out: dict[str, str], key: str, expect: float) -> None:
    assert math.isclose(float(out[key]), expect, rel_tol=0, abs_tol=1e-6)


def test_eps_decodes_high_word_first_and_leaves_the_meter_alone():
    out = poll(eps_registers())

    assert out["EPS_COUNT"] == "18"
    assert out["EPS_KIND"] == "holding"
    assert out["WRITES"] == "1"
    assert out["FIRST"] == "46001=0"
    assert out["INV_EMITS"] == "1"
    assert out["GRID_STATE"] == "on_grid"

    _close(out, "M_eps_l1_v", 230.5)
    _close(out, "M_eps_l2_v", 231.2)
    _close(out, "M_eps_l3_v", 229.0)
    _close(out, "M_eps_l1_a", 12.345)
    _close(out, "M_eps_l2_a", -2.5)
    _close(out, "M_eps_l3_a", 65.538)
    assert out["M_eps_l1_w"] == "1500"
    # A register that answered 0 is a real zero, not a missing read.
    assert out["M_eps_l2_w"] == "0"
    assert out["M_eps_l3_w"] == "70000"
    assert out["M_eps_w"] == "71100"
    _close(out, "M_eps_hz", 50.02)
    assert out["M_house_load_w"] == "131075"

    for name in (
        "eps_l1_v", "eps_l2_v", "eps_l3_v",
        "eps_l1_a", "eps_l2_a", "eps_l3_a",
        "eps_l1_w", "eps_l2_w", "eps_l3_w",
        "eps_w", "eps_hz",
    ):
        assert out["I_" + name] == out["M_" + name]
    # House load is a metric of the power block, not an inverter field
    # and not a meter phase.
    assert out["I_house_load_w"] == "nil"

    # Grid CT, from the capture: vendor export-positive, site import-positive.
    # EPS voltage must not replace L1_V.
    _close(out, "MET_L1V", 235.2)
    _close(out, "MET_L1W", -631)
    _close(out, "MET_L2W", 250)
    _close(out, "MET_W", -2004.5)
    assert float(out["M_eps_l1_v"]) != float(out["MET_L1V"])


def test_missed_eps_read_emits_nothing():
    out = poll(eps_registers() + '\nhost._modbus_read_fail_addresses[39201] = "timeout"')
    for name in (
        "eps_l1_v", "eps_l1_a", "eps_l1_w",
        "eps_l2_v", "eps_l2_a", "eps_l2_w",
        "eps_l3_v", "eps_l3_a", "eps_l3_w",
        "eps_w", "eps_hz",
    ):
        assert out["M_" + name] == "nil"
        assert out["I_" + name] == "nil"
    # The power block still answered, so the house load is unaffected.
    assert out["M_house_load_w"] == "131075"
    assert out["GRID_STATE"] == "on_grid"
    assert out["INV_EMITS"] == "1"
    _close(out, "MET_L1V", 235.2)
    _close(out, "MET_L1W", -631)


def test_house_load_omitted_when_the_power_block_fails():
    out = poll(eps_registers() + '\nhost._modbus_read_fail_addresses[39219] = "timeout"')
    assert out["M_house_load_w"] == "nil"
    assert out["M_eps_w"] == "71100"


def test_eps_block_gives_up_after_three_misses():
    out = poll(
        'host._modbus_read_fail_addresses[39201] = "timeout"',
        polls=4,
    )
    # Four polls, and the block is left alone after the third miss.
    assert out["EPS_READS"] == "3"
    assert out["M_eps_w"] == "nil"
    assert "block 39201 did not answer 3 times" in out["LOGS"]


def _fault_poll(extra_after_first: str = "", first: str = "") -> dict[str, str]:
    return run_lua(f'''
{fixture_registers()}
{first}
dofile("{DRIVER}")
driver_init({{}})
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
{extra_after_first}
local ok2, err2 = pcall(driver_poll)
if not ok2 then print("POLL_ERROR " .. tostring(err2)) os.exit(1) end
{REPORT}
''')


def test_island_fault_0x0980_does_not_latch_while_off_grid():
    out = _fault_poll(first=f"""
host._modbus_registers.holding[39065] = 0
host._modbus_registers.holding[39066] = 1
host._modbus_registers.holding[39067] = {ISLAND_FAULT}
host._modbus_registers.holding[39068] = 0
host._modbus_registers.holding[39069] = 0
""")
    assert out["FAULT_RAISED"] == "0"
    assert out["FAULTED"] == "false"
    assert out["GRID_STATE"] == "off_grid"
    assert "39067=0x0980 (2432)" in out["LOGS"]
    assert "status3=0/1" in out["LOGS"]
    assert "faults=2432/0/0" in out["LOGS"]
    assert "not raising device_fault" in out["LOGS"]


def test_0x0980_latches_while_the_grid_is_present():
    out = _fault_poll(first=f"""
host._modbus_registers.holding[39065] = 0
host._modbus_registers.holding[39066] = 0
host._modbus_registers.holding[39067] = {ISLAND_FAULT}
""")
    assert out["FAULT_RAISED"] == "1"
    assert out["FAULTED"] == "true"
    assert out["GRID_STATE"] == "on_grid"
    assert "2432/0/0" in out["FAULT_REASON"]
    assert "not raising device_fault" not in out["LOGS"]


def test_other_fault_codes_latch_while_off_grid():
    out = _fault_poll(first=f"""
host._modbus_registers.holding[39066] = 1
host._modbus_registers.holding[39067] = 7
""")
    assert out["FAULT_RAISED"] == "1"
    assert out["FAULTED"] == "true"
    assert "7/0/0" in out["FAULT_REASON"]

    # 0x0980 plus any other word is still a fault, even off-grid.
    out = _fault_poll(first=f"""
host._modbus_registers.holding[39066] = 1
host._modbus_registers.holding[39067] = {ISLAND_FAULT}
host._modbus_registers.holding[39068] = 4
""")
    assert out["FAULT_RAISED"] == "1"
    assert "2432/4/0" in out["FAULT_REASON"]


def test_going_off_grid_clears_a_0x0980_fault_raised_on_grid():
    out = run_lua(f'''
{fixture_registers()}
host._modbus_registers.holding[39066] = 0
host._modbus_registers.holding[39067] = {ISLAND_FAULT}
dofile("{DRIVER}")
driver_init({{}})
local ok, err = pcall(driver_poll)
if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
print("FAULTED_ON_GRID " .. tostring(host._faulted))
host._modbus_registers.holding[39066] = 1
local ok2, err2 = pcall(driver_poll)
if not ok2 then print("POLL_ERROR " .. tostring(err2)) os.exit(1) end
{REPORT}
''')
    assert out["FAULTED_ON_GRID"] == "true"
    assert out["FAULTED"] == "false"
    assert out["FAULT_RAISED"] == "1"
    assert out["FAULT_CLEARED"] == "1"
    assert out["GRID_STATE"] == "off_grid"
    assert "39067=0x0980 (2432)" in out["LOGS"]
