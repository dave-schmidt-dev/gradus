#!/usr/bin/env bash
# Retained under this filename because the installed pre-push hook points here.
# Authoritative pre-push gate. Every push selects the routine --headless gate:
# it keeps all static, hermetic, SwiftPM, macOS/iOS unit, widget, and image
# snapshot legs while never running host HID, screen capture, or XCUITest. The
# full milestone journeys stay available through `bash app/test-gate.sh` with
# no mode option.
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"
# Git exports GIT_DIR to hooks run from a linked worktree. Left set, it
# leaks into every fixture repository the gate creates, so a fixture's own
# `git rev-parse` resolves to this checkout instead. The gate already runs
# from the repository root, which Git resolves on its own.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

base="${GRADUS_STATIC_BASE:-}"
if [[ -z "$base" ]]; then
  if ! upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)"; then
    echo "FAIL: pre-push full gate cannot resolve this branch's upstream; set GRADUS_STATIC_BASE to the comparison commit" >&2
    exit 2
  fi
  if ! base="$(git merge-base HEAD "$upstream")" || [[ -z "$base" ]]; then
    echo "FAIL: pre-push full gate cannot find a merge base between HEAD and $upstream; set GRADUS_STATIC_BASE explicitly" >&2
    exit 2
  fi
  echo "==> Pre-push full Gradus gate: upstream=$upstream base=$base" >&2
else
  echo "==> Pre-push full Gradus gate: using explicit GRADUS_STATIC_BASE=$base" >&2
fi

if ! git cat-file -e "$base^{commit}" 2>/dev/null; then
  echo "FAIL: pre-push full gate comparison base is not a valid Git commit: $base" >&2
  exit 2
fi

export GRADUS_STATIC_BASE="$base"

# The gate tests the working folder. pre-commit stashes unstaged edits before
# running this hook, leaving HEAD plus staged changes and untracked files;
# direct invocations also see unstaged edits. Refuse to validate anything other
# than clean HEAD unless explicitly overridden.
dirty_status="$(git status --porcelain)"
if [[ -n "$dirty_status" ]]; then
  if [[ "${GRADUS_GATE_ALLOW_DIRTY:-}" == "1" ]]; then
    echo "WARNING: GRADUS_GATE_ALLOW_DIRTY=1 set; continuing with dirty working tree:" >&2
    printf '%s\n' "$dirty_status" >&2
  else
    echo "FAIL: pre-push full gate requires a clean working tree (set GRADUS_GATE_ALLOW_DIRTY=1 to override):" >&2
    printf '%s\n' "$dirty_status" >&2
    exit 2
  fi
fi

if [[ -n "${PRE_COMMIT_TO_REF:-}" ]]; then
  head_commit="$(git rev-parse --verify 'HEAD^{commit}')"
  to_ref_commit="$(git rev-parse --verify --quiet "${PRE_COMMIT_TO_REF}^{commit}" 2>/dev/null || true)"
  if [[ -z "$to_ref_commit" || "$to_ref_commit" != "$head_commit" ]]; then
    if [[ "${GRADUS_GATE_ALLOW_DIRTY:-}" == "1" ]]; then
      echo "WARNING: GRADUS_GATE_ALLOW_DIRTY=1 set; continuing although PRE_COMMIT_TO_REF=$PRE_COMMIT_TO_REF (${to_ref_commit:-unresolvable}) does not match HEAD ($head_commit)" >&2
    else
      echo "FAIL: pre-push full gate tests HEAD ($head_commit), but PRE_COMMIT_TO_REF=$PRE_COMMIT_TO_REF (${to_ref_commit:-unresolvable}) is not HEAD (set GRADUS_GATE_ALLOW_DIRTY=1 to override)" >&2
      exit 2
    fi
  fi
fi

"$SCRIPT_DIR/sweep-gradus-gate-simulators.sh"

progress_device="${GRADUS_PROGRESS_DEVICE:-}"
if [[ -z "$progress_device" && ! -t 1 && ! -t 2 ]] && { : > /dev/tty; } 2>/dev/null; then
  progress_device="/dev/tty"
fi

if [[ -n "$progress_device" ]]; then
  caffeinate -disu bash app/test-gate.sh --headless 2>&1 | tee "$progress_device" || {
    statuses=("${PIPESTATUS[@]}")
    if [[ "${statuses[0]}" -ne 0 ]]; then
      exit "${statuses[0]}"
    fi
    exit "${statuses[1]}"
  }
  exit 0
fi

exec caffeinate -disu bash app/test-gate.sh --headless
