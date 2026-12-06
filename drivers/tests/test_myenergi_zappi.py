"""myenergi zappi driver: Digest sign-in with the driver's own MD5, and the harness."""
from pathlib import Path
import hashlib
import random
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
LUA = ROOT / "lua55"
DRIVER = ROOT / "drivers" / "lua" / "myenergi_zappi.lua"


def _md5_chunk():
    src = DRIVER.read_text(encoding="utf-8")
    start = src.index("local NIB_AND")
    end = src.index("-- State\n")
    return src[start:end]


def test_harness():
    result = subprocess.run(
        [str(LUA), "drivers/tests/lua_harness/test_myenergi_zappi.lua"],
        cwd=ROOT, text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr


def test_md5_matches_hashlib(tmp_path):
    """The host has no MD5, so the driver carries one. The harness runs
    32-bit Lua, the strictest of the hosts for this arithmetic."""
    rng = random.Random(7)
    cases = ["", "a", "abc", "message digest",
             "The quick brown fox jumps over the lazy dog"]
    cases += ["".join(chr(rng.randint(32, 126)) for _ in range(n))
              for n in list(range(50, 70)) + [119, 120, 121, 128, 129, 300, 2000]]
    probe = tmp_path / "md5_probe.lua"
    probe.write_text(
        _md5_chunk()
        + "\nfor line in io.read('a'):gmatch('([^\\n]*)\\n') do print(md5(line)) end\n",
        encoding="utf-8",
    )
    result = subprocess.run(
        [str(LUA), str(probe)], input="".join(c + "\n" for c in cases),
        text=True, capture_output=True, check=False,
    )
    assert result.returncode == 0, result.stderr
    got = result.stdout.splitlines()
    want = [hashlib.md5(c.encode()).hexdigest() for c in cases]
    assert got == want


def test_digest_response_matches_rfc_2617(tmp_path):
    """The Authorization header the driver sends answers the challenge the
    way RFC 2617 (qop=auth) computes it."""
    probe = tmp_path / "digest_probe.lua"
    probe.write_text(r'''
dofile("drivers/tests/lua_harness/host_mock.lua")
host.reset()
local seen = {}
host.http_request = function(opts)
  local auth = opts.headers and opts.headers.Authorization
  if not auth then
    return { status = 401, headers = { ["www-authenticate"] =
      'Digest realm="MyEnergi Telemetry", qop="auth", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41"' },
      body = "" }
  end
  seen[#seen + 1] = auth
  return { status = 200, headers = { ["x_myenergi-asn"] = "s18.myenergi.net" },
    body = '{"zappi":[{"sno":16000000,"div":0,"pst":"A","sta":1,"zmo":3,"dat":"06-12-2026","tim":"10:00:00"}]}' }
end
dofile("drivers/lua/myenergi_zappi.lua")
driver_init({ hub_serial = "12345678", api_key = "Circle Of Life" })
driver_poll()
host._millis_counter = 20000
driver_poll()
for _, a in ipairs(seen) do print(a) end
''', encoding="utf-8")
    result = subprocess.run([str(LUA), str(probe)], cwd=ROOT, text=True,
                            capture_output=True, check=False)
    assert result.returncode == 0, result.stderr
    headers = result.stdout.splitlines()
    assert len(headers) == 2

    def md5(s):
        return hashlib.md5(s.encode()).hexdigest()

    for header, nc in zip(headers, ["00000001", "00000002"]):
        fields = dict(re.findall(r'(\w+)="?([^",]*)"?', header[len("Digest "):]))
        assert fields["username"] == "12345678"
        assert fields["nc"] == nc
        assert fields["qop"] == "auth"
        assert fields["opaque"] == "5ccc069c403ebaf9f0171e9517f40e41"
        ha1 = md5("12345678:MyEnergi Telemetry:Circle Of Life")
        ha2 = md5("GET:" + fields["uri"])
        want = md5(f"{ha1}:{fields['nonce']}:{nc}:{fields['cnonce']}:auth:{ha2}")
        assert fields["response"] == want
    assert headers[0].split('cnonce="')[1][:16] != headers[1].split('cnonce="')[1][:16]
