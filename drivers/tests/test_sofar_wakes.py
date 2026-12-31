"""sofar: both register maps, and an inverter that was asleep at start.

Sofar's G3 hybrids (HYD-3PH, HYD-EP) and the older ones (HYD-ES, ME3000SP)
keep their values at different registers. Up to 2.2.1 the driver took PV and
battery from the G3 map and the grid from the older one, with the grid's sign
the wrong way round. The registers, scales and signs are those of
homeassistant-solax-modbus and evcc. The values are synthetic, not a capture.

An inverter asleep or held by another Modbus client at start-up is picked up
once it answers. A field whose register did not answer is left out, and a
stream goes out only when its power answered.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
HARNESS = ROOT / "drivers" / "tests" / "lua_harness"
DRIVER = ROOT / "drivers" / "lua" / "sofar.lua"

pytestmark = pytest.mark.skipif(
    not LUA.exists(), reason="run make check to build ./lua55")

REFUSAL = "modbus exception function=0x03 code=0x02"
TRANSPORT = "modbus transport failure: i/o timeout"


def u32(value: int) -> list[int]:
    return [value >> 16, value & 0xFFFF]


def i16(value: int) -> int:
    return value & 0xFFFF


def block(start: int, count: int, values: dict[int, int]) -> dict[int, list[int]]:
    """One block of registers, zero where nothing is said."""
    assert all(start <= addr < start + count for addr in values)
    return {start: [values.get(start + n, 0) & 0xFFFF for n in range(count)]}


def words(addr: int, value: int) -> dict[int, int]:
    high, low = u32(value)
    return {addr: high, addr + 1: low}


# A three-phase G3 hybrid with one pack.
G3: dict[int, list[int]] = {
    **block(0x0484, 38, {
        0x0484: 5001,                                       # 50.01 Hz
        0x0488: 120,                                        # 1200 W out
        0x048D: 2301, 0x0492: 500, 0x0493: 115,             # L1 1150 W out
        0x0498: 2302, 0x049D: 510, 0x049E: 100,             # L2 1000 W out
        0x04A3: 2303, 0x04A8: 520, 0x04A9: -95}),           # L3  950 W in
    **block(0x0584, 6, {0x0584: 3900, 0x0585: 850, 0x0586: 331,
                        0x0587: 3800, 0x0588: 800, 0x0589: 304}),
    **block(0x0604, 5, {0x0604: 512, 0x0605: -2000, 0x0606: -100,
                        0x0607: 19, 0x0608: 60}),
    **block(0x060B, 5, {}),
    0x0668: [60],
    **block(0x0684, 16, {**words(0x0686, 123456), **words(0x068E, 4321),
                         **words(0x0692, 1234)}),
    0x041A: [47],
}

# The same home on an older, single-phase HYD-ES.
ES: dict[int, list[int]] = {
    **block(0x0206, 28, {
        0x0206: 2301, 0x0207: 900, 0x020C: 5001,
        0x020D: -100, 0x020E: 512, 0x020F: -2000,           # 1000 W out of it
        0x0210: 60, 0x0211: 19,
        0x0212: 120, 0x0215: 635,                           # 1200 W out
        **words(0x021C, 12345), **words(0x021E, 123), **words(0x0220, 432)}),
    **block(0x0250, 6, {0x0250: 3900, 0x0251: 850, 0x0252: 331,
                        0x0253: 3800, 0x0254: 800, 0x0255: 304}),
    0x0239: [47],
}


def lua_list(values: list[int]) -> str:
    return "{" + ", ".join(str(v) for v in values) + "}"


def run(body: str, site: dict[int, list[int]] = G3) -> dict[str, str]:
    setup = "\n".join(
        f"host._modbus_registers.holding[{addr}] = {lua_list(values)}"
        for addr, values in site.items())
    other = refuse(*(addr for addr in {**G3, **ES} if addr not in site))
    script = f'''
package.path = "{HARNESS}/?.lua;" .. package.path
require("host_mock")
host.reset()
host._millis_step = 0
host._millis_counter = 1000000
{setup}
{other}
dofile("{DRIVER}")
local function poll(n)
  for i = 1, n do
    host._millis_counter = host._millis_counter + 5000
    local ok, err = pcall(driver_poll)
    if not ok then print("POLL_ERROR " .. tostring(err)) os.exit(1) end
  end
end
local function report(tag)
  for _, der in ipairs({{"pv", "battery", "meter"}}) do
    local list = host._emitted[der] or {{}}
    print(tag .. "." .. der .. ".count " .. #list)
    if #list > 0 then
      for k, v in pairs(list[#list]) do
        if type(v) ~= "table" then print(tag .. "." .. der .. "." .. k .. " " .. tostring(v)) end
      end
    end
  end
  for name, m in pairs(host._metrics) do print(tag .. ".metric." .. name .. " " .. tostring(m.value)) end
end
{body}
'''
    result = subprocess.run([str(LUA), "-e", script],
                            capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    return dict(line.split(" ", 1)
                for line in result.stdout.strip().splitlines() if " " in line)


def refuse(*addrs: int) -> str:
    return "\n".join(f'host._modbus_read_fail_addresses[{a}] = "{REFUSAL}"'
                     for a in addrs)


@pytest.mark.parametrize("site", [G3, ES], ids=["G3", "ES"])
def test_sofar_picks_the_inverter_up_again(site, tmp_path: Path) -> None:
    fixture = tmp_path / "sofar.lua"
    fixture.write_text("\n".join(
        ["host._modbus_registers.holding = {}"] +
        [f"host._modbus_registers.holding[{addr}] = {lua_list(values)}"
         for addr, values in site.items()]))
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_wakes_after_silence.lua",
         "drivers/lua/sofar.lua", str(fixture)],
        capture_output=True, text=True, cwd=ROOT)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "ok" in result.stdout


@pytest.mark.parametrize("site", [G3, ES], ids=["G3", "ES"])
def test_sofar_sends_nothing_while_asleep_and_all_once_awake(site) -> None:
    out = run(f'''
host._modbus_read_error = "{TRANSPORT}"
driver_init({{}})
poll(10)
report("asleep")
host._modbus_read_error = nil
poll(1)
report("awake")
''', site)
    for der in ("pv", "battery", "meter"):
        assert out[f"asleep.{der}.count"] == "0", der
    assert not any(k.startswith("asleep.metric.") for k in out)
    assert float(out["awake.pv.w"]) == pytest.approx(-6350.0)
    assert float(out["awake.pv.mppt1_v"]) == pytest.approx(390.0)
    assert float(out["awake.pv.mppt2_a"]) == pytest.approx(8.0)
    assert float(out["awake.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["awake.battery.v"]) == pytest.approx(51.2)
    assert float(out["awake.battery.a"]) == pytest.approx(-20.0)
    assert float(out["awake.battery.soc"]) == pytest.approx(0.6)
    assert float(out["awake.battery.temp_c"]) == pytest.approx(19.0)
    # The inverter counts power out as positive, the site power in.
    assert float(out["awake.meter.w"]) == pytest.approx(-1200.0)
    assert float(out["awake.meter.hz"]) == pytest.approx(50.01)
    assert float(out["awake.meter.l1_v"]) == pytest.approx(230.1)
    assert float(out["awake.metric.inverter_temp_c"]) == pytest.approx(47.0)


def test_sofar_g3_phases_and_counters() -> None:
    out = run("driver_init({})\npoll(1)\nreport('p')")
    assert float(out["p.meter.l1_w"]) == pytest.approx(-1150.0)
    assert float(out["p.meter.l3_w"]) == pytest.approx(950.0)
    assert float(out["p.meter.l3_v"]) == pytest.approx(230.3)
    assert float(out["p.meter.l3_a"]) == pytest.approx(5.2)
    assert float(out["p.pv.lifetime_wh"]) == pytest.approx(12345600.0)
    assert float(out["p.meter.import_wh"]) == pytest.approx(432100.0)
    assert float(out["p.meter.export_wh"]) == pytest.approx(123400.0)


def test_sofar_es_counters_and_one_phase() -> None:
    out = run("driver_init({})\npoll(1)\nreport('p')", ES)
    assert float(out["p.pv.lifetime_wh"]) == pytest.approx(12345000.0)
    assert float(out["p.meter.import_wh"]) == pytest.approx(432000.0)
    assert float(out["p.meter.export_wh"]) == pytest.approx(123000.0)
    # A phase it does not have is left out, and so is a current that may be
    # the inverter's own.
    for key in ("l2_v", "l3_v", "l1_a", "l1_w"):
        assert f"p.meter.{key}" not in out, key


def test_sofar_two_packs_count_together() -> None:
    site = G3 | block(0x060B, 5, {0x060B: 510, 0x060C: -1500, 0x060D: -75,
                                  0x060E: 20, 0x060F: 80}) | {0x0668: [70]}
    out = run(f'''
driver_init({{}})
poll(1)
report("both")
{refuse(0x060B)}
poll(1)
report("one")
''', site)
    assert float(out["both.battery.w"]) == pytest.approx(-1750.0)
    assert float(out["both.battery.soc"]) == pytest.approx(0.7)
    for key in ("v", "a", "temp_c"):
        assert f"both.battery.{key}" not in out, key
    # Without the second pack's answer the total is not known.
    assert out["one.battery.count"] == "1"


def test_sofar_without_a_grid_frequency_the_map_is_not_known() -> None:
    dark = G3 | {0x0484: [0] * 38}
    out = run(f'''
driver_init({{}})
poll(3)
report("dark")
host._modbus_registers.holding[{0x0484}] = {lua_list(G3[0x0484])}
poll(1)
report("lit")
''', dark)
    for der in ("pv", "battery", "meter"):
        assert out[f"dark.{der}.count"] == "0", der
        assert out[f"lit.{der}.count"] == "1", der


@pytest.mark.parametrize("failed, kind", [(0x0584, "pv"), (0x0604, "battery"),
                                          (0x0484, "meter")])
def test_sofar_stream_left_out_when_its_power_does_not_answer(
        failed: int, kind: str) -> None:
    out = run(f'''
driver_init({{}})
poll(1)
{refuse(failed)}
poll(1)
report("p")
''')
    for der in ("pv", "battery", "meter"):
        assert out[f"p.{der}.count"] == ("1" if der == kind else "2"), der


def test_sofar_fields_that_do_not_answer_are_left_out() -> None:
    out = run(f'''
{refuse(0x0684, 0x041A)}
driver_init({{}})
poll(1)
report("p")
''')
    for key in ("pv.lifetime_wh", "meter.import_wh", "meter.export_wh",
                "metric.inverter_temp_c"):
        assert f"p.{key}" not in out, key
    assert float(out["p.pv.w"]) == pytest.approx(-6350.0)
    assert float(out["p.battery.w"]) == pytest.approx(-1000.0)
    assert float(out["p.meter.w"]) == pytest.approx(-1200.0)


def test_sofar_register_refused_on_an_answering_inverter_is_asked_again() -> None:
    # Refused while the rest answer: given up after three polls, then asked
    # again within five minutes and used once it answers.
    out = run(f'''
{refuse(0x0684)}
driver_init({{}})
poll(6)
report("refused")
host._modbus_read_fail_addresses[{0x0684}] = nil
poll(61)
report("back")
''')
    assert "refused.pv.lifetime_wh" not in out
    assert float(out["back.pv.lifetime_wh"]) == pytest.approx(12345600.0)
