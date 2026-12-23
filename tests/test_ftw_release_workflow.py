"""Release workflow ordering checks."""

import os
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[1]


def _step_script(workflow: str, name: str) -> str:
    text = (ROOT / ".github/workflows" / workflow).read_text()
    start = text.index(f"- name: {name}\n")
    run = text.index("run: |\n", start) + len("run: |\n")
    lines = []
    for line in text[run:].splitlines():
        if line.strip() and not line.startswith(" " * 10):
            break
        lines.append(line[10:])
    return "\n".join(lines)


def _run_step(
    tmp_path: Path, script: str, **commands: str
) -> subprocess.CompletedProcess:
    """Run one workflow step with fake commands first on the PATH."""
    fake = tmp_path / "bin"
    fake.mkdir()
    for name, body in commands.items():
        (fake / name).write_text(f"#!/bin/sh\n{body}\n")
        (fake / name).chmod(0o755)
    env = {
        **os.environ,
        "PATH": f"{fake}:{os.environ['PATH']}",
        "RUNNER_TEMP": str(tmp_path),
        "GITHUB_ENV": str(tmp_path / "env"),
        "GITHUB_REPOSITORY": "srcfl/device-drivers",
        "GITHUB_SHA": "c1",
        "TAG": "drivers-beta",
        "GH_TOKEN": "x",
    }
    return subprocess.run(
        ["bash", "-c", script], env=env, capture_output=True, text=True, check=False
    )


def test_stable_validation_precedes_every_release_write() -> None:
    workflow = (ROOT / ".github/workflows/ftw-drivers-release.yml").read_text()

    validation = workflow.index("name: Verify stable promotion before release writes")
    version_releases = workflow.index("ftw_version_releases.py ensure")
    upload = workflow.index("gh release upload")
    move_tag = workflow.index("gh api --method PATCH")

    assert validation < version_releases < upload < move_tag
    validation_block = workflow[validation:version_releases]
    assert "if: steps.channel.outputs.name == 'stable'" in validation_block
    assert "verify-stable-promotion" in validation_block
    assert "--beta-manifest" in validation_block
    assert "--previous-stable-manifest" in validation_block
    assert "--candidate-artifacts" in validation_block


def test_beta_goes_on_to_stable_after_its_own_release_writes() -> None:
    workflow = (ROOT / ".github/workflows/ftw-drivers-release.yml").read_text()

    move_tag = workflow.index("gh api --method PATCH")
    promote = workflow.index("name: Promote the same commit to stable")

    assert move_tag < promote
    promote_block = workflow[promote:]
    assert "if: steps.channel.outputs.name == 'beta'" in promote_block
    assert "gh workflow run ftw-drivers-release.yml" in promote_block
    assert "actions: write" in workflow


@pytest.mark.parametrize(
    ("workflow", "step"),
    [
        ("ftw-drivers-release.yml", "Download signed channel history"),
        ("validate.yml", "Download the published channel manifest"),
    ],
)
def test_a_failed_lookup_of_the_published_manifest_stops_the_run(
    tmp_path: Path, workflow: str, step: str
) -> None:
    script = _step_script(workflow, step)
    broken = _run_step(tmp_path, script, gh='echo "HTTP 502: Bad Gateway" >&2; exit 1')
    assert broken.returncode != 0
    assert not (tmp_path / "env").exists()


@pytest.mark.parametrize(("main", "channel"), [("c1", "stable"), ("c2", "beta")])
def test_a_commit_that_lands_during_beta_does_not_hold_stable_back(
    tmp_path: Path, main: str, channel: str
) -> None:
    # A commit outside the push paths starts no run of its own, and stable only
    # takes the commit beta carries. So beta publishes main again first.
    done = _run_step(
        tmp_path,
        _step_script("ftw-drivers-release.yml", "Promote the same commit to stable"),
        git=f'[ "$1" = rev-parse ] && echo {main}; exit 0',
        gh='echo "$@"',
    )
    assert done.returncode == 0, done.stderr
    assert "workflow run ftw-drivers-release.yml" in done.stdout
    assert f"-f channel={channel}" in done.stdout
