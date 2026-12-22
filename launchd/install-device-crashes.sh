#!/usr/bin/env bash
# Install or remove the agent that collects Gradus iPhone and iPad crash reports.
#
# Same conventions as install.sh: paths are local to this checkout and this
# user's launchd domain, and the GRADUS_* overrides exist so tests stay hermetic.
set -euo pipefail

readonly LABEL="local.gradus-device-crashes"
# shellcheck disable=SC2155
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="${GRADUS_REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
readonly INSTALL_HOME="${GRADUS_HOME:-$HOME}"
readonly PYTHON_PATH="${GRADUS_PYTHON_PATH:-/opt/homebrew/bin/python3}"
readonly LAUNCHCTL="${GRADUS_LAUNCHCTL:-launchctl}"
readonly COLLECTOR="$REPO_ROOT/app/device_crashes.py"
# shellcheck disable=SC2155
readonly DOMAIN="gui/$(id -u)"
readonly JOB="$DOMAIN/$LABEL"
readonly PLIST="$INSTALL_HOME/Library/LaunchAgents/$LABEL.plist"
readonly LOG_DIR="$INSTALL_HOME/Library/Logs/homelab/gradus"

usage() {
  cat <<'USAGE'
Usage: launchd/install-device-crashes.sh [install|uninstall]

Install renders and bootstraps the crash collector (every 600 seconds, no run
at load). Uninstall bootouts the agent and removes only its plist.
USAGE
}

progress() {
  printf '[%s] gradus launchd: %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

sed_escape() {
  printf '%s' "$1" | sed -e 's/[\\/&|]/\\&/g'
}

require_launchctl() {
  command -v "$LAUNCHCTL" >/dev/null || {
    printf 'FAIL: launchctl command is unavailable: %s\n' "$LAUNCHCTL" >&2
    return 69
  }
}

require_collector() {
  [[ -x "$PYTHON_PATH" ]] || {
    printf 'FAIL: Python is not executable: %s\n' "$PYTHON_PATH" >&2
    return 66
  }
  [[ -f "$COLLECTOR" ]] || {
    printf 'FAIL: collector is missing: %s\n' "$COLLECTOR" >&2
    return 66
  }
}

render_if_changed() {
  local temporary
  temporary="$(mktemp "${TMPDIR:-/tmp}/gradus-launchd.XXXXXX")"
  sed \
    -e "s|__GRADUS_PYTHON_PATH__|$(sed_escape "$PYTHON_PATH")|g" \
    -e "s|__GRADUS_SCRIPT_PATH__|$(sed_escape "$COLLECTOR")|g" \
    -e "s|__GRADUS_REPO_ROOT__|$(sed_escape "$REPO_ROOT")|g" \
    -e "s|__GRADUS_STDOUT_PATH__|$(sed_escape "$LOG_DIR/device-crashes-stdout.log")|g" \
    -e "s|__GRADUS_STDERR_PATH__|$(sed_escape "$LOG_DIR/device-crashes-stderr.log")|g" \
    "$SCRIPT_DIR/$LABEL.plist.in" >"$temporary"
  if ! cmp -s "$temporary" "$PLIST" 2>/dev/null; then
    install -m 644 "$temporary" "$PLIST"
    progress "rendered $PLIST"
  fi
  rm -f "$temporary"
}

job_state() {
  local output status
  if output="$("$LAUNCHCTL" print "$JOB" 2>&1)"; then
    printf 'loaded\n'
    return 0
  fi
  status=$?
  case "$output" in
    *"Could not find service"*|*"No such process"*) printf 'absent\n' ;;
    *)
      printf 'FAIL: could not query launchctl state for %s (exit %s).\n' "$LABEL" "$status" >&2
      printf 'unknown\n'
      ;;
  esac
}

install_agent() {
  require_launchctl
  require_collector
  mkdir -p "$(dirname "$PLIST")" "$LOG_DIR"
  render_if_changed
  plutil -lint "$PLIST" >/dev/null

  case "$(job_state)" in
    loaded)
      progress "reloading $LABEL"
      "$LAUNCHCTL" bootout "$JOB"
      ;;
    absent) ;;
    *) return 70 ;;
  esac

  "$LAUNCHCTL" bootstrap "$DOMAIN" "$PLIST"
  [[ "$(job_state)" == "loaded" ]] || {
    printf 'FAIL: launchctl did not retain %s after bootstrap.\n' "$LABEL" >&2
    return 70
  }
  progress "installed $LABEL (every 600s)"
}

uninstall_agent() {
  require_launchctl
  case "$(job_state)" in
    loaded)
      progress "removing $LABEL"
      "$LAUNCHCTL" bootout "$JOB"
      ;;
    absent) ;;
    *) return 70 ;;
  esac
  [[ "$(job_state)" == "absent" ]] || {
    printf 'FAIL: launchctl still lists %s after bootout.\n' "$LABEL" >&2
    return 70
  }
  rm -f "$PLIST"
  progress "removed plist"
}

case "${1:-install}" in
  install) install_agent ;;
  uninstall) uninstall_agent ;;
  -h|--help) usage ;;
  *) printf 'FAIL: unknown command: %s\n' "$1" >&2; usage >&2; exit 64 ;;
esac
