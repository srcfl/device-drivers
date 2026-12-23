#!/usr/bin/env python3
"""Report GitHub release download counts for FTW driver assets."""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections.abc import Iterable
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


ASSET_RE = re.compile(
    r"^driver-(?P<id>[A-Za-z0-9_][A-Za-z0-9._-]*)-v"
    r"(?P<version>[0-9]+\.[0-9]+\.[0-9]+)-(?P<digest>[0-9a-f]{16})\.lua$"
)
API_ROOT = "https://api.github.com"
CHANNEL_TAGS = ("drivers-beta", "drivers-stable")


class StatsError(RuntimeError):
    """A GitHub statistics request or response error."""


def parse_assets(assets: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    """One row per driver file, with the downloads of every copy of it."""
    downloads: dict[tuple[str, str, str], int] = {}
    for asset in assets:
        name = asset.get("name")
        match = ASSET_RE.fullmatch(name) if isinstance(name, str) else None
        if not match:
            continue
        count = asset.get("download_count")
        if not isinstance(count, int) or count < 0:
            raise StatsError(f"{name}: invalid download_count")
        key = match.group("id", "version", "digest")
        downloads[key] = downloads.get(key, 0) + count
    return [
        {"driver": driver, "version": version, "sha256_prefix": digest, "downloads": count}
        for (driver, version, digest), count in sorted(downloads.items())
    ]


def _github_json(url: str, token: str) -> Any:
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "srcfl-device-drivers-stats",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    try:
        with urlopen(Request(url, headers=headers), timeout=20) as response:
            return json.load(response)
    except (HTTPError, URLError, TimeoutError, json.JSONDecodeError) as exc:
        raise StatsError(f"GitHub request failed for {url}: {exc}") from exc


def _github_pages(url: str, token: str) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    page = 1
    while True:
        batch = _github_json(f"{url}?{urlencode({'per_page': 100, 'page': page})}", token)
        if not isinstance(batch, list) or not all(isinstance(item, dict) for item in batch):
            raise StatsError(f"{url}: GitHub returned an invalid list")
        items.extend(batch)
        if len(batch) < 100:
            return items
        page += 1


def fetch_rows(repo: str, token: str = "") -> list[dict[str, Any]]:
    """Boxes download from a version's own release; older ones used the channel's."""
    assets: list[dict[str, Any]] = []
    for release in _github_pages(f"{API_ROOT}/repos/{repo}/releases", token):
        if release.get("tag_name") in CHANNEL_TAGS:
            # These hold hundreds of files, so read their own paged list.
            assets.extend(_github_pages(release["assets_url"], token))
        else:
            assets.extend(release.get("assets", []))
    return parse_assets(assets)


def _markdown(rows: list[dict[str, Any]]) -> str:
    lines = [
        "| Driver | Version | Downloads |",
        "|---|---:|---:|",
    ]
    lines.extend(
        f"| {row['driver']} | {row['version']} | {row['downloads']} |"
        for row in rows
    )
    lines.append("")
    lines.append(f"Total driver asset downloads: {sum(row['downloads'] for row in rows)}")
    lines.append("The counts include the release workflow's own downloads.")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default="srcfl/device-drivers")
    parser.add_argument("--format", choices=("markdown", "json"), default="markdown")
    args = parser.parse_args()
    try:
        rows = fetch_rows(args.repo, os.environ.get("GITHUB_TOKEN", ""))
    except StatsError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    if args.format == "json":
        print(json.dumps({"drivers": rows}, indent=2, sort_keys=True))
    else:
        print(_markdown(rows))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
