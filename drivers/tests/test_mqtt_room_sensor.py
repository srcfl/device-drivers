"""mqtt_room_sensor: plain and JSON MQTT payloads, stale drop, and read-only behaviour."""

from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[2]


def test_mqtt_room_sensor():
    result = subprocess.run(
        [str(ROOT / "lua55"), "drivers/tests/lua_harness/test_mqtt_room_sensor.lua"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
