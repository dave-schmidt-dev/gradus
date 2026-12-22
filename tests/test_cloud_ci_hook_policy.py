"""Contract checks for local release validation and authoritative pre-push gate."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).parents[1]
HOOK_CONFIG = ROOT / ".pre-commit-config.yaml"
WRAPPER = ROOT / "scripts/pre-push-full-gate.sh"
README = ROOT / "README.md"


def _hook_block(hook_id: str) -> str:
    """Return the committed config block for one hook id."""
    blocks = HOOK_CONFIG.read_text().split("      - id: ")
    matching = [block for block in blocks[1:] if block.startswith(f"{hook_id}\n")]

    assert len(matching) == 1, f"expected exactly one `{hook_id}` hook"
    return matching[0]


def test_both_local_hook_stages_are_installed() -> None:
    """Fast lint runs at commit; the headless gate runs at push."""
    hook_config = HOOK_CONFIG.read_text()

    assert "default_install_hook_types: [pre-commit, pre-push]" in hook_config


def test_push_runs_the_gate_hook() -> None:
    """Pre-push is one unconditional serial leg invoking the gate wrapper."""
    hook_config = HOOK_CONFIG.read_text()
    gate_hook = _hook_block("pre-push-full-gate")

    assert hook_config.count("stages: [pre-push]") == 1
    assert "stages: [pre-push]" in gate_hook
    assert "entry: scripts/pre-push-full-gate.sh" in gate_hook
    # Without both of these the hook would be skipped whenever a push touched no
    # matching file, violating unconditional invocation.
    assert "always_run: true" in gate_hook
    assert "pass_filenames: false" in gate_hook
    assert "require_serial: true" in gate_hook


def test_push_hook_is_installed_on_disk() -> None:
    """A gate that is committed but never installed executes nothing."""
    resolved = subprocess.run(
        ["git", "rev-parse", "--git-path", "hooks"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    if resolved.returncode != 0:
        pytest.skip("not a git work tree")

    pre_push = ROOT / resolved.stdout.strip() / "pre-push"

    assert pre_push.exists(), "run `uv run pre-commit install` to install the gate"
    assert "pre-commit" in pre_push.read_text()


def test_push_hook_uses_wrapper_and_not_bare_gate() -> None:
    """The committed hook config invokes the wrapper, not bare app/test-gate.sh."""
    hook_config = HOOK_CONFIG.read_text()

    assert "app/test-gate.sh" not in hook_config
    assert "entry: scripts/pre-push-full-gate.sh" in hook_config


def test_full_gate_wrapper_exists_and_is_executable() -> None:
    """The authoritative pre-push wrapper script must exist and be executable."""
    assert WRAPPER.is_file(), f"expected pre-push full gate script at {WRAPPER}"
    assert os.access(WRAPPER, os.X_OK), f"{WRAPPER} must be executable"


def test_full_gate_wrapper_has_no_outer_ui_lock() -> None:
    """The wrapper must not acquire apple-ui-test-lock or wrap UI legs."""
    if not WRAPPER.is_file():
        pytest.skip(f"{WRAPPER} is absent from this checkout")
    content = WRAPPER.read_text()
    assert "apple-ui-test-lock" not in content
    assert content.count("caffeinate -disu bash app/test-gate.sh --headless") == 2


@pytest.fixture
def isolated_gate_env(tmp_path: Path) -> dict[str, Any]:
    """Provide an isolated git repo with fake sweep, caffeinate, and app gate."""
    if not WRAPPER.is_file():
        pytest.skip(f"wrapper script not found at {WRAPPER}")

    repo = tmp_path / "repo"
    repo.mkdir()
    git_env = os.environ.copy()
    # A real push runs this suite with its own ref and overrides exported.
    for inherited in ("PRE_COMMIT_FROM_REF", "PRE_COMMIT_TO_REF", "GRADUS_GATE_ALLOW_DIRTY"):
        git_env.pop(inherited, None)
    git_env["GIT_CONFIG_GLOBAL"] = "/dev/null"

    subprocess.run(
        ["git", "init", "-b", "main"], cwd=repo, env=git_env, check=True, capture_output=True
    )
    subprocess.run(
        ["git", "config", "user.name", "Test Runner"],
        cwd=repo,
        env=git_env,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "config", "user.email", "test@example.com"],
        cwd=repo,
        env=git_env,
        check=True,
        capture_output=True,
    )

    # Initial commit: include the fake gate and wrapper scripts so the working
    # tree starts clean, matching a real checkout.
    (repo / "tracked.txt").write_text("initial")

    # Fake app/test-gate.sh
    receipt = tmp_path / "receipt.txt"
    app_dir = repo / "app"
    app_dir.mkdir(parents=True, exist_ok=True)
    gate_script = app_dir / "test-gate.sh"
    gate_script.write_text(
        "#!/usr/bin/env bash\n"
        "set -eu\n"
        'echo "GATE_PROGRESS: started"\n'
        f'echo "GATE_CALLED: GRADUS_STATIC_BASE=${{GRADUS_STATIC_BASE:-<unset>}}" >> "{receipt}"\n'
        f'printf "GATE_ARGS: %s\\n" "$*" >> "{receipt}"\n'
        'exit "${FAKE_GATE_EXIT:-0}"\n'
    )
    gate_script.chmod(0o755)

    # Copy wrapper into repo
    scripts_dir = repo / "scripts"
    scripts_dir.mkdir(parents=True, exist_ok=True)
    wrapper_copy = scripts_dir / "pre-push-full-gate.sh"
    shutil.copy2(WRAPPER, wrapper_copy)
    wrapper_copy.chmod(0o755)
    fake_sweep = scripts_dir / "sweep-gradus-gate-simulators.sh"
    fake_sweep.write_text(
        "#!/usr/bin/env bash\n"
        "set -eu\n"
        f'echo "SWEEP_CALLED" >> "{receipt}"\n'
        'exit "${FAKE_SWEEP_EXIT:-0}"\n'
    )
    fake_sweep.chmod(0o755)

    subprocess.run(["git", "add", "."], cwd=repo, env=git_env, check=True, capture_output=True)
    subprocess.run(
        ["git", "commit", "-m", "initial commit"],
        cwd=repo,
        env=git_env,
        check=True,
        capture_output=True,
    )
    base_commit = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        env=git_env,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()

    # Upstream bare remote
    remote = tmp_path / "remote.git"
    subprocess.run(
        ["git", "clone", "--bare", str(repo), str(remote)],
        env=git_env,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "remote", "add", "origin", str(remote)],
        cwd=repo,
        env=git_env,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "fetch", "origin"], cwd=repo, env=git_env, check=True, capture_output=True
    )
    subprocess.run(
        ["git", "branch", "--set-upstream-to=origin/main", "main"],
        cwd=repo,
        env=git_env,
        check=True,
        capture_output=True,
    )

    # Fake caffeinate on PATH
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    fake_caffeinate = bin_dir / "caffeinate"
    fake_caffeinate.write_text(
        "#!/usr/bin/env bash\n"
        "set -eu\n"
        f'echo "CAFFEINATE_CALLED: $*" >> "{receipt}"\n'
        "while [[ $# -gt 0 ]]; do\n"
        '  case "$1" in\n'
        "    -*) shift ;;\n"
        "    *) break ;;\n"
        "  esac\n"
        "done\n"
        'exec "$@"\n'
    )
    fake_caffeinate.chmod(0o755)

    run_env = git_env.copy()
    run_env["PATH"] = f"{bin_dir}:{run_env.get('PATH', '')}"

    return {
        "repo": repo,
        "receipt": receipt,
        "base_commit": base_commit,
        "wrapper": wrapper_copy,
        "run_env": run_env,
    }


def test_wrapper_preserves_explicit_base(isolated_gate_env: dict[str, Any]) -> None:
    """An explicit GRADUS_STATIC_BASE override is preserved and exported."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    base_commit = isolated_gate_env["base_commit"]

    # Make a second commit
    (repo / "tracked.txt").write_text("updated")
    subprocess.run(
        ["git", "commit", "-am", "second commit"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )

    env["GRADUS_STATIC_BASE"] = base_commit
    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode == 0, f"wrapper failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
    assert receipt.exists(), "test-gate.sh was not called"
    receipt_text = receipt.read_text()
    assert f"GATE_CALLED: GRADUS_STATIC_BASE={base_commit}" in receipt_text
    assert "GATE_ARGS: --headless" in receipt_text
    assert "CAFFEINATE_CALLED: -disu bash app/test-gate.sh --headless" in receipt_text
    assert "Using explicit GRADUS_STATIC_BASE" in res.stderr or base_commit in res.stderr


def test_wrapper_derives_base_from_upstream_merge_base(isolated_gate_env: dict[str, Any]) -> None:
    """When GRADUS_STATIC_BASE is unset, the upstream merge base is computed and exported."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env.pop("GRADUS_STATIC_BASE", None)
    base_commit = isolated_gate_env["base_commit"]

    # Make a second commit on main ahead of origin/main
    (repo / "tracked.txt").write_text("ahead of origin")
    subprocess.run(
        ["git", "commit", "-am", "ahead commit"], cwd=repo, env=env, check=True, capture_output=True
    )

    # Run from a subdirectory to verify repository-root resolution
    res = subprocess.run([str(wrapper)], cwd=repo / "app", env=env, capture_output=True, text=True)

    assert res.returncode == 0, f"wrapper failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
    assert receipt.exists(), "test-gate.sh was not called"
    receipt_text = receipt.read_text()
    assert f"GATE_CALLED: GRADUS_STATIC_BASE={base_commit}" in receipt_text
    assert "GATE_ARGS: --headless" in receipt_text
    assert "CAFFEINATE_CALLED: -disu bash app/test-gate.sh --headless" in receipt_text
    assert res.stderr, "expected progress on stderr"


def test_wrapper_fails_closed_when_no_upstream(isolated_gate_env: dict[str, Any]) -> None:
    """A branch with no upstream configured must fail closed before test-gate."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env.pop("GRADUS_STATIC_BASE", None)

    # Checkout new branch without upstream tracking
    subprocess.run(
        ["git", "checkout", "-b", "feature-untracked"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0, "wrapper should have failed closed"
    assert not receipt.exists() or "GATE_CALLED" not in receipt.read_text()
    assert res.stderr, "expected failure explanation on stderr"


def test_wrapper_fails_closed_when_explicit_base_is_invalid(
    isolated_gate_env: dict[str, Any],
) -> None:
    """An invalid explicit GRADUS_STATIC_BASE must fail closed before test-gate."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = "deadbeef_not_a_real_commit_12345"

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0, "wrapper should have failed closed"
    assert not receipt.exists() or "GATE_CALLED" not in receipt.read_text()
    assert res.stderr, "expected failure explanation on stderr"


def test_wrapper_fails_closed_when_no_valid_merge_base(
    isolated_gate_env: dict[str, Any],
) -> None:
    """When a branch has an upstream but no common merge base exists, it must fail closed."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env.pop("GRADUS_STATIC_BASE", None)

    # Create orphan branch with unrelated history
    subprocess.run(
        ["git", "checkout", "--orphan", "orphan-branch"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "commit", "--allow-empty", "-m", "orphan commit"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "branch", "--set-upstream-to=origin/main", "orphan-branch"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0, "wrapper should have failed closed"
    assert not receipt.exists() or "GATE_CALLED" not in receipt.read_text()
    assert res.stderr, "expected failure explanation on stderr"


def test_wrapper_prints_progress_to_stderr(isolated_gate_env: dict[str, Any]) -> None:
    """Progress must be emitted to stderr."""
    repo = isolated_gate_env["repo"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    base_commit = isolated_gate_env["base_commit"]
    env["GRADUS_STATIC_BASE"] = base_commit

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode == 0
    assert res.stderr, "expected progress on stderr"


def test_wrapper_sweeps_abandoned_simulators_before_running_gate(
    isolated_gate_env: dict[str, Any],
) -> None:
    """The safe local sweep must complete before caffeinate and the full gate."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]

    result = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert result.returncode == 0, f"wrapper failed:\n{result.stderr}"
    entries = receipt.read_text().splitlines()
    assert entries.index("SWEEP_CALLED") < entries.index(
        "CAFFEINATE_CALLED: -disu bash app/test-gate.sh --headless"
    )
    assert entries.index("SWEEP_CALLED") < next(
        index for index, entry in enumerate(entries) if entry.startswith("GATE_CALLED:")
    )


def test_wrapper_mirrors_gate_output_to_progress_device(
    isolated_gate_env: dict[str, Any], tmp_path: Path
) -> None:
    """Long-running gate output bypasses pre-commit's buffered hook capture."""
    repo = isolated_gate_env["repo"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]
    progress_device = tmp_path / "progress-device.txt"
    progress_device.touch()
    env["GRADUS_PROGRESS_DEVICE"] = str(progress_device)

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode == 0
    assert "GATE_PROGRESS: started" in progress_device.read_text()


def test_wrapper_preserves_gate_failure_while_mirroring_progress(
    isolated_gate_env: dict[str, Any], tmp_path: Path
) -> None:
    """Mirroring output must never turn a failing full gate into success."""
    repo = isolated_gate_env["repo"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]
    env["FAKE_GATE_EXIT"] = "23"
    progress_device = tmp_path / "progress-device.txt"
    progress_device.touch()
    env["GRADUS_PROGRESS_DEVICE"] = str(progress_device)

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode == 23
    assert "GATE_PROGRESS: started" in progress_device.read_text()


def _pre_commit_executable() -> str:
    candidate = Path(sys.executable).parent / "pre-commit"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    found = shutil.which("pre-commit")
    assert found, "pre-commit executable not found in venv or PATH"
    return found


def test_wrapper_allows_clean_repo_with_ignored_file_and_matching_to_ref(
    isolated_gate_env: dict[str, Any],
) -> None:
    """Clean repo with gitignored files and PRE_COMMIT_TO_REF==HEAD passes."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()

    (repo / ".gitignore").write_text("ignored.log\n")
    subprocess.run(["git", "add", ".gitignore"], cwd=repo, env=env, check=True, capture_output=True)
    subprocess.run(
        ["git", "commit", "-m", "add gitignore"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )
    (repo / "ignored.log").write_text("scratch")
    head_commit = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()

    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]
    env["PRE_COMMIT_TO_REF"] = head_commit

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode == 0, f"wrapper failed:\n{res.stderr}"
    receipt_text = receipt.read_text()
    assert "SWEEP_CALLED" in receipt_text
    assert "GATE_CALLED:" in receipt_text


def test_wrapper_fails_before_sweep_on_staged_change(isolated_gate_env: dict[str, Any]) -> None:
    """Staged changes must fail before the simulator sweep and list the offending path."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]

    (repo / "staged.txt").write_text("staged content\n")
    subprocess.run(["git", "add", "staged.txt"], cwd=repo, env=env, check=True, capture_output=True)

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0
    assert "staged.txt" in res.stderr
    assert not receipt.exists(), "sweep or gate ran despite staged change"


def test_wrapper_fails_before_sweep_on_unstaged_change(isolated_gate_env: dict[str, Any]) -> None:
    """Unstaged edits must fail before the simulator sweep and list the offending path."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]

    (repo / "tracked.txt").write_text("modified unstaged\n")

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0
    assert "tracked.txt" in res.stderr
    assert not receipt.exists(), "sweep or gate ran despite unstaged change"


def test_wrapper_fails_before_sweep_on_untracked_file(isolated_gate_env: dict[str, Any]) -> None:
    """Untracked non-ignored files must fail before the simulator sweep and be listed."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    env["GRADUS_STATIC_BASE"] = isolated_gate_env["base_commit"]

    (repo / "untracked.txt").write_text("stray file\n")

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0
    assert "untracked.txt" in res.stderr
    assert not receipt.exists(), "sweep or gate ran despite untracked file"


def test_wrapper_fails_before_sweep_on_wrong_pre_commit_to_ref(
    isolated_gate_env: dict[str, Any],
) -> None:
    """PRE_COMMIT_TO_REF pointing to a non-HEAD commit must fail before the simulator sweep."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    base_commit = isolated_gate_env["base_commit"]

    (repo / "tracked.txt").write_text("second commit\n")
    subprocess.run(
        ["git", "commit", "-am", "second commit"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )

    env["GRADUS_STATIC_BASE"] = base_commit
    env["PRE_COMMIT_TO_REF"] = base_commit

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode != 0
    assert "PRE_COMMIT_TO_REF" in res.stderr
    assert not receipt.exists(), "sweep or gate ran despite wrong PRE_COMMIT_TO_REF"


def test_wrapper_allow_dirty_override_warns_and_runs(isolated_gate_env: dict[str, Any]) -> None:
    """GRADUS_GATE_ALLOW_DIRTY=1 overrides dirty tree and ref mismatch with warnings."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    wrapper = isolated_gate_env["wrapper"]
    env = isolated_gate_env["run_env"].copy()
    base_commit = isolated_gate_env["base_commit"]

    (repo / "tracked.txt").write_text("second commit\n")
    subprocess.run(
        ["git", "commit", "-am", "second commit"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )
    (repo / "untracked.txt").write_text("stray file\n")

    env["GRADUS_STATIC_BASE"] = base_commit
    env["PRE_COMMIT_TO_REF"] = base_commit
    env["GRADUS_GATE_ALLOW_DIRTY"] = "1"

    res = subprocess.run([str(wrapper)], cwd=repo, env=env, capture_output=True, text=True)

    assert res.returncode == 0, f"override failed:\n{res.stderr}"
    assert "WARNING:" in res.stderr
    assert "untracked.txt" in res.stderr
    assert "PRE_COMMIT_TO_REF" in res.stderr
    receipt_text = receipt.read_text()
    assert "SWEEP_CALLED" in receipt_text
    assert "GATE_CALLED:" in receipt_text


def test_real_pre_commit_drives_pre_push_hook(
    isolated_gate_env: dict[str, Any], tmp_path: Path
) -> None:
    """A real `pre-commit run --hook-stage pre-push` enforces clean HEAD and ref matching."""
    repo = isolated_gate_env["repo"]
    receipt = isolated_gate_env["receipt"]
    env = isolated_gate_env["run_env"].copy()
    base_commit = isolated_gate_env["base_commit"]
    env["PRE_COMMIT_HOME"] = str(tmp_path / "pre-commit-home")
    env["GRADUS_STATIC_BASE"] = base_commit

    local_hook_config = "repos:\n  - repo: local\n    hooks:\n      - id: " + _hook_block(
        "pre-push-full-gate"
    )
    (repo / ".pre-commit-config.yaml").write_text(local_hook_config)
    subprocess.run(
        ["git", "add", ".pre-commit-config.yaml"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "commit", "-m", "add pre-push hook config"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
    )
    head_commit = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        env=env,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    pre_commit = _pre_commit_executable()

    # 1. Clean repo at HEAD passes through real pre-commit.
    clean_res = subprocess.run(
        [
            pre_commit,
            "run",
            "--hook-stage",
            "pre-push",
            "--from-ref",
            base_commit,
            "--to-ref",
            head_commit,
        ],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
    )
    assert clean_res.returncode == 0, (
        f"clean pre-commit run failed:\nSTDOUT:\n{clean_res.stdout}\nSTDERR:\n{clean_res.stderr}"
    )
    assert "SWEEP_CALLED" in receipt.read_text()
    assert "GATE_CALLED:" in receipt.read_text()

    # 2. Wrong --to-ref fails before sweep or gate.
    receipt.unlink()
    wrong_ref_res = subprocess.run(
        [
            pre_commit,
            "run",
            "--hook-stage",
            "pre-push",
            "--from-ref",
            base_commit,
            "--to-ref",
            base_commit,
        ],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
    )
    assert wrong_ref_res.returncode != 0
    assert "PRE_COMMIT_TO_REF" in (wrong_ref_res.stdout + wrong_ref_res.stderr)
    assert not receipt.exists()

    # 3. Staged change (which pre-commit does not stash) fails before sweep or gate.
    (repo / "staged.txt").write_text("staged\n")
    subprocess.run(["git", "add", "staged.txt"], cwd=repo, env=env, check=True, capture_output=True)
    staged_res = subprocess.run(
        [
            pre_commit,
            "run",
            "--hook-stage",
            "pre-push",
            "--from-ref",
            base_commit,
            "--to-ref",
            head_commit,
        ],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
    )
    assert staged_res.returncode != 0
    assert "staged.txt" in (staged_res.stdout + staged_res.stderr)
    assert not receipt.exists()

    # 4. Unstaged edit is stashed by pre-commit, so tracked content is clean HEAD.
    subprocess.run(
        ["git", "rm", "-f", "staged.txt"], cwd=repo, env=env, check=True, capture_output=True
    )
    (repo / "tracked.txt").write_text("unstaged edit\n")
    unstaged_res = subprocess.run(
        [
            pre_commit,
            "run",
            "--hook-stage",
            "pre-push",
            "--from-ref",
            base_commit,
            "--to-ref",
            head_commit,
        ],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
    )
    assert unstaged_res.returncode == 0, (
        f"pre-commit unstaged run failed:\nSTDOUT:\n{unstaged_res.stdout}\nSTDERR:\n{unstaged_res.stderr}"
    )
    assert "GATE_CALLED:" in receipt.read_text()
    assert (repo / "tracked.txt").read_text() == "unstaged edit\n"

    # 5. Untracked non-ignored file (not stashed by pre-commit) fails before sweep or gate.
    receipt.unlink()
    (repo / "untracked.txt").write_text("untracked\n")
    untracked_res = subprocess.run(
        [
            pre_commit,
            "run",
            "--hook-stage",
            "pre-push",
            "--from-ref",
            base_commit,
            "--to-ref",
            head_commit,
        ],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
    )
    assert untracked_res.returncode != 0
    assert "untracked.txt" in (untracked_res.stdout + untracked_res.stderr)
    assert not receipt.exists()


def test_pre_push_and_milestone_gate_modes_are_explicit() -> None:
    """The wrapper runs headless; the milestone default keeps all three UI legs."""
    gate = (ROOT / "app" / "test-gate.sh").read_text()
    wrapper = WRAPPER.read_text()

    assert "caffeinate -disu bash app/test-gate.sh --headless" in wrapper
    assert 'GATE_MODE="milestone"' in gate
    assert 'HEADLESS_SKIPPED_LEG_NAMES=("GradusMacUI" "GradusiOS-iPad" "GradusiOSUI")' in gate
    assert "--headless" in gate
    assert "expected_counting_leg_count" in gate


def test_readme_gradus_options_exist_in_the_cli() -> None:
    """Every command-line option shown for gradus/monitor exists in the parser."""
    parser_source = (ROOT / "gradus" / "__main__.py").read_text()
    known_options = {
        "--" + name for name in re.findall(r'add_argument\(\s*"--([a-z0-9-]+)"', parser_source)
    }
    known_options.add("--help")

    commands: list[str] = []
    logical = ""
    in_bash = False
    for line in README.read_text().splitlines():
        stripped = line.strip()
        if stripped.startswith("```"):
            if logical:
                commands.append(logical)
                logical = ""
            in_bash = stripped == "```bash"
            continue
        if not in_bash:
            continue
        continued = line.rstrip().endswith("\\")
        piece = line.rstrip()[:-1] if continued else line
        logical = f"{logical} {piece}".strip()
        if not continued:
            commands.append(logical)
            logical = ""
    if logical:
        commands.append(logical)

    seen: set[str] = set()
    for command in commands:
        if not re.search(
            r"(?:python3?\s+-m\s+gradus\b|(?:^|\s)\./monitor\b|\bgradus\s+--)",
            command,
        ):
            continue
        for option in re.findall(r"--[a-z][a-z0-9-]*", command):
            assert option in known_options, (
                f"README documents unknown CLI option {option}: {command}"
            )
            seen.add(option)
    assert {"--json", "--refresh-snapshot", "--history-at"} <= seen


def test_ios_scheme_includes_widget_tests_for_local_and_optional_hosted_runs() -> None:
    """The shared iOS scheme executes widget tests in every environment."""
    project = (ROOT / "app/project.yml").read_text()
    schemes = project.split("schemes:\n", maxsplit=1)[1]
    ios_scheme = schemes.split("  GradusiOS:\n", maxsplit=1)[1].split(
        "\n  GradusWidget:\n", maxsplit=1
    )[0]
    shared_scheme = (
        ROOT / "app/Gradus.xcodeproj/xcshareddata/xcschemes/GradusiOS.xcscheme"
    ).read_text()

    assert "- GradusWidgetTests" in ios_scheme
    assert 'BuildableName = "GradusWidgetTests.xctest"' in shared_scheme
    assert 'BlueprintName = "GradusWidgetTests"' in shared_scheme
