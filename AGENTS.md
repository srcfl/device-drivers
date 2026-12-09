# Device driver guide

This public repo is the only editable source for FTW's device drivers. It
publishes FTW's signed driver channel from reviewed commits on `main`. Read
[CONTRIBUTING.md](CONTRIBUTING.md) and
[docs/WRITING-A-DRIVER.md](docs/WRITING-A-DRIVER.md) before writing a driver.

## Evidence

- Support mixed makes and generations with explicit model and firmware
  evidence. Report identity, reliable readings, known limits and structured
  command results, so Core can tell read support from control support.
- A catalog entry or a simulated response does not prove physical control.
  A control path stays `verification_status = "experimental"` until an owner
  reports it working on real hardware; record that report in the manifest's
  `tested_devices`.
- Heat telemetry helps planning first. Active tank or hot-water control needs
  its own safety and hardware evidence.
- Local Lua changes grant no signed-channel activation or release rights.

## Boundaries

- Keep API, admin, database and deployment code out of this repo.
- Never add private keys, credentials, production account ids or site data.
  Keep signing keys out of source, logs and build output.
- PR builds stay unsigned. The release workflow signs the channel only after
  a reviewed change reaches `main`. A catalog build never grants activation
  or control authority.
- Keep the existing host contracts in `spec/`.

## Control

- A driver that can command its device ships with control on: people who
  find a charger or battery in the catalog expect FTW to steer it (Fredrik,
  21 November 2026).
- Control needs a safe default mode that settles, bounded writes, structured
  results (`false` when the device refuses) and limits that never exceed what
  Core asked for. Write it from the vendor's documentation and test it with
  the Lua harness.
- A driver that cannot command its device declares `read_only = true` and
  says why in plain words in its `DRIVER` description, for example that the
  vendor offers no control API. FTW and the catalog show that reason to the
  owner.

## Where a driver change lands

A driver can exist in two places. Fix one and leave the other, and a fixed
bug comes back.

1. **`drivers/lua/<id>.lua`** is the catalog driver and the only copy here.
   The signed channel publishes it and FTW bundles it. Every fix starts here.
2. **FTW's `drivers/`** is a recovery snapshot, generated from this repo at
   the commit pinned in FTW's `drivers/BUNDLED_SOURCE.json`. Never edit it
   there; FTW's CI rejects the drift. Merging here does not reach it: someone
   moves the pin and runs FTW's `scripts/sync-bundled-drivers.sh`. Until
   then a box booting offline runs the old driver.

A driver's id is its file name and catalog name. Its `DRIVER` table names
that id and the manifest's version (`tests/test_driver_truth.py`). Change a
version with `make bump-driver`, which moves both.

## Source rules

- Only the driver converts vendor signs.
- Meter import, battery and vehicle charge, and site consumption are
  positive. PV generation, meter export and battery and vehicle discharge are
  negative.
- Report stable hardware identity early.
- Never emit stale cached telemetry as fresh.
- Record the vendor documents a driver was decoded from (register map,
  parameter changelog, API reference) in the manifest's `upstream_docs`, at
  the most durable URL. A weekly watcher opens an issue when one changes or
  disappears. Name a document behind a login in a driver comment instead.

## Check

```bash
make test-driver ID=<id>   # while editing
make check                 # before handoff
```

Write docs in plain English. Add detail only for contracts, safety or
operator steps that code and tests cannot state.
