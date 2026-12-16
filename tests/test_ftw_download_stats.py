"""Tests for FTW release download statistics."""

from __future__ import annotations

import sys
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import ftw_download_stats  # noqa: E402
from ftw_download_stats import StatsError, _markdown, parse_assets  # noqa: E402


def test_parse_assets_keeps_each_driver_version() -> None:
    rows = parse_assets(
        [
            {
                "name": "driver-goodwe-v1.0.1-0123456789abcdef.lua",
                "download_count": 42,
                "browser_download_url": "https://example.test/goodwe",
            },
            {
                "name": "driver-goodwe-v1.1.0-fedcba9876543210.lua",
                "download_count": 7,
                "browser_download_url": "https://example.test/goodwe-new",
            },
            {"name": "manifest.json", "download_count": 100},
        ],
    )

    assert [(row["driver"], row["version"], row["downloads"]) for row in rows] == [
        ("goodwe", "1.0.1", 42),
        ("goodwe", "1.1.0", 7),
    ]
    assert "Total driver asset downloads: 49" in _markdown(rows)


def test_parse_assets_rejects_invalid_download_count() -> None:
    with pytest.raises(StatsError, match="invalid download_count"):
        parse_assets(
            [
                {
                    "name": "driver-sdm630-v1.0.0-0123456789abcdef.lua",
                    "download_count": -1,
                }
            ],
        )


def test_counts_come_from_version_and_channel_releases(monkeypatch) -> None:
    def asset(version: str, downloads: int) -> dict:
        return {
            "name": f"driver-goodwe-v{version}-0123456789abcdef.lua",
            "download_count": downloads,
        }

    api = "https://api.github.com/repos/srcfl/device-drivers/releases"
    filler = [{"tag_name": f"other-0.0.{n}", "assets": []} for n in range(99)]
    pages = {
        f"{api}?per_page=100&page=1": [
            {"tag_name": "goodwe-1.1.0", "assets": [asset("1.1.0", 31)]}, *filler],
        f"{api}?per_page=100&page=2": [
            {"tag_name": "drivers-beta", "assets_url": "https://x/beta"},
            {"tag_name": "drivers-stable", "assets_url": "https://x/stable"},
        ],
        "https://x/beta?per_page=100&page=1": [asset("1.0.1", 5), asset("1.1.0", 0)],
        "https://x/stable?per_page=100&page=1": [asset("1.0.1", 2)],
    }
    monkeypatch.setattr(ftw_download_stats, "_github_json", lambda url, token: pages[url])

    rows = ftw_download_stats.fetch_rows("srcfl/device-drivers")
    assert [(row["version"], row["downloads"]) for row in rows] == [("1.0.1", 7), ("1.1.0", 31)]
