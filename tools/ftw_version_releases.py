#!/usr/bin/env python3
"""Give every FTW driver version its own GitHub release.

The rolling ``drivers-beta`` and ``drivers-stable`` releases hold every
artifact ever published and run into GitHub's limit of 1000 assets per
release. Each driver version instead gets a release tagged ``<id>-<version>``
(for example ``solis_string-1.1.4``) that holds its artifact, and the signed
channel manifest names that URL. The manifest itself stays at
``drivers-<channel>/manifest.json`` and is signed exactly as before: FTW
fetches the URL the manifest names and checks the signed SHA-256 and size, so
moving an artifact changes nothing about what FTW trusts.

Subcommands, all idempotent and safe to rerun:

* ``probe``: list the per-version URLs that already resolve.
* ``ensure``: upload a candidate publication's current artifacts to their
  per-version releases before its manifest is uploaded.
* ``migrate``: copy artifacts that signed manifests reference (current and
  history) into per-version releases, a bounded batch per run.
* ``verify-remote``: download the current artifacts a signed manifest names
  and check every file against the signed SHA-256 and size.

Nothing here deletes or overwrites a release or an asset.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlparse
from urllib.request import HTTPRedirectHandler, Request, build_opener, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parent))

from ftw_repository import (  # noqa: E402
    MAX_DRIVER_BYTES,
    RepositoryError,
    _artifact_filename,
    verify_manifest,
    version_release_tag,
    version_release_url,
)

API_ROOT = "https://api.github.com"
UPLOAD_ROOT = "https://uploads.github.com"
USER_AGENT = "srcfl-device-drivers-version-releases"
# GitHub asks for at least a second between content-creating requests and
# caps them per minute and per hour; this keeps a batch well under both.
WRITE_SPACING_SECONDS = 1.5
MAX_RATE_LIMIT_WAITS = 6
# GitHub can answer 404 on a public download URL for a minute or more after
# it accepted the upload, so a fresh artifact gets about five minutes.
DOWNLOAD_WAITS = (5, 10, 20) + (30,) * 9


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args: Any, **kwargs: Any) -> None:  # noqa: D401
        return None


_NO_REDIRECT = build_opener(_NoRedirect)


def _entries(manifests: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Every artifact the manifests reference, once per per-version URL."""
    by_url: dict[str, dict[str, Any]] = {}
    for manifest in manifests:
        for driver in [*manifest["drivers"], *manifest.get("history", [])]:
            target = version_release_url(manifest["repository"], driver)
            known = by_url.get(target)
            if known and known["sha256"] != driver["sha256"]:
                raise RepositoryError(f"{target}: two signed hashes for one artifact name")
            by_url.setdefault(target, {**driver, "version_url": target})
    return [by_url[url] for url in sorted(by_url)]


def url_exists(url: str) -> bool:
    """True when the public download URL serves a file (GitHub answers 302)."""
    for attempt in range(4):
        request = Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
        try:
            with _NO_REDIRECT.open(request, timeout=30) as response:
                return response.status == 200
        except HTTPError as exc:
            if exc.code in (301, 302, 303, 307, 308):
                return True
            if exc.code == 404:
                return False
            error: Exception = exc
        except (URLError, TimeoutError) as exc:
            error = exc
        time.sleep(2 * (attempt + 1))
    raise RepositoryError(f"cannot tell whether {url} exists: {error}")


def probe(urls: list[str], workers: int = 16) -> set[str]:
    with ThreadPoolExecutor(max_workers=workers) as pool:
        found = list(pool.map(url_exists, urls))
    return {url for url, exists in zip(urls, found) if exists}


def download(url: str, *, size: int, sha256: str) -> bytes:
    """Fetch an artifact the way FTW does and check it against the signed values."""
    for wait in (*DOWNLOAD_WAITS, None):
        try:
            request = Request(url, headers={"User-Agent": "FTW-driver-repository"})
            with urlopen(request, timeout=60) as response:
                raw = response.read(MAX_DRIVER_BYTES + 1)
            break
        except (HTTPError, URLError, TimeoutError) as exc:
            if wait is None:
                raise RepositoryError(f"GET {url} failed: {exc}") from exc
            time.sleep(wait)
    if len(raw) != size:
        raise RepositoryError(f"{url}: size {len(raw)}, signed {size}")
    if hashlib.sha256(raw).hexdigest() != sha256:
        raise RepositoryError(f"{url}: SHA-256 does not match the signed manifest")
    return raw


class GitHub:
    def __init__(self, repo: str, token: str) -> None:
        if not token:
            raise RepositoryError("GH_TOKEN or GITHUB_TOKEN is required to write releases")
        self.repo = repo
        self.token = token
        self.writes = 0
        self._last_write = 0.0

    def _request(
        self,
        method: str,
        url: str,
        *,
        body: bytes | None = None,
        content_type: str = "application/json",
    ) -> tuple[int, Any]:
        waits = 0
        while True:
            if method != "GET":
                pause = WRITE_SPACING_SECONDS - (time.monotonic() - self._last_write)
                if pause > 0:
                    time.sleep(pause)
                self._last_write = time.monotonic()
            request = Request(
                url,
                data=body,
                method=method,
                headers={
                    "Accept": "application/vnd.github+json",
                    "Authorization": f"Bearer {self.token}",
                    "Content-Type": content_type,
                    "User-Agent": USER_AGENT,
                    "X-GitHub-Api-Version": "2022-11-28",
                },
            )
            try:
                with urlopen(request, timeout=60) as response:
                    if method != "GET":
                        self.writes += 1
                    text = response.read()
                    return response.status, json.loads(text) if text else None
            except HTTPError as exc:
                text = exc.read()
                try:
                    payload = json.loads(text) if text else None
                except ValueError:
                    payload = None
                limited = exc.code == 429 or (
                    exc.code == 403
                    and (
                        exc.headers.get("x-ratelimit-remaining") == "0"
                        or "rate limit" in str(payload).lower()
                    )
                )
                if limited and waits < MAX_RATE_LIMIT_WAITS:
                    waits += 1
                    retry_after = exc.headers.get("retry-after")
                    reset = exc.headers.get("x-ratelimit-reset")
                    if retry_after and retry_after.isdigit():
                        delay = int(retry_after)
                    elif reset and reset.isdigit():
                        delay = max(1, int(reset) - int(time.time()))
                    else:
                        delay = 60 * waits
                    if delay > 900:
                        raise RateLimited(f"rate limited for {delay}s") from exc
                    print(f"rate limited, waiting {delay}s", file=sys.stderr)
                    time.sleep(delay)
                    continue
                if limited:
                    raise RateLimited(str(payload)) from exc
                return exc.code, payload

    def release_by_tag(self, tag: str) -> dict[str, Any] | None:
        status, payload = self._request(
            "GET", f"{API_ROOT}/repos/{self.repo}/releases/tags/{quote(tag, safe='')}"
        )
        if status == 200:
            return payload
        if status == 404:
            return None
        raise RepositoryError(f"{tag}: release lookup failed with {status}: {payload}")

    def ensure_release(self, driver: dict[str, Any], repository: str) -> dict[str, Any]:
        tag = version_release_tag(driver["id"], driver["version"])
        release = self.release_by_tag(tag)
        if release:
            return release
        body = (
            f"FTW driver {driver['id']} {driver['version']}.\n\n"
            f"Artifact: `{_artifact_filename(driver)}`\n"
            f"SHA-256: `{driver['sha256']}`\n"
            f"Source: {repository.rstrip('/')}/tree/{driver['source_commit']}\n\n"
            "FTW trusts this file only through the signed channel manifest "
            "(`drivers-beta` / `drivers-stable` `manifest.json`), which binds its URL, "
            "SHA-256 and size. The signature proves source integrity, not hardware "
            "test status."
        )
        request = {
            "tag_name": tag,
            "target_commitish": release_target(driver),
            "name": f"{driver['id']} {driver['version']}",
            "body": body,
            "draft": False,
            "prerelease": False,
            "make_latest": "false",
        }
        status, payload = self._request(
            "POST",
            f"{API_ROOT}/repos/{self.repo}/releases",
            body=json.dumps(request).encode("utf-8"),
        )
        if status == 201:
            return payload
        if status == 422:
            # Another run created it first, or the tag exists without a release.
            release = self.release_by_tag(tag)
            if release:
                return release
            request.pop("target_commitish")
            status, payload = self._request(
                "POST",
                f"{API_ROOT}/repos/{self.repo}/releases",
                body=json.dumps(request).encode("utf-8"),
            )
            if status == 201:
                return payload
        raise RepositoryError(f"{tag}: release create failed with {status}: {payload}")

    def upload(self, release: dict[str, Any], name: str, raw: bytes) -> bool:
        """Upload one asset; False when the release already holds it whole."""
        for asset in release.get("assets", []):
            if asset.get("name") != name:
                continue
            if asset.get("state") == "uploaded" and asset.get("size") == len(raw):
                return False
            raise RepositoryError(
                f"{name}: release holds an incomplete copy "
                f"(state {asset.get('state')}, size {asset.get('size')}); "
                "delete that asset by hand and rerun"
            )
        status, payload = self._request(
            "POST",
            f"{UPLOAD_ROOT}/repos/{self.repo}/releases/{release['id']}/assets"
            f"?name={quote(name, safe='')}",
            body=raw,
            content_type="application/octet-stream",
        )
        if status == 201:
            return True
        if status == 422 and "already_exists" in json.dumps(payload):
            return False
        raise RepositoryError(f"{name}: upload failed with {status}: {payload}")


def release_target(driver: dict[str, Any]) -> str:
    """The commit a new per-version tag points at.

    GitHub refuses the Actions token a tag on a commit whose workflow files
    differ from today's ("Resource not accessible by integration"), so an
    older artifact's tag points at the commit doing the copy (GITHUB_SHA,
    always on main). The tag is only where the file lives: what FTW trusts is
    the signed manifest, and both it and the release notes name the
    artifact's real source_commit.
    """
    current = os.environ.get("GITHUB_SHA", "")
    if not current or driver["source_commit"] == current:
        return driver["source_commit"]
    return current


class RateLimited(RepositoryError):
    """GitHub asked us to stop for longer than a run should wait."""


def _publish_one(
    github: GitHub, driver: dict[str, Any], repository: str, raw: bytes
) -> bool:
    release = github.ensure_release(driver, repository)
    return github.upload(release, _artifact_filename(driver), raw)


def _load(paths: list[Path], key_id: str) -> list[dict[str, Any]]:
    public_key = os.environ.get("FTW_DRIVER_SIGNING_PUBLIC_KEY", "")
    if not public_key:
        raise RepositoryError("FTW_DRIVER_SIGNING_PUBLIC_KEY is required")
    return [
        verify_manifest(path.resolve(), key_id=key_id, public_key_base64=public_key)
        for path in paths
    ]


def _repo_slug(manifest: dict[str, Any]) -> str:
    path = urlparse(manifest["repository"]).path.strip("/")
    if path.count("/") != 1:
        raise RepositoryError(f"cannot read owner/repo from {manifest['repository']}")
    return path


def _write_output(name: str, value: str) -> None:
    target = os.environ.get("GITHUB_OUTPUT")
    if target:
        with open(target, "a", encoding="utf-8") as handle:
            handle.write(f"{name}={value}\n")


def command_probe(args: argparse.Namespace) -> dict[str, Any]:
    manifests = _load(args.manifest, args.key_id)
    urls = [entry["version_url"] for entry in _entries(manifests)]
    found = sorted(probe(urls))
    args.output.write_text(json.dumps(found, indent=2) + "\n", encoding="utf-8")
    return {"referenced": len(urls), "present": len(found)}


def command_ensure(args: argparse.Namespace) -> dict[str, Any]:
    (manifest,) = _load([args.manifest], args.key_id)
    github = GitHub(_repo_slug(manifest), _token())
    targets = [
        driver
        for driver in manifest["drivers"]
        if driver["url"] == version_release_url(manifest["repository"], driver)
    ]
    uploaded = 0
    for driver in targets:
        raw = (args.artifacts / _artifact_filename(driver)).read_bytes()
        if hashlib.sha256(raw).hexdigest() != driver["sha256"] or len(raw) != driver["size_bytes"]:
            raise RepositoryError(f"{driver['id']}: local artifact does not match the manifest")
        uploaded += _publish_one(github, driver, manifest["repository"], raw)
    return {"current": len(targets), "uploaded": uploaded, "writes": github.writes}


def command_migrate(args: argparse.Namespace) -> dict[str, Any]:
    manifests = _load(args.manifest, args.key_id)
    entries = _entries(manifests)
    present = probe([entry["version_url"] for entry in entries])
    missing = [entry for entry in entries if entry["version_url"] not in present]
    github = GitHub(_repo_slug(manifests[0]), _token()) if missing else None
    migrated: list[str] = []
    stopped = ""
    for entry in missing[: args.max_releases]:
        raw = download(entry["url"], size=entry["size_bytes"], sha256=entry["sha256"])
        try:
            _publish_one(github, entry, manifests[0]["repository"], raw)
        except RateLimited as exc:
            stopped = str(exc)
            break
        migrated.append(entry["version_url"])
    remaining = len(missing) - len(migrated)
    legacy_urls = sum(
        1
        for manifest in manifests
        for driver in [*manifest["drivers"], *manifest.get("history", [])]
        if driver["url"] != version_release_url(manifest["repository"], driver)
    )
    _write_output("remaining", str(remaining))
    _write_output("legacy_urls", str(legacy_urls))
    return {
        "referenced": len(entries),
        "already_present": len(present),
        "migrated": len(migrated),
        "remaining": remaining,
        "manifest_urls_not_yet_per_version": legacy_urls,
        "writes": github.writes if github else 0,
        "stopped": stopped,
    }


def command_verify_remote(args: argparse.Namespace) -> dict[str, Any]:
    (manifest,) = _load([args.manifest], args.key_id)
    drivers = manifest["drivers"]
    if args.require_version_urls:
        for driver in manifest["drivers"]:
            if driver["url"] != version_release_url(manifest["repository"], driver):
                raise RepositoryError(f"{driver['id']}: current URL is not its version release")
    if args.artifacts:
        args.artifacts.mkdir(parents=True, exist_ok=True)

    def fetch(driver: dict[str, Any]) -> None:
        raw = download(driver["url"], size=driver["size_bytes"], sha256=driver["sha256"])
        if args.artifacts:
            (args.artifacts / _artifact_filename(driver)).write_bytes(raw)

    with ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(fetch, drivers))
    per_version = sum(
        1 for driver in drivers
        if driver["url"] == version_release_url(manifest["repository"], driver)
    )
    return {"verified": len(drivers), "per_version_urls": per_version}


def _token() -> str:
    return os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    probe_cmd = sub.add_parser("probe", help="list per-version URLs that already resolve")
    probe_cmd.add_argument("--manifest", type=Path, action="append", required=True)
    probe_cmd.add_argument("--output", type=Path, required=True)

    ensure = sub.add_parser("ensure", help="upload a candidate's current artifacts")
    ensure.add_argument("--manifest", type=Path, required=True)
    ensure.add_argument("--artifacts", type=Path, required=True)

    migrate = sub.add_parser("migrate", help="copy referenced artifacts into version releases")
    migrate.add_argument("--manifest", type=Path, action="append", required=True)
    migrate.add_argument("--max-releases", type=int, default=150)

    verify = sub.add_parser("verify-remote", help="download and verify what a manifest names")
    verify.add_argument("--manifest", type=Path, required=True)
    verify.add_argument("--require-version-urls", action="store_true")
    verify.add_argument("--artifacts", type=Path, help="keep current artifacts here")

    for command in (probe_cmd, ensure, migrate, verify):
        command.add_argument("--key-id", required=True)
    return parser


def main() -> int:
    args = _parser().parse_args()
    handlers = {
        "probe": command_probe,
        "ensure": command_ensure,
        "migrate": command_migrate,
        "verify-remote": command_verify_remote,
    }
    try:
        report = handlers[args.command](args)
    except RepositoryError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
