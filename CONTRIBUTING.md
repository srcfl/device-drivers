# Contributing device drivers

Sourceful maintains this repository. External PRs are welcome, preferably
based on [issues](https://github.com/srcfl/device-drivers/issues) with device
needs, bugs, protocol sources and hardware evidence. Small fixes need no
separate issue. Broad ideas may start as short Markdown PRs in the PR
description or relevant maintained docs; mark proposed behaviour as proposed.
Keep agent scratch notes and task breakdowns out of the repository.

Work is agentic first: state the problem, scope, reproducible test steps and
actual results so people and agents can assess and continue it. Check agent
output before submitting it. For device behaviour, include model, firmware
and hardware results before merge. State missing hardware tests and keep the
PR as a proposal or draft until they are done. Simulators do not prove
physical support. Docs need no hardware tests. Control keeps its separate
acceptance gates below.

Keep PRs focused on one driver or contract change. Local adaptation and PRs
grant no release, signing or activation authority. Fredrik owns FTW's
direction in [the shared vision](https://github.com/srcfl/ftw/blob/master/VISION.md);
Sourceful reviews and maintains changes under the existing license.

## Contributor License Agreement

Before your first pull request is merged, read the
[Contributor License Agreement](CLA.md) and sign it by posting this comment on
the pull request:

    I have read CLA.md and I sign it.

That comment is your signature. You sign once, for this repository and the
other Sourceful repositories that use the agreement, such as
[`srcfl/ftw`](https://github.com/srcfl/ftw). You keep your copyright. The
agreement also lets Sourceful offer the drivers on other terms, for example to
a partner, and Sourceful promises to keep your contribution available under an
open source license. Sourceful's own staff need not sign.

If you contributed before the agreement, post the same comment on one of your
own pull requests here, merged or not. Your signature then covers those
contributions too.

The agreement replaces the Developer Certificate of Origin sign-off that this
repository asked for until December 2026. Commits no longer need a
`Signed-off-by` line.

## License of contributions

Contributions to this version use GNU AGPL v3 only with the Energyplan
combination permission in LICENSE, including that permission. Preserve
third-party licenses and notices. See [LICENSING.md](LICENSING.md).

## Start a driver

```bash
git checkout -b add-example-meter
make new-driver ID=example PROTOCOL=modbus KIND=meter
```

The generated driver is read-only and comes with its manifest. Edit the
generated files rather than creating a second manifest elsewhere.

Every driver must:

- declare `DRIVER` metadata whose id and version match its manifest;
- implement `driver_init`, `driver_poll`, `driver_cleanup` and a safe
  `driver_default_mode` when control is later added;
- translate vendor signs at the driver boundary;
- report make and serial as soon as stable identity is known;
- stop emitting cached data when it becomes stale;
- request only the network and device permissions it needs;
- avoid credentials, private keys and site data in code, fixtures and docs.

Power uses one convention above the driver boundary:

- meter import is positive and export is negative;
- PV generation is negative;
- battery and vehicle charge are positive and discharge is negative.

## Change an existing driver

Raise the version whenever the Lua source changes. A version names a set of
bytes that runs on hardware, so shipping two different drivers under one
version leaves a site with no way to say which one it has.

Raise it too when a manifest field the signed channel publishes changes, even
though no Lua moved. The channel signs source and metadata as one artifact, so
`ders`, `protocol` and the `manufacturer` and `model_family` of a
`tested_devices` entry all reach the published bytes. Changing one under a
version already released fails with `changed artifact needs a higher version`.

The `signed channel accepts this tree` check answers that on every pull
request, against the manifest the channel has actually published. To ask it
yourself:

```bash
gh release download drivers-beta --repo srcfl/device-drivers \
  --pattern manifest.json --dir /tmp/ftw
FTW_DRIVER_SIGNING_PUBLIC_KEY=MX+j27UBkyM099hTyJlmMLK9qlTTDUJsaK/vH12fFKc= \
  uv run --extra package python tools/ftw_repository.py check-versions \
  --previous-manifest /tmp/ftw/manifest.json --key-id ftw-drivers-2026-01
```

It signs nothing and needs no secret. It names every driver that has to move
and the command that moves it. Because it compares against the published
channel rather than against `main`, a `main` that is itself unpublishable
fails this check on unrelated pull requests too — that is the breakage
surfacing, and it clears when `main` is fixed.

```bash
make bump-driver ID=example LEVEL=patch
```

That moves the version in `manifests/example.yaml` and, when the driver
declares one, in its `DRIVER` table. It then refreshes `index.yaml`,
`devices.yaml` and the support status. Use `LEVEL=patch` for a fix that keeps
the same registers and fields, `LEVEL=minor` for new telemetry, and
`LEVEL=major` when a host or an operator has to do something differently.

Add a `CHANGELOG.md` entry under `[Unreleased]` in the same pull request.

`sha256` and `size_bytes` in a manifest are derived, never typed:

```bash
make sync-manifests
```

`make check` runs the same command and fails on any difference, so a manifest
cannot claim bytes the driver does not have.

## Go back to an older driver

`driver-history.json` records every version this repository has published:
the source SHA-256, the size, the commit that first carried it and the date.
To recover an exact past driver, look up the version and read that commit:

```bash
python3 -c "import json;print([e for e in json.load(open('driver-history.json'))['drivers']['sungrow']])"
git show <commit>:drivers/lua/sungrow.lua > sungrow-1.2.0.lua
```

The file is append-only. A recorded version describes bytes already running
somewhere, so `make check` fails if an entry is rewritten or dropped. Publish
a new version instead of changing an old one.

Maintainers record newly published versions at release:

```bash
make history
```

## Validate locally

```bash
make bootstrap
make test-driver ID=example
make check
```

The FTW release build turns each source file into a signed, read-only Lua
artifact. The channel includes the full catalog and checks every generated
artifact against the FTW v1 lifecycle and host API. A merged source change
reaches the channel only after the signed release workflow passes; the same
run promotes it from `drivers-beta` to `drivers-stable`.

## Pull request evidence

State:

- device make, model and relevant firmware;
- protocol documentation or register source;
- values compared between the device, its vendor UI and a site meter;
- offline, reconnect and stale-data behavior;
- which parts were tested on hardware;
- known limits or missing functions.

Do not post credentials, full configuration, serial numbers, private addresses
or energy history from a real site.

New drivers use the `community` evidence tier. That tier states the current test
and support evidence; it does not mean the public repo is unofficial or
unmaintained. A maintainer may promote a driver only after the stated review
and hardware checks. Control support always uses a separate change and cannot
rely on community-tier review alone.
