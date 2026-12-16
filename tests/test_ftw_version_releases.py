"""Per-version driver releases: URLs, history repointing, and promotion."""

from __future__ import annotations

import argparse
import copy
import io
import sys
from pathlib import Path
from urllib.error import HTTPError

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "tests"))

from ftw_repository import (  # noqa: E402
    RepositoryError,
    _require_channel_release_urls,
    verify_manifest,
    version_release_tag,
    version_release_url,
)
import ftw_version_releases  # noqa: E402
from ftw_version_releases import _entries, release_target  # noqa: E402
from test_ftw_repository import (  # noqa: E402,F401
    KEY_ID,
    build,
    keypair,
    write_signed_manifest,
)

REPOSITORY = "https://github.com/srcfl/device-drivers"
LEGACY_BETA = f"{REPOSITORY}/releases/download/drivers-beta"


def test_tag_names_one_driver_version() -> None:
    assert version_release_tag("solis_string", "1.1.4") == "solis_string-1.1.4"
    driver = {"id": "solis_string", "version": "1.1.4", "url": "x/driver-solis_string-v1.1.4-0123456789abcdef.lua"}
    assert version_release_url(REPOSITORY, driver) == (
        f"{REPOSITORY}/releases/download/solis_string-1.1.4/"
        "driver-solis_string-v1.1.4-0123456789abcdef.lua"
    )


def test_current_artifacts_point_at_their_own_release(
    tmp_path: Path, keypair: tuple[str, str]
) -> None:
    manifest, output = build(tmp_path, keypair, version_releases=True)
    for driver in manifest["drivers"]:
        tag = f"{driver['id']}-{driver['version']}"
        assert driver["url"].startswith(f"{REPOSITORY}/releases/download/{tag}/")
        assert (output / driver["url"].rsplit("/", 1)[1]).is_file()
    # Same signature, same verifier: FTW checks it exactly as before.
    assert verify_manifest(
        output / "manifest.json", key_id=KEY_ID, public_key_base64=keypair[1]
    ) == manifest
    _require_channel_release_urls(manifest, "beta")


def test_legacy_build_is_unchanged(tmp_path: Path, keypair: tuple[str, str]) -> None:
    manifest, _ = build(tmp_path, keypair)
    assert all(d["url"].startswith(LEGACY_BETA + "/") for d in manifest["drivers"])


def _previous_with_history(
    tmp_path: Path, keypair: tuple[str, str]
) -> tuple[Path, dict]:
    first, output = build(tmp_path / "first", keypair)
    retired = copy.deepcopy(first["drivers"][0])
    retired["id"] = "retired"
    retired["path"] = "drivers/retired.lua"
    retired["filename"] = "retired.lua"
    retired["metadata"]["id"] = "retired"
    retired["url"] = (
        f"{LEGACY_BETA}/driver-retired-v{retired['version']}-{retired['sha256'][:16]}.lua"
    )
    first["drivers"].append(retired)
    previous = tmp_path / "previous.json"
    write_signed_manifest(previous, first, keypair)
    return previous, retired


def test_history_moves_only_once_its_artifact_is_copied(
    tmp_path: Path, keypair: tuple[str, str]
) -> None:
    previous, retired = _previous_with_history(tmp_path, keypair)

    kept, _ = build(
        tmp_path / "kept", keypair, previous_manifest_path=previous, version_releases=True
    )
    (history,) = kept["history"]
    assert history["url"] == retired["url"]

    moved_url = version_release_url(REPOSITORY, retired)
    moved, _ = build(
        tmp_path / "moved",
        keypair,
        previous_manifest_path=previous,
        version_releases=True,
        existing_version_urls={moved_url},
    )
    (history,) = moved["history"]
    assert history["url"] == moved_url
    assert {k: v for k, v in history.items() if k != "url"} == {
        k: v for k, v in retired.items() if k != "url"
    }


def test_promotion_refuses_urls_outside_channel_and_version_releases(
    tmp_path: Path, keypair: tuple[str, str]
) -> None:
    manifest, _ = build(tmp_path, keypair, version_releases=True)
    tampered = copy.deepcopy(manifest)
    tampered["drivers"][0]["url"] = tampered["drivers"][0]["url"].replace(
        f"/{tampered['drivers'][0]['id']}-", "/someone-else-"
    )
    with pytest.raises(RepositoryError, match="channel or version release"):
        _require_channel_release_urls(tampered, "beta")


def test_migration_lists_each_referenced_artifact_once(
    tmp_path: Path, keypair: tuple[str, str]
) -> None:
    previous, retired = _previous_with_history(tmp_path, keypair)
    beta, _ = build(tmp_path / "beta", keypair, previous_manifest_path=previous)
    stable = copy.deepcopy(beta)
    for driver in stable["drivers"]:
        driver["channel"] = "stable"
        driver["url"] = driver["url"].replace("drivers-beta", "drivers-stable")
    entries = _entries([beta, stable])
    urls = [entry["version_url"] for entry in entries]
    assert len(urls) == len(set(urls)) == len(beta["drivers"]) + 1
    assert version_release_url(REPOSITORY, retired) in urls
    # The copy is fetched from where the signed manifest says it is today.
    retired_entry = next(e for e in entries if e["id"] == "retired")
    assert retired_entry["url"] == retired["url"]


def test_migration_refuses_two_hashes_for_one_artifact_name(
    tmp_path: Path, keypair: tuple[str, str]
) -> None:
    beta, _ = build(tmp_path, keypair)
    other = copy.deepcopy(beta)
    other["drivers"][0]["sha256"] = "f" * 64
    with pytest.raises(RepositoryError, match="two signed hashes"):
        _entries([beta, other])


def test_publish_uploads_version_releases_before_the_manifest() -> None:
    workflow = (ROOT / ".github/workflows/ftw-drivers-release.yml").read_text()
    ensure = workflow.index("ftw_version_releases.py ensure")
    verify = workflow.index("--require-version-urls")
    manifest_upload = workflow.index('manifest.json" --repo "${GITHUB_REPOSITORY}" --clobber')
    assert ensure < verify < manifest_upload
    assert "--version-releases" in workflow
    # Nothing in either workflow deletes releases or assets.
    migrate = (ROOT / ".github/workflows/ftw-drivers-version-releases.yml").read_text()
    for text in (workflow, migrate):
        assert "release delete" not in text
        assert "delete-asset" not in text
        assert "--method DELETE" not in text


def test_older_artifacts_tag_the_commit_doing_the_copy(monkeypatch) -> None:
    driver = {"source_commit": "a" * 40}
    monkeypatch.setenv("GITHUB_SHA", "b" * 40)
    assert release_target(driver) == "b" * 40
    monkeypatch.setenv("GITHUB_SHA", "a" * 40)
    assert release_target(driver) == "a" * 40
    monkeypatch.delenv("GITHUB_SHA")
    assert release_target(driver) == "a" * 40


class _Body(io.BytesIO):
    def __enter__(self) -> "_Body":
        return self

    def __exit__(self, *exc: object) -> None:
        return None


def test_verify_remote_waits_for_a_new_upload_to_appear(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch
) -> None:
    # GitHub can answer 404 for a minute after it accepted an upload.
    manifest, output = build(tmp_path, keypair, version_releases=True)
    monkeypatch.setenv("FTW_DRIVER_SIGNING_PUBLIC_KEY", keypair[1])
    files = {
        d["url"]: (output / d["url"].rsplit("/", 1)[1]).read_bytes()
        for d in manifest["drivers"]
    }
    clock = {"now": 0.0}

    def fake_urlopen(request, timeout=0):
        if clock["now"] < 60:
            raise HTTPError(request.full_url, 404, "Not Found", {}, None)
        return _Body(files[request.full_url])

    monkeypatch.setattr(ftw_version_releases, "urlopen", fake_urlopen)
    monkeypatch.setattr(
        ftw_version_releases.time, "sleep", lambda s: clock.update(now=clock["now"] + s)
    )
    args = argparse.Namespace(
        manifest=output / "manifest.json", key_id=KEY_ID,
        require_version_urls=True, artifacts=None,
    )
    report = ftw_version_releases.command_verify_remote(args)
    assert report["verified"] == len(manifest["drivers"])


def test_download_gives_up_without_a_last_wait(monkeypatch) -> None:
    slept: list[float] = []

    def missing(request, timeout=0):
        raise HTTPError(request.full_url, 404, "Not Found", {}, None)

    monkeypatch.setattr(ftw_version_releases, "urlopen", missing)
    monkeypatch.setattr(ftw_version_releases.time, "sleep", slept.append)
    with pytest.raises(RepositoryError, match="404"):
        ftw_version_releases.download("https://example.test/a.lua", size=1, sha256="0")
    assert slept == list(ftw_version_releases.DOWNLOAD_WAITS)
    assert 240 <= sum(slept) <= 360


def test_ensure_uploads_without_asking_the_public_url_first(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch
) -> None:
    manifest, output = build(tmp_path, keypair, version_releases=True)
    monkeypatch.setenv("FTW_DRIVER_SIGNING_PUBLIC_KEY", keypair[1])
    monkeypatch.setenv("GH_TOKEN", "x")
    events: list[str] = []

    def public(request, timeout=0):
        events.append("public " + request.full_url)
        raise AssertionError("ensure must not ask the public download URL")

    class FakeGitHub:
        writes = 0

        def __init__(self, repo: str, token: str) -> None:
            pass

        def ensure_release(self, driver, repository):
            return {"id": 1, "assets": []}

        def upload(self, release, name, raw):
            events.append("upload " + name)
            return True

    monkeypatch.setattr(ftw_version_releases, "urlopen", public)
    monkeypatch.setattr(ftw_version_releases._NO_REDIRECT, "open", public)
    monkeypatch.setattr(ftw_version_releases, "GitHub", FakeGitHub)
    report = ftw_version_releases.command_ensure(
        argparse.Namespace(manifest=output / "manifest.json", artifacts=output, key_id=KEY_ID)
    )
    assert report["uploaded"] == len(manifest["drivers"])
    assert all(event.startswith("upload ") for event in events)


def test_upload_skips_only_a_complete_asset(monkeypatch) -> None:
    github = ftw_version_releases.GitHub("srcfl/device-drivers", "x")
    posted: list[str] = []
    monkeypatch.setattr(
        github, "_request", lambda method, url, **kw: (posted.append(url), (201, {}))[1]
    )
    done = {"name": "a.lua", "state": "uploaded", "size": 3}
    github.upload({"id": 1, "assets": [done]}, "a.lua", b"abc")
    assert posted == []
    for broken in ({**done, "state": "starter"}, {**done, "size": 2}):
        with pytest.raises(RepositoryError, match="a.lua"):
            github.upload({"id": 1, "assets": [broken]}, "a.lua", b"abc")
    assert posted == []
