# Writing a driver

This guide serves contributions and local Lua adaptation. PRs are welcome,
preferably based on [issues](https://github.com/srcfl/device-drivers/issues)
with needs and evidence. Hardware claims need relevant hardware results.
See [CONTRIBUTING.md](../CONTRIBUTING.md).

Start here: **[`blueprint/BLUEPRINT.lua`](../blueprint/BLUEPRINT.lua)**.

It is a complete, working driver for an imaginary inverter. Every rule in this
document appears there next to the code that follows it. Copy it, rename it,
replace the register map, and you are most of the way done.

This page explains the reasoning. The blueprint is the specification.

---

## What a driver is

A driver turns one device's registers into telemetry the host understands.
That is all. It does not decide policy, schedule work across polls, or talk to
anything but its own device.

The valuable part is not the code. It is the knowledge: which register holds
what, what scale it uses, which firmware lies, what the vendor documented
wrongly. **Write that down in comments as you find it.** Nobody can re-derive
it from the numbers later, and it is the reason this repository exists.

**Write down where you got it, too.** The register map, the parameter
changelog, the API reference you decoded the device from — record those in the
manifest so the driver can be checked against them again later. See
[Record what you decoded it from](#record-what-you-decoded-it-from).

## The entry points

| Function | When |
|---|---|
| `driver_init(config)` | once, before the first poll |
| `driver_poll()` | repeatedly; returns milliseconds until the next call |
| `driver_command(action, power_w, cmd)` | when the host wants the device to act |
| `driver_default_mode()` | hand the device back to itself |
| `driver_release()` | optional: the owner removed the driver; give back their settings |
| `driver_cleanup()` | once, when the driver stops |

A safe stop that stays on the device, such as a charger held at 0 A, must not
outlive FTW. `driver_release()` puts the owner's setting back; `zaptec_cloud`
is the worked example. A driver whose vendor cloud is slow asks for more time
per call with `host.set_command_timeout_s(seconds)` in `driver_init`.

Only `driver_poll` is required. A read-only driver defines the first two and
stops there — and most drivers should. A driver that cannot write cannot break
a customer's site.

## The rule that matters most

**The host fails the whole poll if any single read fails.** A device that goes
offline reports nothing at all, which is worse than reporting less.

Two consequences, and they are the difference between a driver that works and
one that takes a site down:

1. **Never read a register you have no reason to believe exists.** Ask the
   device what it is first. A customer's SG12RT lost all telemetry for weeks
   because a driver read a battery block on an inverter with no battery.

2. **Never keep retrying one that has proved it does not exist.** Bound every
   probe. A register retried on every poll forever costs a failed read on every
   poll forever — the same outage, arriving more slowly.

`optional_read` in the blueprint does the second. `detect_model` does the
first, and bounds itself too.

### What this looks like in a shipped driver

Most Modbus drivers here route every read through one helper. Copy it, change
the manufacturer name, and use it everywhere the driver reads a register:

```lua
local GIVE_UP_AFTER = 3
local read_failures = {}

local function probe_read(addr, count, kind)
    if (read_failures[addr] or 0) >= GIVE_UP_AFTER then return nil end
    local ok, regs = pcall(host.modbus_read, addr, count, kind)
    if ok and regs and regs[1] ~= nil then
        read_failures[addr] = nil
        return regs
    end
    local failures = (read_failures[addr] or 0) + 1
    read_failures[addr] = failures
    if failures == GIVE_UP_AFTER then
        host.log("info", string.format(
            "Example: register %d did not answer %d times; leaving it alone " ..
            "until restart", addr, GIVE_UP_AFTER))
    end
    return nil
end
```

Three attempts rather than one: a single failure is not proof a register is
missing, and the link may just have been slow. Bounded is the property that
matters, not the number. A restart re-probes, so firmware that gains the
register is picked up without anyone editing the driver.

Wrap the driver's own typed helpers — `read_i16`, `read_u32_be` and the like —
around `probe_read` rather than giving each its own `pcall`. That fixes every
call site at once and leaves one place to reason about.

### Check local changes and Sourceful pull requests

```bash
make absent-register-report ID=example
```

It takes every register your driver reads, makes that one stop answering, and
watches ten polls. A line ending `SETTLED 0` with `EMITTED` above zero is the
outage: the driver decided it can live without the register and then went on
paying for it.

`drivers/tests/test_absent_register_settles.py` holds every driver to this.
A new driver must be clean. The drivers that already carried this debt when it
was first measured are listed in `absent-register-baseline.json`, and that file
may only shrink.

## The same rule for writes

A device can refuse a write as easily as it can fail a read, and one path
writes without anyone asking: `driver_default_mode()`. The host calls it on
lease expiry, on the telemetry watchdog, on shutdown. Nothing there can say no,
so a driver that writes whatever the device answers goes on writing for the
life of the session, one log line per tick.

Count refusals the way you count missed reads, and stop:

```lua
local WRITE_ATTEMPTS = 3
local write_failures = 0

local function block_worth_writing()
    return write_failures < WRITE_ATTEMPTS
end

local function note_write(err)
    if err == nil or err == "" then
        write_failures = 0   -- one success proves the register is there
    else
        write_failures = write_failures + 1
    end
end
```

Three rather than one, for the same reason as reads: a busy bus is not proof.
The count lives in the process, so a restart always tries once — which is what
the startup reset is for. A single success clears it, so firmware that gains
the register is picked up without waiting for a restart.

Do not gate this on the model instead. The device can be holding a state your
driver did not set — a container that died mid-command, an older driver
version, another EMS on the same bus — and a model label tells you nothing
about that. Whether the device took the write does.

Once it has given up, report the default as held rather than failed. A
permanent `false` has the watchdog escalate against a device that was never
under control.

That last rule is for a device FTW never steered: a register that is not
there, a block another EMS owns. It does not hold for a device FTW did
command in this run, such as a charger it set to 16 A. Core reads `true` (or
nothing) from `driver_default_mode` as "stood down": it unblocks control and
stops retrying. So once the driver has written, a stand-down the device
refuses returns `false`, and the driver tries the write again no more than
once a minute, returning `false` in between. The write rate stays bounded,
the first write that holds returns `true`, and until then Core keeps the
device marked as out of its hands.
`zaptec_cloud` is the worked example.

```bash
make refused-write-report ID=example
```

`drivers/tests/test_refused_write_settles.py` holds every driver to this, with
`refused-write-baseline.json` recording what already shipped. `sungrow` is the
worked example, and the only one clean when this was first measured.

## A read-only driver that has to ask

A read-only driver from the signed channel cannot write, in any phase. Two
kinds of request only ask to read, and a driver may declare them:

- A cloud driver that has to sign in before it can read names its sign-in
  paths in its `DRIVER` table: `auth_post_path`, and `auth_post_paths` for a
  login that posts more than one form. It may POST to those paths and no
  others.
- An MQTT driver whose device reports only while a client asks names its
  read-request topics in its catalog manifest. Venus OS on a Victron GX
  publishes only while it receives `R/<portal ID>/keepalive`:

  ```yaml
  mqtt_read_request_topics: ["R/+/keepalive"]
  ```

  A topic must start with `R/`, Venus's read-request namespace; `+` stands
  for one whole level and `#` is refused. The driver may publish only to a
  matching topic, with at most 1 KiB of payload, and FTW Core allows six such
  requests a minute. Setup measurement mode and fingerprint probes hold them
  as they hold writes. A read request
  needs no write permission, so the signed channel grants none: an FTW Core
  that does not know the field runs the driver read-only and refuses it. The generated
  guard raises an error for any other publish; Core returns its refusal as a
  string, so log it and try again later. Declare only a topic that asks the
  device to report, never one that changes a setting.

## Sign convention

**Positive watts flow into the site.** Every driver, every device, no
exceptions.

| Stream | Positive means |
|---|---|
| `meter` | importing from the grid |
| `pv` | never — generation is always negative |
| `battery` | charging |
| `ev` | charging the car |

Devices disagree with this constantly. Negate at the boundary, in one place,
with a comment recording what the device's own convention was.

## Never fabricate

A zero means *the device told me zero*. It must never mean *I could not read
it*. A fabricated zero flows into a site's energy totals and cannot be told
apart from a real one afterwards.

- A field that did not answer is left out.
- A stream whose defining reading did not answer is not emitted.

## A hybrid inverter may have no battery

The rule above bounds the *reads*. This is what to do with the answer.

*Never fabricate* covers a read that failed. This is the case where nothing
failed: the device is healthy, every register you asked for came back, and the
battery still is not there.

Nearly every hybrid inverter is sold in two configurations — with storage and
without it. Same model number, same firmware, same register map; one site has a
pack on the DC bus and the next has bare terminals. The SG12RT further up is
this same fact arriving as an outage instead of as a wrong number. A PV-only
commissioning is not a fault and not an edge case. It is half the product line.

How the absence reaches you is vendor-specific, and you cannot pick one and
assume the rest:

- the ESS registers stop answering at all (Sigenergy)
- they answer, with a plain zero
- they answer with a not-present sentinel — `0xFFFF`, `0x7FFFFFFF`, NaN.
  `sma` and `solis` already carry helpers for exactly this
- the read comes back a Modbus exception

**The rule.** Fill each battery field only from a register that answered, and
emit the `battery` DER only when at least one of them did.

```lua
local battery = {}
if bat_regs then battery.w   = decode(bat_regs) end
if soc_regs then battery.soc = decode(soc_regs) end

if bat_regs or soc_regs then
    host.emit("battery", battery)
end
```

Three things this is not:

- **Not a model-number check.** The same model code covers both
  configurations, and a hybrid shipped under a device-type code you have not
  been taught still has to work. The device knows. Read it.
- **Not a config flag.** `skip_battery` and friends are a reasonable
  *override* for a dev rig, but they are the wrong primary mechanism: they
  only work when somebody already knew to set them, and the site nobody told
  the driver about is exactly the one that reports wrong. Detect first, and
  let config override.
- **Not a `ders` change.** `ders` says what the driver can produce, not what
  one site has. Leave `battery` in it — it also reaches the signed artifact,
  so removing it costs a version for nothing.

**Why a zero is worse than silence here.** `soc = 0` does not read as "no
battery". It reads as an empty pack that can absorb charge — so the planner can
dispatch against storage that is not installed, and every resulting write lands
on a register the plant does not implement. It is also indistinguishable from a
real pack that has just run flat, so nothing downstream can separate the two
afterwards.

A screen of the catalog when this was written: 24 drivers emit both `pv` and
`battery`, and 20 of them emit the battery DER with no guard on whether any
battery register answered. Two of those 20 (`ferroamp`, `zap`) gate it on
configuration or on API discovery instead — better than nothing, still not
detection. The rest default their fields to zero and emit regardless; that was
spot-checked by hand on `goodwe`, `growatt`, `kostal`, `huawei` and `foxess`.
`sigenergy` 1.1.3 is the worked example of the fix.

## Numbers

Two bugs have shipped here that both look like nothing:

**Splitting 32-bit values.** Combine two registers into one 32-bit word and the
sign flips on a build where Lua integers are 32 bits — `0x80000000` is itself
negative there. Twelve drivers had this. Work on the 16-bit halves; the
blueprint shows how.

**Taking the largest float for a reading.** A float register without a value
can hold NaN, infinity or float32's largest value, 3.4e38. Refuse all three in
the decoder, on the raw float, before you scale it. The blueprint's
`decode_f32_be` refuses everything from 2^40, about 1.1e12, up.

Do not look for infinity after scaling, as this guide once said. FTW and
Blixt L1 have 64-bit numbers, so 3.4e38 times 1000 is a plain number there and
a meter reads 3.4e41 W. It is infinity only where floats are 32-bit, as in
`./lua55`, so such a check passes the tests here and fails on a box. Run a
float test with both number types: parametrize it with `LUAS` from
`drivers/tests/conftest.py`.

## Host API

The full list is in [`spec/host-api-profile.json`](../spec/host-api-profile.json),
enforced by `tools/host_api_check.py`.

FTW and Blixt L1 spell some functions differently — `modbus_write` against
`write`, `millis` against `now_ms`. **Both are correct.** Each is the real API
of a shipping host. FTW accepts both, through aliases added in about thirty
lines, so use either. Blixt L1 runs its own drivers, not these; the drivers
here that came from it keep its spelling.
What no host can rescue is a call to a name that exists nowhere, which is the
one thing the check enforces.

**Arithmetic is not a host service.** A float decoder or a scale factor lives
in your driver, because it is maths, not I/O. Thirty-five drivers once called
decode helpers that existed only in the test mock — they passed every test here
and would have failed on hardware.

**The sandbox removes** `require`, `dofile`, `load`, `os`, `io` and `debug`. A
driver is one self-contained file. Helpers get copied between drivers rather
than shared, and that is the accepted cost of the guarantee.

## Adding your driver

```bash
cp blueprint/BLUEPRINT.lua drivers/lua/mydevice.lua
```

Then write `manifests/mydevice.yaml`. The manifest and the driver's own
`DRIVER` table must agree on the version; `make bump-driver ID=mydevice` moves
both.

### Record what you decoded it from

A driver is only ever as current as the vendor document it was written from,
and that document does not hold still. A register renumbered, a parameter
added, a scale corrected in a new revision — none of it announces itself. The
driver goes on decoding the old map and reporting a plausible wrong number,
and it is a human noticing on a real site months later that ends it.

So record the documents you worked from, at the most durable URL you can find:

```yaml
upstream_docs:
  - url: "https://www.nibe.eu/webdav/files/myuplink_changelog/nibe-n.pdf"
    title: "NIBE S-series myUplink register/parameter changelog"
    kind: changelog
    url_stability: stable
```

Only `url` is required. `kind` is one of `changelog`, `register_map`,
`manual`, `api_docs`, `firmware_notes`, `other`. `url_stability` says how much
a broken link means — `committed` (the vendor promises the URL is permanent),
`stable` (stable in practice), `volatile` (dated or versioned links that
rotate), `unknown`. `spec/manifest-v2.md` has the full field reference.

`.github/workflows/watch-upstream-docs.yml` fetches each URL weekly and opens
a tracking issue when a document changes or disappears, so the driver gets
re-read against the new material rather than quietly falling behind. It is
descriptive metadata only: it never reaches `index.yaml` and changes nothing
about how the driver installs or runs. `make watch-upstream-docs` runs the
check locally without touching the baseline.

Two things it cannot do. A document behind a login or a vendor portal is not
fetchable — put that reference in a comment in the driver instead, where it
still tells the next reader where to look. And detection is a hash of the
bytes, so a rebuilt PDF can flag a change that isn't one; a flagged document
is a prompt to look, not proof the registers moved.

Only drivers that declare the field are watched. A driver with no entry is one
nobody will be warned about.

```bash
make test-driver ID=mydevice
make check
```

`make check` regenerates `index.yaml`, `devices.yaml`, `support-status.json`
and the manifest hashes. Commit what it produces — it fails if those are stale.

## A car says where it is plugged in

A vehicle driver can help FTW tell which car is on a charger. Emit
`plugged`, and when the source knows them, `plugged_since_ms` and `at_site`
or `site_distance_m`. The fields are in
[`spec/host-api.md`](../spec/host-api.md#vehicle-ftw).

- **Date only what you saw happen.** Send `plugged_since_ms` only when the
  source reads the cable at least every 30 seconds. A car read every few
  minutes shows a plug-in minutes late, and FTW would match it to the wrong
  charger or to none. A value the driver saw at its first reading, or one a
  broker redelivers after a reconnect, has no known time: leave it out.
- **Prefer the source's own idea of home.** A Home Assistant zone or a
  TeslaMate geofence gives `at_site`. Measuring against
  `host.site_location()` is the fallback: that position is a weather pin.
- **Keep the coordinates in the driver.** Emit only `site_distance_m`,
  rounded to the metre.
- **Unknown is not false.** A cable state or a place the source does not
  know is `nil`. A wrong `false` tells FTW the car is somewhere else.
- **No extra reads.** The cable and the place come with the reads the level
  already needs. Never wake a car, or add a billed request, to learn them.
- **A level of 1 % goes as 0.01.** FTW reads a vehicle `soc` of 1 as 100 %.

`home_assistant_vehicle`, `tesla_cloud`, `teslamate_vehicle` and
`vag_vehicle` show the patterns.

## Testing

The harness is at `drivers/tests/lua_harness/`. `host_mock.lua` lets you set
registers, fail specific addresses, and inspect what was emitted:

```lua
host._modbus_registers.input[5016] = {3000, 0}     -- LE: low word first
host._modbus_read_fail_addresses[13020] = "Illegal Data Address"
```

`tests/test_blueprint.py` is a worked example, including the test that matters
most: poll a device repeatedly and assert that failed reads per poll settle to
zero. If they do not, the site goes offline.

**Keep the mock honest.** Every time it has drifted from the real host it has
hidden a real bug — it once implemented decode helpers no host provided, which
is how thirty-five broken drivers passed CI for months. If the host does not
have it, the mock must not either.

## One id and one version

A driver has one id, its file name and catalog name, and one version. Its
`DRIVER` table states both exactly as the manifest does; FTW compares its
bundled copy with the signed channel by them. `make bump-driver ID=<id>`
moves the manifest and the `DRIVER` table together.

### What it measures has its own version

FTW learns a home's load and PV from the meter, PV and battery drivers. When
such a driver's script changes, FTW starts that learning over, because it
cannot tell a retry fix from a changed scale. Weeks of winter learning go with
it.

A meter, PV or battery driver can state what it measures in the `DRIVER`
table:

```lua
  measurement_version = 1,
```

FTW then keys learning on the driver's id and this number instead of the
script's bytes, and keeps what it learned across script changes.

**Raise `measurement_version` whenever the scale, sign or meaning of a
reading changes**: a register read with a new scale factor, an export that
was positive and is now negative, a power that now includes the house load.
Otherwise FTW goes on learning from numbers that mean something else, with
nothing to show it. A fix that leaves every reading as it was keeps the number.
Reviewers check the number on every driver change that touches a reading.

Write it as a whole number on its own line, as above: that is how FTW reads it.
Adding it for the first time starts learning over once. A driver without it
starts over on every change, as before. `make check` rejects any other form.

37 drivers came from FTW in #27; `baselines/ftw/drivers/` records what they
were. All of them have changed since, and the same rules apply to every
driver.

## Control feedback

Optional `host.emit` fields let Core compare commands with device readings in
all modes. They never grant control or replace a safety limit:

- `setpoint_w`: a fresh device register read, in site signs. Do not echo a
  command or emit zero when the read fails.
- `control_power_w`: fresh measured power at the command's boundary, in site
  signs. Pixii uses AC power here and retains DC power in `w`.
  Set `control_power_available=false` when that measurement fails, so Core
  cannot fall back to DC and claim a response.
- `control_power_observed_at`: the power source's RFC 3339 timestamp. Keep it
  unchanged when a cloud poll returns the same observation. Control checks
  must not treat a new HTTP reply as a new physical sample. If power or its
  required source time is missing, set `control_power_available=false`.
- `control_power_confirmed`: set it only when the source records power on
  change and this poll shows the source still hears from the device, as with
  Easee's cloud. Core then treats the unchanged value as current when it
  arrives. Never set it for a cache that may have lost the device.
- `device_limit_a`: the charger's own configured current ceiling, separate
  from the dynamic offer in `max_a`. `device_limit_age_s` is time since the
  successful settings read. Failed reads must not reset its age. Core stops
  treating it as a current limit after two minutes.
- `current_limit_a`: the current per phase the charger lets the car take
  now, while the car charges and that current is below the host's last
  order, which the charger reads back. Set it only from a value that
  answers that order: one the charger reported at or after it took the
  order, or any once the order has stood long enough for the value to
  move. Leave it nil otherwise.
- `current_limited_by`: `"load_balancer"` when the charger's own load
  balancing sets `current_limit_a`, shown by an allocation that is below
  the order and explains the limit. Leave it nil when the cause is not
  shown. An older vendor reason code is not proof of a cause. Core says
  the car is limited only when its measured power also falls short.
- A start held by load balancing: while the car draws nothing and the
  charger reads back an order of at least 6 A, set `current_limit_a` to the
  current the load balancing allows and `current_limited_by` to
  `"load_balancer"` when that current is below 6 A, the least a car charges
  on. Use the same evidence rule. Core then shows a wait of up to 15 minutes
  instead of a failed start, and reports a start still missing after that.

A device reading makes a response measured, nothing more. Core calls it
confirmed only when an identified, separate site meter shows a matching
measured change. Driver output must never claim independent confirmation
from another field of the same sensor.

A meter may report `power_origin="external_meter"` when its documented
register map reads a separate physical site meter through the inverter and
that meter is present: a meterless install must not claim it.
This identifies the sensor, not a separate network connection. Never use it
for power calculated from the inverter's own battery, PV or load readings.
Use `power_origin="derived"` for such calculated meter values. Failed reads
must set `control_power_available=false`; sensor identity alone cannot
confirm a command.

### Effective EV pilot evidence

`pilot_a` is the current physically signalled to the vehicle, including zero;
`dynamic_limit_a` is the separately read back dynamic setting. Keep `max_a`
for older hosts. `pilot_observed_at` is the vendor RFC 3339 value-change time;
`pilot_confirmed_at_ms` is the Unix-millisecond time a successful REST read or
stream update confirmed that specific value (zero when unavailable). Do not
refresh that confirmation merely because another observation or poll arrived.
An unchanged old source value may still be confirmed by a new read. A missing,
invalid, future-dated or unconfirmed pilot must not explain a control failure.

### What a battery can do now

Core judges a battery against what it can do now, not only against the order.
A battery that gives 4.3 kW of a 5 kW order because its BMS allows no more is
limited, not out of control. Report these when the device has them, with the
canonical names from `spec/host-api-profile.json` where one exists, and leave
each one out when its read fails:

- `temperature_C` on `battery` (the catalog's older `temp_c` means the same):
  the battery's temperature in °C as its BMS reports it. Use the pack or
  module value, never the inverter's heatsink.
- `available_charge_W` and `available_discharge_W` on `battery`: the most the
  battery will take or give now, in positive watts, as the BMS or inverter
  reports it. 0 means the device does not allow it now, for example charging
  below 0 °C. When the device reports amps, multiply by the battery voltage
  read in the same poll; without a fresh voltage, leave the watts out.
- `available_import_W` and `available_export_W` on the `inverter` stream: how
  much more the inverter will take from or give to the grid now, when the
  device reports that headroom.
- `device_state` on `battery`: `"standby"` or `"starting"` while the device
  reports that it is not running and so cannot follow an order. Leave it out
  while it runs. This key is FTW's own; @srcful/data-models has none yet, so
  it is allowed in `drivers/tests/test_emit_fields.py` rather than listed as
  canonical in the profile. Core uses it to say why a battery gives nothing.

Only a live value belongs in an `available_*` field: one that moves with
temperature, charge level or the BMS's own state. A rating, a configured
ceiling or a register the driver writes itself is not one. When the vendor's
document does not say which a register is, say so in a comment and in the
pull request.

Drop a temperature outside -40 to 100 °C and a power outside 0 to 100 kW.
A register that did not answer is left out, never sent as zero. A
battery temperature of 0 from a failed read looks like a cold battery. In
November 2026, `huawei`, `goodwe`, `solis`, `sofar` and `victron` started their
battery temperature at 0 and emitted it whether or not the read answered.

Emit the same numbers with `host.emit_metric` so they reach history:
`battery_temp_c`, `battery_available_charge_w`, `battery_available_discharge_w`,
and, when the device reports them, `battery_cell_temp_min_c`,
`battery_cell_temp_max_c`, `battery_charge_limit_a` and
`battery_discharge_limit_a`. The inverter's own temperature goes in
`inverter_temp_c`.

### Grid state

A hybrid inverter with a backup switch keeps the house on its battery when
the grid goes. Report that as `grid_state` on the `inverter` stream:
`"on_grid"` or `"off_grid"`. This key is FTW's own, like `device_state`;
@srcful/data-models has none yet.

Report it only from a vendor status register the driver read in this poll,
and leave it out when the read failed or the value does not say. Never
derive it from grid voltage, frequency or power: an inverter in backup mode
forms its own grid, with normal voltage and frequency. Send each poll as
read; Core debounces it and decides what to do while off grid. Record which
register and bit you decode and where the meaning comes from, and say when
it has not been seen through a real grid cut on the hardware.

### The battery's own charge ceiling

Some batteries stop charging below 100 % at a limit of their own. When the
device reports that limit on the same scale as `soc`, send it as
`max_soc_fract` on `battery`, 0..1. It is the name @srcful/data-models gives a
battery's own maximum SoC. Core plans and dispatches to the lower of it and
its own ceiling. Leave it out when the read fails or the value is below 50 %,
which Core takes as a misread. Never rescale `soc` to make the limit read as
100 % unless the vendor documents that mapping. `pixii` is the worked example.
