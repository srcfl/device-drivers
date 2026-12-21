# Manifest V2 Format

Each driver has a YAML manifest in `manifests/` that describes its metadata, capabilities, and tier.

## Fields

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | Driver name, must match filename (e.g., `sungrow` → `sungrow.yaml`) |
| `version` | string | Yes | Semantic version (`X.Y.Z`) |
| `tier` | string | Yes | One of: `core`, `community`, `oem` |
| `author` | string | Yes (core) | Author name or organization |
| `protocol` | string | Yes | `modbus`, `mqtt`, `serial`, `standalone`, or `""` |
| `connectivity` | string | Yes | `local` or `cloud` — where the driver talks while running |
| `setup` | list | No | What a human must obtain before it connects (see below) |
| `ders` | list | Yes | DER types the driver covers (see below) |
| `control` | bool | Yes | Whether FTW can command the device through this driver: `driver_command` writes to it and the `DRIVER` table does not declare `read_only = true`. A stub that only refuses is `false` and declares `read_only` |
| `tested_devices` | list | No | Devices tested against (see below) |
| `upstream_docs` | list | No | Vendor reference documents to watch for register/protocol changes (see below) |
| `mqtt_read_request_topics` | list | No | For a read-only MQTT driver: the topics it may publish read requests to, such as `R/+/keepalive`. FTW lets the driver publish to these topics only; they grant no write permission (see `docs/WRITING-A-DRIVER.md`) |
| `min_host_version` | string | No | Minimum gateway firmware version required |
| `size_bytes` | int | Yes | Size of the `.lua` file in bytes |
| `dkb_id` | string | No | Corresponding Hugin DKB device profile ID |
| `sha256` | string | No | SHA256 hash of the `.lua` file |
| `signature` | string | No | Ed25519 signature (core tier only) |
| `bytecode_sha256` | string | No | SHA256 hash of the compiled `.luac` bytecode |
| `bytecode_signature` | string | No | Ed25519 signature of the bytecode hash |
| `bytecode_size` | int | No | Size of the `.luac` bytecode file in bytes |
| `changelog` | string | No | Version-specific release notes |

## Connectivity and Setup

`protocol` names a transport, which does not answer the two questions an owner
asks first. `nibe_local` and `myuplink` are both `protocol: http` and both read
a NIBE heat pump, and they are opposites: one reads the pump over the LAN, the
other reads NIBE's cloud.

`connectivity` says where the driver talks while it is running.

| Value | Meaning |
|-------|---------|
| `local` | Talks only to the device or a broker on the local network. Keeps working with the internet unplugged |
| `cloud` | Talks to a vendor service over the internet. No internet, no telemetry |

`setup` says what a human must obtain **once**, and from whom, before the
driver can connect at all — which is a separate question, because a driver can
be `local` and still need a manufacturer to unlock the interface first.

| Value | Meaning |
|-------|---------|
| `none` | Nothing beyond reaching the device on the network |
| `device_screen` | Enabled on the device's own display or keypad |
| `device_ui` | Enabled in the device's own local web interface |
| `vendor_app` | Requires the manufacturer's phone app |
| `vendor_portal` | Requires an account, API key or OAuth app from the vendor |
| `installer` | Requires installer-level access or a service partner |
| `vendor_approval` | The manufacturer must enable it for this site on request |
| `bridge` | Requires separate hardware or firmware in between |

An **absent** `setup` means nobody has recorded one. It does not mean there is
nothing to do, and the catalog page renders it as "Not recorded" rather than
"Nothing to set up". Only `setup: [none]` claims a device needs nothing but an
address, so state it only when that has been confirmed. `none` cannot be
combined with another value.

`bridge` is for a translator that is not the device and not the vendor's own
gateway product: a HeishaMon board, OpenDTU, an ESPHome build, TeslaBleHttpProxy,
a serial-to-Ethernet bridge. A vendor gateway the customer buys as part of the
system — the Sourceful Zap, a Ferroamp EnergyHub — is the device, not a bridge.

Neither field reaches the signed driver artifact: `ftw_repository._load_channel`
copies an explicit allowlist (`ders`, `protocol`, `manufacturer`, `model_family`
and the `DRIVER` table) into the published metadata, and these two are not in
it. So correcting one does **not** need a version bump, unlike the fields listed
in CONTRIBUTING.

### The words for that step: `setup_hint`

`setup` names who to ask. The `DRIVER` table may also say what to switch on, in
one sentence an owner can follow:

```lua
setup_hint = "Ask your installer to set Modbus TCP on the SDongle to Enable (unrestricted) in FusionSolar.",
```

- Use the device's own menu words, from the vendor's manual or the driver's
  notes, and name the source in the pull request.
- One sentence, ending with a full stop, at most 140 characters.
- One double-quoted string on one line, with no double quote or backslash
  inside. FTW Core reads the field with a pattern that stops at the first
  double quote.
- Leave it out when the device needs nothing switched on, or when no vendor
  document states the step.

FTW shows the hint on the device card and when a connection test fails. It sits
in the `DRIVER` table, so the signed artifact's header carries it, and a change
to it needs a version bump. `make check` enforces the form
(`manifest_parser.setup_hint`).

### The ports a device answers on: `ports`

When FTW looks for devices it finds an open port and asks drivers what is
behind it. The `DRIVER` table may name the TCP ports the driver's device
answers on, and FTW then asks the driver about those ports only:

```lua
ports = { 502, 6607 },
```

- Name every port the device is known to answer on, the port in
  `connection_defaults` among them, and name the source in the pull request.
- One table of whole numbers on a line of its own, at the top of the `DRIVER`
  table and not inside `connection_defaults`. FTW Core reads the field with a
  pattern anchored at the start of a line.
- Each port once, 1 to 65535, at most 8.
- Leave it out when the device answers on one port. A driver that names none
  is asked about the port in `connection_defaults`, or 502 for Modbus.

`ports` decides which drivers a look for devices asks. It does not change the
port a device is set up with, which stays `connection_defaults.port`. It sits
in the `DRIVER` table, so the signed artifact's header carries it, and a
change to it needs a version bump. `make check` enforces the form
(`manifest_parser.discovery_ports`).

### The Unit IDs a device answers on: `unit_ids`

A Modbus device answers on one Unit ID. A look for devices asks a driver on
the one in `connection_defaults`, or on 1. Where the device may be on
another, the `DRIVER` table names them all, and FTW asks the driver on each:

```lua
unit_ids = { 1, 3 },
```

- Name every Unit ID the device is known to answer on, the one in
  `connection_defaults` among them, and name the source in the pull request.
- One table of whole numbers on a line of its own, at the top of the `DRIVER`
  table and not inside `connection_defaults`, as for `ports`.
- Each Unit ID once, 1 to 255, at most 8. Every one costs a look a read, and
  a wait against a device that says nothing to a Unit ID that is not its own.
- Leave it out when the device answers on Unit ID 1 alone. A device on one
  other Unit ID names that one: the signed artifact's header carries
  `unit_ids` and not `connection_defaults`.

The device is set up on the Unit ID it answered on. `unit_ids` does not
change the Unit ID a device added by hand starts with, which stays
`connection_defaults.unit_id`. It sits in the `DRIVER` table, so the signed
artifact's header carries it, and a change to it needs a version bump.
`make check` enforces the form (`manifest_parser.discovery_unit_ids`).

## DER Types

`ders` states which kinds of distributed energy resource a driver covers.

| Value | Device |
|-------|--------|
| `pv` | Solar PV |
| `battery` | Battery storage |
| `meter` | Electricity meter |
| `ev` | EV charger |
| `v2x_charger` | Bidirectional (V2X) charger |
| `heatpump` | Heat pump |
| `vehicle` | Vehicle |

It describes **the device, not the emit function used to report it.** A driver
that reports a heat pump only through `host.emit_metric`, without ever calling
`host.emit("heatpump", …)`, still declares `heatpump`: the field is how the
catalog files a driver, and an owner looking for their pump searches by the
device they own. Declaring the empty list files a driver under nothing, so it
cannot be found by device type at all — that is for a driver which genuinely
covers no DER, not for one whose telemetry is metrics-only.

`ders` reaches the signed artifact as its `capabilities`, so changing it changes
the published bytes and requires a version bump like any other source change.

## Tested Devices

The `tested_devices` list describes the device models a driver has been verified against.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `manufacturer` | string | Yes | Manufacturer name (e.g., `"Huawei"`) |
| `model_family` | string | Yes | Product line or model family (e.g., `"SUN2000"`) |
| `variants` | list | No | Specific model numbers tested (e.g., `[SUN2000-10KTL-M1]`) |
| `regions` | list | No | Regional variants (e.g., `[EU, CN, INT]`) |
| `firmware_versions` | string | No | Firmware compatibility info (free text) |
| `min_driver_version` | string | No | Minimum driver version required for this model family (semver) |
| `notes` | string | No | Caveats, known limitations, or special behavior |

A driver may list multiple `tested_devices` entries if it supports devices from different manufacturers or distinct model families.

## Upstream Docs

A driver decodes a device by following the vendor's own reference material: a
register map, a Modbus map, a parameter/changelog PDF, an API reference. When
that material changes upstream — a register renumbered, a parameter added — the
driver may silently fall out of date. `upstream_docs` records those documents at
a **semi-persistent URL** so a watcher can poll them and flag the driver for
review when the source moves, instead of a human noticing months later.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `url` | string | Yes | Semi-persistent `http(s)` URL of the document to watch |
| `title` | string | No | Human-readable label (e.g., `"NIBE S-series register changelog"`) |
| `kind` | string | No | One of: `changelog`, `register_map`, `manual`, `api_docs`, `firmware_notes`, `other` |
| `url_stability` | string | No | How durable the URL is: `committed`, `stable`, `volatile`, `unknown` (default) |

`url_stability` records whether the URL can be trusted to stay put:

- `committed` — the manufacturer documents or promises the URL is permanent;
- `stable` — stable in practice, with no explicit promise;
- `volatile` — known to rotate (dated or versioned links);
- `unknown` — not assessed (also the default when the field is absent).

The watcher uses it to weigh a broken link: a `committed` or `stable` URL going
missing is a real signal that the document moved and the driver may be following
a source that no longer exists, whereas a `volatile` one breaking can be routine.

A driver may list multiple `upstream_docs` entries — for example a register map
and a separate changelog. The field is descriptive metadata only: it is not
copied into `index.yaml` and never affects how a driver is installed or run.
It is consumed by `tools/check_upstream_docs.py` and the `watch-upstream-docs`
workflow, which fetch each URL, diff it against `upstream-docs-state.json`, and
open a tracking issue when a watched document changes or disappears.

```yaml
upstream_docs:
  - url: "https://www.nibe.eu/webdav/files/myuplink_changelog/nibe-n.pdf"
    title: "NIBE S-series myUplink register/parameter changelog (nibe-n.pdf)"
    kind: changelog
    url_stability: stable
```

## Example

```yaml
name: "sungrow"
version: "1.1.0"
tier: core
author: "Sourceful Labs AB"
protocol: modbus
connectivity: local
ders: [battery, meter, pv]
control: true
tested_devices:
  - manufacturer: "Sungrow"
    model_family: "SH-RT"
    variants: [SH5.0RT, SH6.0RT, SH8.0RT, SH10RT]
    regions: [EU]
    firmware_versions: ""
    notes: ""
min_host_version: "2.0.0"
size_bytes: 6968
dkb_id: "sungrow_sh_rt"
sha256: "abc123..."
signature: ""
bytecode_sha256: ""
bytecode_signature: ""
bytecode_size: 0
```

## Versioning Policy

Drivers follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html) (MAJOR.MINOR.PATCH):

- **PATCH** (`1.0.0` → `1.0.1`): Bug fixes, register corrections, improved error handling
- **MINOR** (`1.0.0` → `1.1.0`): New features, new tested devices, new DER support, added model variants
- **MAJOR** (`1.0.0` → `2.0.0`): Breaking changes (protocol change, config format change, removed DER support)

Version changes must be accompanied by a `CHANGELOG.md` entry under `[Unreleased]`.

## Validation Rules

1. `name` must match the YAML filename (without extension)
2. `version` must be valid semantic versioning
3. `tier` must be one of the three valid tiers
4. `protocol` must be a known protocol or empty string
5. All entries in `ders` must be valid DER types
6. `connectivity` must be `local` or `cloud`
7. `setup`, when present, must be a non-empty list of valid values, and `none` must stand alone
8. `size_bytes` must be non-negative
9. `core` tier drivers must have an `author`
10. Every manifest must have a corresponding `.lua` file in `drivers/`
11. `tested_devices` entries must have `manufacturer` and `model_family`
12. `upstream_docs` entries must have an `http(s)` `url`; `kind` and `url_stability`, when present, must be known values
13. `mqtt_read_request_topics`, when present, must be a non-empty list on an `mqtt` driver with `control: false`. Each topic starts with `R/`, Venus's read-request namespace, and is at most 256 bytes of printable ASCII without spaces; `+` is a whole level; `#` is refused

## Migration from V1

V1 manifests were JSON files with fields: `name`, `protocol`, `ders`, `control`, `size_bytes`.

V2 adds: `version`, `tier`, `author`, `tested_devices`, `min_host_version`, `dkb_id`, `sha256`, `signature`.

V2.1 extends `tested_devices` with: `model_family` (replaces `model`), `variants`, `regions`, `firmware_versions`, `notes`.

V2.2 adds bytecode fields: `bytecode_sha256`, `bytecode_signature`, `bytecode_size` for Lua 5.5.0 compiled bytecode.

V2.3 adds `upstream_docs`: an optional list of vendor reference documents (`url`, `title`, `kind`, `url_stability`) to watch for register/protocol changes.

V2.5 adds the optional `mqtt_read_request_topics`: the read requests a read-only MQTT driver may publish.

V2.4 adds `connectivity` (`local`/`cloud`) and the optional `setup` list: where a driver talks while it is running, and what a human must obtain once before it can connect at all. `connectivity` is required, so every manifest carries it.

Use `tools/migrate_manifests.py` to convert V1 JSON → V2 YAML.
