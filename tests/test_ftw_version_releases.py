"""Per-version driver releases: URLs, history, uploads and promotion."""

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


def test_history_keeps_the_url_it_was_signed_with(
    tmp_path: Path, keypair: tuple[str, str]
) -> None:
    previous, retired = _previous_with_history(tmp_path, keypair)
    manifest, _ = build(
        tmp_path / "next", keypair, previous_manifest_path=previous, version_releases=True
    )
    assert manifest["history"] == [retired]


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


def test_publish_uploads_version_releases_before_the_manifest() -> None:
    workflow = (ROOT / ".github/workflows/ftw-drivers-release.yml").read_text()
    ensure = workflow.index("ftw_version_releases.py ensure")
    verify = workflow.index("--require-version-urls")
    manifest_upload = workflow.index('manifest.json" --repo "${GITHUB_REPOSITORY}" --clobber')
    assert ensure < verify < manifest_upload
    assert "--version-releases" in workflow
    # The workflow deletes no release and no asset.
    assert "release delete" not in workflow
    assert "delete-asset" not in workflow
    assert "--method DELETE" not in workflow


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
        previous_manifest=None, require_version_urls=True, artifacts=None,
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
    monkeypatch.setattr(ftw_version_releases, "GitHub", FakeGitHub)
    report = ftw_version_releases.command_ensure(
        argparse.Namespace(
            manifest=output / "manifest.json", previous_manifest=None,
            artifacts=output, key_id=KEY_ID,
        )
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


def test_a_publication_touches_only_the_files_it_adds(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch
) -> None:
    manifest, output = build(tmp_path, keypair, version_releases=True)
    new = manifest["drivers"][3]
    before = copy.deepcopy(manifest)
    del before["drivers"][3]
    previous = tmp_path / "previous.json"
    write_signed_manifest(previous, before, keypair)
    monkeypatch.setenv("FTW_DRIVER_SIGNING_PUBLIC_KEY", keypair[1])
    touched: list[str] = []

    class FakeGitHub:
        writes = 0

        def __init__(self, repo: str, token: str) -> None:
            pass

        def ensure_release(self, driver, repository):
            touched.append(driver["id"])
            return {"id": 1, "assets": []}

        def upload(self, release, name, raw):
            return True

    def fake_urlopen(request, timeout=0):
        touched.append(request.full_url)
        return _Body((output / request.full_url.rsplit("/", 1)[1]).read_bytes())

    monkeypatch.setattr(ftw_version_releases, "GitHub", FakeGitHub)
    monkeypatch.setattr(ftw_version_releases, "urlopen", fake_urlopen)
    args = argparse.Namespace(
        manifest=output / "manifest.json", previous_manifest=previous, key_id=KEY_ID,
        artifacts=output, require_version_urls=True,
    )
    ftw_version_releases.command_ensure(args)
    args.artifacts = None
    ftw_version_releases.command_verify_remote(args)
    assert touched == [new["id"], new["url"]]
