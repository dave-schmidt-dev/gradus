#!/usr/bin/env bash
# Hermetic tests for the counting-leg assertion in test-gate.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATE_SCRIPT="$SCRIPT_DIR/test-gate.sh"
failure_count=0
diagnostic_test_root="$(mktemp -d "${TMPDIR:-/tmp}/gradus-gate-diagnostics.XXXXXX")"
trap 'rm -rf "$diagnostic_test_root"' EXIT INT TERM
export GRADUS_TEST_GATE_DIAGNOSTIC_ROOT="$diagnostic_test_root/evidence/test-gate"

fail() {
  echo "FAIL: $1" >&2
  failure_count=$((failure_count + 1))
}

expect_failure() {
  local description="$1"
  shift
  if "$@"; then
    fail "$description unexpectedly passed"
  fi
}

validate_routine_test_diagnostics_policy() {
  local gate_path="$1"
  awk '
    {
      if (!active && $0 !~ /^[[:space:]]*#/ &&
          $0 !~ /^[[:space:]]*echo([[:space:]]|$)/ &&
          $0 ~ /(^|[[:space:]])xcodebuild test([[:space:]]|$)/) {
        active = 1
        has_policy = 0
        start_line = NR
      }
      if (active) {
        if ($0 ~ /(^|[[:space:]])-collect-test-diagnostics never([[:space:]]|$)/) {
          has_policy = 1
        }
        if ($0 !~ /\\[[:space:]]*$/) {
          invocation_count++
          if (!has_policy) {
            printf "missing -collect-test-diagnostics never for xcodebuild test at line %d\n", start_line > "/dev/stderr"
            failed = 1
          }
          active = 0
        }
      }
    }
    END {
      if (active) {
        printf "unterminated xcodebuild test invocation at line %d\n", start_line > "/dev/stderr"
        failed = 1
      }
      if (invocation_count == 0) {
        print "no routine xcodebuild test invocations found" > "/dev/stderr"
        failed = 1
      }
      exit failed
    }
  ' "$gate_path"
}

emit_report() {
  local reporter="$1"
  local count="$2"
  case "$reporter" in
    swift-testing) printf 'Test run with %s tests\n' "$count" ;;
    pytest) printf '%s passed\n' "$count" ;;
    xctest) printf 'Executed %s tests\n** TEST SUCCEEDED **\n' "$count" ;;
    aggregate-xctest-swift)
      printf 'Test run with %s tests\nExecuted 3 tests\n** TEST SUCCEEDED **\n' "$((count - 3))"
      ;;
    *)
      echo "FAIL: unknown reporter '$reporter'" >&2
      return 1
      ;;
  esac
}

emit_absent_report() {
  printf 'command completed successfully\n'
}

# A sourced gate must not change either the caller's directory or shell
# options. Deliberately start with different options from the live gate.
if ! bash -c '
  set +e +u
  set +o pipefail
  expected_cwd="$PWD"
  expected_flags="$-"
  expected_options="$(set -o)"
  source "$1"
  [[ "$PWD" == "$expected_cwd" ]]
  [[ "$-" == "$expected_flags" ]]
  [[ "$(set -o)" == "$expected_options" ]]
' bash "$GATE_SCRIPT"; then
  fail "sourcing test-gate.sh changed the caller's cwd or shell options"
fi

# shellcheck source=./test-gate.sh
source "$GATE_SCRIPT"
validate_counting_leg_declarations || fail "live counting-leg declarations are invalid"
validate_density_image_snapshot_selectors || fail "live density image snapshot selectors are invalid"
validate_routine_test_diagnostics_policy "$GATE_SCRIPT" ||
  fail "routine xcodebuild test invocations must disable automatic diagnostics"
missing_diagnostics_gate="$diagnostic_test_root/missing-test-diagnostics.sh"
if ! awk '
  !removed && /^[[:space:]]*-collect-test-diagnostics never([[:space:]]|$)/ {
    removed = 1
    next
  }
  { print }
  END { if (!removed) exit 1 }
' "$GATE_SCRIPT" >"$missing_diagnostics_gate"; then
  fail "could not create missing-diagnostics self-check fixture"
elif validate_routine_test_diagnostics_policy "$missing_diagnostics_gate" 2>/dev/null; then
  fail "diagnostics policy self-check accepted an invocation with the option removed"
fi
stale_gate_transcript="$TMPDIR/gradus-test-gate.stale"
: >"$stale_gate_transcript"
touch -t 202001010000 "$stale_gate_transcript"
sweep_stale_test_gate_transcripts
[[ ! -e "$stale_gate_transcript" ]] || fail "gate did not sweep its stale transcript at startup"
if command -v lsof >/dev/null 2>&1; then
  open_gate_transcript="$TMPDIR/gradus-test-gate.open"
  : >"$open_gate_transcript"
  touch -t 202001010000 "$open_gate_transcript"
  exec 9<"$open_gate_transcript"
  sweep_stale_test_gate_transcripts
  [[ -e "$open_gate_transcript" ]] || fail "gate swept an open stale transcript"
  exec 9<&-
  sweep_stale_test_gate_transcripts
  [[ ! -e "$open_gate_transcript" ]] || fail "gate did not sweep a closed stale transcript"
fi

age_test_tree() {
  find "$1" -depth -exec touch -t 202001010000 {} +
}

write_workspace_info() {
  local directory="$1" workspace="$2"
  mkdir -p "$directory/Index.noindex"
  cat >"$directory/info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>WorkspacePath</key><string>$workspace</string></dict></plist>
PLIST
}

if command -v lsof >/dev/null 2>&1; then
  gate_derived_tmp="$diagnostic_test_root/gate-derived-sweep"
  gate_derived_stale="$gate_derived_tmp/gate-derived-data.gradus-stale"
  gate_derived_recent="$gate_derived_tmp/gate-derived-data.gradus-recent"
  gate_derived_open="$gate_derived_tmp/gate-derived-data.gradus-open"
  gate_derived_other="$gate_derived_tmp/gate-derived-data.other-project"
  other_project="$diagnostic_test_root/Other.xcodeproj"
  mkdir -p "$gate_derived_tmp" "$other_project"
  write_workspace_info "$gate_derived_stale" "$GATE_SCRIPT_DIR/Gradus.xcodeproj"
  write_workspace_info "$gate_derived_recent" "$GATE_SCRIPT_DIR/Gradus.xcodeproj"
  write_workspace_info "$gate_derived_open" "$GATE_SCRIPT_DIR/Gradus.xcodeproj"
  write_workspace_info "$gate_derived_other" "$other_project"
  : >"$gate_derived_stale/Index.noindex/old.db"
  : >"$gate_derived_recent/Index.noindex/old.db"
  : >"$gate_derived_open/Index.noindex/open.db"
  : >"$gate_derived_other/Index.noindex/old.db"
  age_test_tree "$gate_derived_stale"
  age_test_tree "$gate_derived_recent"
  age_test_tree "$gate_derived_open"
  age_test_tree "$gate_derived_other"
  : >"$gate_derived_recent/Index.noindex/recent.db"
  exec 17<"$gate_derived_open/Index.noindex/open.db"
  prior_tmpdir="$TMPDIR"
  TMPDIR="$gate_derived_tmp"
  export TMPDIR
  sweep_stale_gate_derived_data
  [[ ! -e "$gate_derived_stale" ]] || fail "gate kept stale Gradus-owned DerivedData"
  [[ -d "$gate_derived_recent" ]] || fail "gate swept DerivedData with a recent descendant"
  [[ -d "$gate_derived_open" ]] || fail "gate swept open DerivedData"
  [[ -d "$gate_derived_other" ]] || fail "gate swept DerivedData for another workspace"
  exec 17<&-
  sweep_stale_gate_derived_data
  [[ ! -e "$gate_derived_open" ]] || fail "gate kept closed stale Gradus-owned DerivedData"
  TMPDIR="$prior_tmpdir"
  export TMPDIR
fi

capture_script="$SCRIPT_DIR/scripts/capture-walkthrough.sh"
capture_sweep_definition="$(sed -n '/^sweep_stale_walkthrough_directories() {/,/^}/p' "$capture_script")"
[[ -n "$capture_sweep_definition" ]] || fail "walkthrough stale-sweep helper is missing"
eval "$capture_sweep_definition"
status() { printf '==> %s\n' "$*" >&2; }
if command -v lsof >/dev/null 2>&1; then
  walkthrough_tmp="$diagnostic_test_root/walkthrough-sweep"
  walkthrough_stale="$walkthrough_tmp/gradus-walkthrough.stale"
  walkthrough_recent="$walkthrough_tmp/gradus-walkthrough.recent"
  walkthrough_open="$walkthrough_tmp/gradus-walkthrough.open"
  mkdir -p "$walkthrough_stale/nested" "$walkthrough_recent/nested" "$walkthrough_open/nested"
  : >"$walkthrough_stale/nested/old.db"
  : >"$walkthrough_recent/nested/old.db"
  : >"$walkthrough_open/nested/open.db"
  age_test_tree "$walkthrough_stale"
  age_test_tree "$walkthrough_recent"
  age_test_tree "$walkthrough_open"
  : >"$walkthrough_recent/nested/recent.db"
  exec 18<"$walkthrough_open/nested/open.db"
  prior_tmpdir="$TMPDIR"
  TMPDIR="$walkthrough_tmp"
  export TMPDIR
  sweep_stale_walkthrough_directories
  [[ ! -e "$walkthrough_stale" ]] || fail "walkthrough kept stale temp output"
  [[ -d "$walkthrough_recent" ]] || fail "walkthrough swept a recent descendant"
  [[ -d "$walkthrough_open" ]] || fail "walkthrough swept open temp output"
  exec 18<&-
  sweep_stale_walkthrough_directories
  [[ ! -e "$walkthrough_open" ]] || fail "walkthrough kept closed stale temp output"
  TMPDIR="$prior_tmpdir"
  export TMPDIR

  capture_self_test_tmp="$diagnostic_test_root/capture-self-test-tmp"
  capture_self_test_stale="$capture_self_test_tmp/gradus-walkthrough.stale"
  mkdir -p "$capture_self_test_stale"
  touch -t 202001010000 "$capture_self_test_stale"
  TMPDIR="$capture_self_test_tmp" bash "$capture_script" --self-test >/dev/null
  [[ -d "$capture_self_test_stale" ]] || fail "walkthrough self-test ran the startup stale sweep"
  TMPDIR="$prior_tmpdir"
  export TMPDIR
fi

macos_pin_fixture="$diagnostic_test_root/macos-version"
printf '26.6.2\n' >"$macos_pin_fixture"
validate_macos_version_pin "$macos_pin_fixture" "26.6.2" ||
  fail "matching macOS version pin was rejected"
expect_failure "mismatching macOS version pin" \
  validate_macos_version_pin "$macos_pin_fixture" "26.6.3"
printf '27.2\n' >"$macos_pin_fixture"
validate_macos_version_pin "$macos_pin_fixture" "27.2" ||
  fail "matching two-component macOS version pin was rejected"
expect_failure "two-component pin against a patch release" \
  validate_macos_version_pin "$macos_pin_fixture" "27.2.1"
printf '26\n' >"$macos_pin_fixture"
expect_failure "malformed macOS version pin" \
  validate_macos_version_pin "$macos_pin_fixture" "26.6.2"
printf '26.6.2.1\n' >"$macos_pin_fixture"
expect_failure "four-component macOS version pin" \
  validate_macos_version_pin "$macos_pin_fixture" "26.6.2"
rm -f "$macos_pin_fixture"
expect_failure "missing macOS version pin" \
  validate_macos_version_pin "$macos_pin_fixture" "26.6.2"
grep -Fq 'PINNED_MACOS_VERSION_PATH="$GATE_SCRIPT_DIR/.macos-version"' "$GATE_SCRIPT" ||
  fail "macOS version pin path is not rooted in the gate script directory"
grep -Fq 'sw_vers -productVersion' "$GATE_SCRIPT" ||
  fail "macOS preflight does not read sw_vers -productVersion"
grep -Fq 'validate_macos_version_pin "$PINNED_MACOS_VERSION_PATH" "$active_macos_version"' "$GATE_SCRIPT" ||
  fail "macOS preflight does not validate the active version against its pin"
macos_preflight_line="$(grep -n 'validate_macos_version_pin "$PINNED_MACOS_VERSION_PATH"' "$GATE_SCRIPT" | cut -d: -f1)"
xcodegen_line="$(grep -n '^[[:space:]]*xcodegen generate' "$GATE_SCRIPT" | cut -d: -f1)"
[[ -n "$macos_preflight_line" && -n "$xcodegen_line" && "$macos_preflight_line" -lt "$xcodegen_line" ]] ||
  fail "macOS version preflight does not run before Xcode project generation"

diagnostics_sdk_fixture_gradus_kit="$diagnostic_test_root/projects/gradus/app/GradusKit"
diagnostics_sdk_fixture_manifest="$(diagnostics_sdk_manifest_path "$diagnostics_sdk_fixture_gradus_kit")"
mkdir -p "$diagnostics_sdk_fixture_gradus_kit" "$diagnostic_test_root/projects/apple_developer/diagnostics_contracts/swift"
diagnostics_sdk_resolved_fixture_manifest="$(cd -P "$(dirname "$diagnostics_sdk_fixture_manifest")" && pwd)/$(basename "$diagnostics_sdk_fixture_manifest")"
diagnostics_sdk_expected_fixture_manifest="$(cd -P "$diagnostic_test_root/projects/apple_developer/diagnostics_contracts/swift" && pwd)/Package.swift"
[[ "$diagnostics_sdk_resolved_fixture_manifest" == "$diagnostics_sdk_expected_fixture_manifest" ]] ||
  fail "diagnostics SDK preflight path does not match GradusKit's local package dependency"
diagnostics_sdk_missing_output="$diagnostic_test_root/diagnostics-sdk-missing.log"
if preflight_diagnostics_sdk_manifest "$diagnostics_sdk_fixture_manifest" >"$diagnostics_sdk_missing_output" 2>&1; then
  fail "missing sibling diagnostics SDK manifest unexpectedly passed"
fi
grep -Fq "required sibling apple_developer diagnostics SDK Package.swift is missing or unreadable" "$diagnostics_sdk_missing_output" ||
  fail "missing sibling diagnostics SDK manifest did not report the actionable message"
mkdir -p "$(dirname "$diagnostics_sdk_fixture_manifest")"
printf '// hermetic readability fixture\n' >"$diagnostics_sdk_fixture_manifest"
preflight_diagnostics_sdk_manifest "$diagnostics_sdk_fixture_manifest" ||
  fail "readable sibling diagnostics SDK manifest was rejected"
diagnostics_sdk_preflight_line="$(grep -n '^[[:space:]]*preflight_diagnostics_sdk_manifest "$diagnostics_sdk_manifest"' "$GATE_SCRIPT" | cut -d: -f1)"
stale_transcript_sweep_line="$(grep -n '^[[:space:]]*sweep_stale_test_gate_transcripts$' "$GATE_SCRIPT" | cut -d: -f1)"
static_checks_line="$(grep -n '^[[:space:]]*gate_step static-checks run_changed_swift_static_checks$' "$GATE_SCRIPT" | cut -d: -f1)"
[[ -n "$diagnostics_sdk_preflight_line" && -n "$stale_transcript_sweep_line" &&
   -n "$static_checks_line" && "$diagnostics_sdk_preflight_line" -lt "$stale_transcript_sweep_line" &&
   "$diagnostics_sdk_preflight_line" -lt "$static_checks_line" ]] ||
  fail "diagnostics SDK preflight does not run before gate work"

emit_failed_diagnostic_fixture() {
  printf 'credential-free failure detail\n'
  return 37
}
if assert_counting_leg "swift-testing" emit_failed_diagnostic_fixture; then
  fail "failed counting leg unexpectedly passed"
fi
diagnostic_path="$(find "$GRADUS_TEST_GATE_DIAGNOSTIC_ROOT" -type f -name 'swift-testing-*.log' -print -quit)"
[[ -n "$diagnostic_path" && "$(cat "$diagnostic_path")" == "credential-free failure detail" ]] ||
  fail "failed counting leg did not preserve its diagnostic output"
[[ -z "$diagnostic_path" || "$(/usr/bin/stat -f '%Lp' "$diagnostic_path")" == "600" ]] ||
  fail "counting-leg diagnostic output was not written 0600"

# If the evidence destination itself is unusable, neither the original
# transcript nor a partial diagnostic copy may remain in TMPDIR.
unpreservable_diagnostic_root="$diagnostic_test_root/not-a-directory"
: >"$unpreservable_diagnostic_root"
unpreservable_tmp="$diagnostic_test_root/unpreservable-tmp"
mkdir -p "$unpreservable_tmp"
if ! (
  TMPDIR="$unpreservable_tmp"
  GRADUS_TEST_GATE_DIAGNOSTIC_ROOT="$unpreservable_diagnostic_root"
  export TMPDIR GRADUS_TEST_GATE_DIAGNOSTIC_ROOT
  emit_unpreservable_diagnostic_fixture() {
    printf 'credential-free unpreserved failure detail\n'
    return 37
  }
  if assert_counting_leg "swift-testing" emit_unpreservable_diagnostic_fixture; then
    exit 1
  fi
  leftover_gate_transcript="$(find "$TMPDIR" -maxdepth 1 -type f -name 'gradus-test-gate.*' -print -quit)"
  [[ -z "$leftover_gate_transcript" ]]
); then
  fail "counting-leg transcript remained after diagnostic preservation failed"
fi

# A TERM during an active counting leg must remove its temporary transcript.
signal_test_root="$diagnostic_test_root/signal-cleanup"
signal_tmp="$signal_test_root/tmp"
signal_marker="$signal_test_root/entered"
mkdir -p "$signal_tmp"
(
  TMPDIR="$signal_tmp"
  export TMPDIR
  # shellcheck source=./test-gate.sh
  source "$GATE_SCRIPT"
  COUNTING_LEG_NAMES=("signal-cleanup")
  COUNTING_LEG_REPORTERS=("pytest")
  COUNTING_LEG_MINIMUMS=(1)
  COUNTING_LEG_SOURCES=("selfcheck-fixture")
  wait_for_signal_fixture() {
    printf '%s\n' "$(/bin/sh -c 'printf "%s\n" "$PPID"')" >"$signal_marker"
    exec sleep 5
  }
  assert_counting_leg "signal-cleanup" wait_for_signal_fixture
) >"$signal_test_root/output" 2>&1 &
signal_pid=$!
signal_attempt=0
while [[ ! -s "$signal_marker" ]] && ((signal_attempt < 500)); do
  sleep 0.01
  ((signal_attempt += 1))
done
if [[ -s "$signal_marker" ]]; then
  signal_child_pid="$(<"$signal_marker")"
  [[ "$signal_child_pid" =~ ^[1-9][0-9]*$ ]] || fail "signal fixture did not publish its child PID"
  kill -TERM "$signal_pid" 2>/dev/null || true
  kill -TERM "$signal_child_pid" 2>/dev/null || true
  set +e
  wait "$signal_pid"
  signal_status=$?
  set -e
  [[ "$signal_status" -eq 143 ]] || fail "counting leg did not exit 143 after TERM"
else
  kill -TERM "$signal_pid" 2>/dev/null || true
  wait "$signal_pid" 2>/dev/null || true
  fail "signal cleanup fixture did not enter its counting leg"
fi
signal_transcript="$(find "$signal_tmp" -maxdepth 1 -type f -name 'gradus-test-gate.*' -print -quit)"
[[ -z "$signal_transcript" ]] || fail "counting leg leaked its transcript after TERM"

# Regression: the executable gate cd's into app/ before a failed leg is
# preserved. The default diagnostic root must remain the repository root even
# when the script was sourced through a relative path and the caller is now in
# app/. Keep the fixture in the real repository so this catches a path that
# only looks correct under the temporary override above, then remove its log.
default_diagnostic_root="$PROJECT_ROOT/.release-state/evidence/test-gate"
default_diagnostic_leg="default-root-regression-${BASHPID:-$$}-${RANDOM:-0}"
default_diagnostic_status=0
(
  cd "$PROJECT_ROOT"
  unset GRADUS_TEST_GATE_DIAGNOSTIC_ROOT
  # Deliberately use the relative path that the executable gate receives.
  source app/test-gate.sh
  cd app
  # Declare this synthetic leg only in the isolated fixture shell. It passes
  # assert_counting_leg's normal lookup without changing the live manifest.
  COUNTING_LEG_NAMES+=("$default_diagnostic_leg")
  COUNTING_LEG_REPORTERS+=("pytest")
  COUNTING_LEG_MINIMUMS+=(1)
  COUNTING_LEG_SOURCES+=("selfcheck-fixture")
  emit_default_root_failure() {
    printf 'credential-free default-root failure\n'
    return 37
  }
  assert_counting_leg "$default_diagnostic_leg" emit_default_root_failure
) || default_diagnostic_status=$?
[[ "$default_diagnostic_status" -ne 0 ]] ||
  fail "default diagnostic-root failure fixture unexpectedly passed"
default_diagnostic_path=""
if [[ -d "$default_diagnostic_root" ]]; then
  default_diagnostic_path="$(find "$default_diagnostic_root" -type f -name "${default_diagnostic_leg}-*.log" -print -quit 2>/dev/null || true)"
fi
[[ -n "$default_diagnostic_path" && "$(cat "$default_diagnostic_path")" == "credential-free default-root failure" ]] ||
  fail "default diagnostic root did not preserve its failure output under the repository"
[[ -z "$default_diagnostic_path" || "$(/usr/bin/stat -f '%Lp' "$default_diagnostic_path")" == "600" ]] ||
  fail "default diagnostic output was not written 0600"
[[ -z "$default_diagnostic_path" ]] || rm -f "$default_diagnostic_path"

# The one semantic density-label assertion stays in the iPhone unit suite.
# Every selected canonical image test must contain one image assertion, and the
# gate must derive both destination selectors from this single list.
snapshot_test_names="$(awk '
  /^@Test func / {
    if (name != "" && has_image_assertion) print name
    name = $3
    sub(/\(\).*/, "", name)
    has_image_assertion = 0
    next
  }
  /assertIOSSnapshot\(/ { has_image_assertion = 1 }
  END { if (name != "" && has_image_assertion) print name }
' "$SCRIPT_DIR/GradusiOSTests/DensityLayoutSnapshotTests.swift")"
snapshot_test_count="$(printf '%s\n' "$snapshot_test_names" | sed '/^$/d' | wc -l | tr -d ' ')"
[[ "$snapshot_test_count" -eq "${#DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}" ]] ||
  fail "density image selector count does not match image assertion count"
snapshot_selector_names="$(printf '%s\n' "${DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}" |
  sed -E 's#^GradusiOSTests/##; s/\(\)$//' | sort)"
if [[ "$(printf '%s\n' "$snapshot_test_names" | sed '/^$/d' | sort)" != "$snapshot_selector_names" ]]; then
  fail "density image selectors do not exactly match source image assertions"
fi
grep -Fq '"${density_snapshot_skip_args[@]}"' "$GATE_SCRIPT" ||
  fail "iPhone does not derive density snapshot exclusions from the shared selector list"
grep -Fq 'assert_counting_leg "GradusiOS-DensityPhone"' "$GATE_SCRIPT" ||
  fail "dedicated phone density snapshot leg is missing"
grep -Fq 'assert_counting_leg "GradusiOS-DensityPad"' "$GATE_SCRIPT" ||
  fail "dedicated pad density snapshot leg is missing"

# The two iOS destinations are separate evidence, not interchangeable labels.
# Keep the destination contract structural so a copied iPhone command cannot
# silently make the iPad leg green (or vice versa).
validate_ios_destination_contract() {
  local gate_path="$1"
  local iphone_block density_phone_block density_pad_block widget_block ipad_block iphone_ui_block
  iphone_block="$(sed -n '/assert_counting_leg "GradusiOS-iPhone"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  density_phone_block="$(sed -n '/assert_counting_leg "GradusiOS-DensityPhone"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  density_pad_block="$(sed -n '/assert_counting_leg "GradusiOS-DensityPad"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  widget_block="$(sed -n '/assert_counting_leg "GradusWidget"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  ipad_block="$(sed -n '/assert_counting_leg "GradusiOS-iPad"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  iphone_ui_block="$(sed -n '/assert_counting_leg "GradusiOSUI"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"

  [[ "$iphone_block" == *'-destination "platform=iOS Simulator,id=$sim_udid"'* ]] ||
    return 1
  [[ "$widget_block" == *'-destination "platform=iOS Simulator,id=$sim_udid"'* ]] ||
    return 1
  [[ "$density_phone_block" == *'-destination "platform=iOS Simulator,id=$sim_udid"'* ]] ||
    return 1
  [[ "$density_phone_block" == *'"${density_phone_only_args[@]}"'* ]] ||
    return 1
  [[ "$density_pad_block" == *'-destination "platform=iOS Simulator,id=$ipad_udid"'* ]] ||
    return 1
  [[ "$density_pad_block" == *'"${density_pad_only_args[@]}"'* ]] ||
    return 1
  [[ "$widget_block" == *'-scheme GradusWidget'* ]] || return 1
  [[ "$widget_block" == *'-only-testing:GradusWidgetTests'* ]] || return 1
  [[ "$ipad_block" == *'-destination "platform=iOS Simulator,id=$ipad_udid"'* ]] ||
    return 1
  [[ "$iphone_ui_block" == *'-destination "platform=iOS Simulator,id=$sim_udid"'* ]] ||
    return 1
  [[ "$iphone_ui_block" == *'-only-testing:GradusiOSUITests'* ]] ||
    return 1
  [[ "$ipad_block" == *'-only-testing:GradusiOSUITests'* ]] ||
    return 1
  [[ "$iphone_block" == *'"${density_snapshot_skip_args[@]}"'* ]] ||
    return 1
}

validate_ios_destination_contract "$GATE_SCRIPT" ||
  fail "iPhone/iPad destination or UI-selector contract is incomplete"

# Every Xcode test leg must use one fresh, run-scoped DerivedData directory.
# Without it, snapshot resources or a stale Mac XCTest runner can survive a
# source/signing change and make the release gate exercise the wrong bundle.
validate_derived_data_contract() {
  local gate_path="$1" leg block
  grep -Fq 'derived_data_dir="$(gate_derived_data)"' "$gate_path" ||
    return 1
  grep -Fq 'rm -rf "$derived_data_dir"' "$gate_path" || return 1
  for leg in GradusMac GradusRefreshAgent GradusiOS-iPhone GradusiOS-DensityPhone GradusiOS-DensityPad GradusWidget GradusiOS-iPad GradusiOSUI; do
    block="$(sed -n "/assert_counting_leg \"$leg\"/,/CODE_SIGNING_ALLOWED=NO/p" "$gate_path")"
    [[ "$block" == *'-derivedDataPath "$derived_data_dir"'* ]] || return 1
  done
}

validate_derived_data_contract "$GATE_SCRIPT" ||
  fail "Xcode test legs are not isolated in fresh run-scoped DerivedData"

validate_widget_contract() {
  local gate_path="$1" project_path="$2" source_root="$3"
  local widget_block ios_block widget_target tests_target widget_scheme embed_count
  widget_block="$(sed -n '/assert_counting_leg "GradusWidget"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  ios_block="$(sed -n '/^  GradusiOS:$/,/^  GradusWidget:$/p' "$project_path")"
  widget_target="$(awk '/^  GradusWidget:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t { print }' "$project_path")"
  tests_target="$(awk '/^  GradusWidgetTests:/ { in_t=1; next } in_t && /^schemes:$/ { exit } in_t { print }' "$project_path")"
  widget_scheme="$(awk '/^schemes:$/ { in_s=1; next } in_s && /^  GradusWidget:$/ { in_w=1; next } in_w && /^  [A-Za-z0-9_]+:/ { exit } in_w { print }' "$project_path")"
  embed_count="$(grep -Fxc -- '      - target: GradusWidget' "$project_path" || true)"

  local widget_source_dir widget_source_file tests_source_dir
  widget_source_dir="$(awk '/^  GradusWidget:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t && /path:/ { for (i=1; i<=NF; i++) if ($i == "path:") { print $(i+1); exit } }' "$project_path")"
  widget_source_file="$(awk '/^  GradusWidget:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t && /includes:/ { for (i=1; i<=NF; i++) if ($i == "includes:") { val=$(i+1); gsub(/[\[\],]/, "", val); print val; exit } }' "$project_path")"
  tests_source_dir="$(awk '/^  GradusWidgetTests:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t && /sources:/ { for (i=1; i<=NF; i++) if ($i == "sources:") { val=$(i+1); gsub(/[\[\],]/, "", val); print val; exit } }' "$project_path")"

  local mac_marketing ios_marketing widget_marketing ios_build widget_build
  mac_marketing="$(awk '/^  GradusMac:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t && /MARKETING_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "$project_path")"
  ios_marketing="$(awk '/^  GradusiOS:/ { in_t=1; next } in_t && /^  GradusWidget:/ { exit } in_t && /MARKETING_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "$project_path")"
  widget_marketing="$(awk '/^  GradusWidget:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t && /MARKETING_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "$project_path")"
  ios_build="$(awk '/^  GradusiOS:/ { in_t=1; next } in_t && /^  GradusWidget:/ { exit } in_t && /CURRENT_PROJECT_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "$project_path")"
  widget_build="$(awk '/^  GradusWidget:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t && /CURRENT_PROJECT_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "$project_path")"

  [[ "$widget_block" == *'-scheme GradusWidget'* ]] || return 1
  [[ "$widget_block" == *'-only-testing:GradusWidgetTests'* ]] || return 1
  [[ "$widget_block" == *'-destination "platform=iOS Simulator,id=$sim_udid"'* ]] || return 1
  [[ "$widget_block" == *'-derivedDataPath "$derived_data_dir"'* ]] || return 1
  [[ "$embed_count" -eq 1 ]] || return 1
  [[ "$ios_block" == *'- target: GradusWidget'* && "$ios_block" == *'embed: true'* ]] || return 1
  [[ "$widget_target" == *'type: app-extension'* ]] || return 1
  [[ "$widget_target" == *'APPLICATION_EXTENSION_API_ONLY: YES'* ]] || return 1
  [[ "$tests_target" == *'- target: GradusWidgetSupport'* ]] || return 1
  [[ "$widget_scheme" == *'- GradusWidgetTests'* ]] || return 1
  [[ -n "$widget_source_dir" && -n "$widget_source_file" ]] || return 1
  [[ -f "$source_root/$widget_source_dir/$widget_source_file" ]] || return 1
  [[ -n "$tests_source_dir" && -f "$source_root/$tests_source_dir/GradusWidgetTests.swift" ]] || return 1
  [[ -n "$mac_marketing" && "$mac_marketing" == "$ios_marketing" && "$ios_marketing" == "$widget_marketing" ]] || return 1
  [[ -n "$ios_build" && "$ios_build" == "$widget_build" ]] || return 1
  [[ "$(find "$source_root/GradusWidgetTests/__Snapshots__" -type f -name '*.png' | wc -l | tr -d ' ')" -eq 4 ]] || return 1
  ! grep -Eqr 'URLSession|CKContainer|CloudKit|import Security|Keychain|widgetURL|AppIntent|ActivityKit|aps-environment|UIBackgroundModes' \
    "$source_root/GradusWidget"
}

validate_widget_contract "$GATE_SCRIPT" "$SCRIPT_DIR/project.yml" "$SCRIPT_DIR" ||
  fail "widget target, selector, embed, source, snapshot, version parity, or isolation contract is incomplete"

validate_inv7_staging_contract() {
  local gate_path="$1" test_path="$SCRIPT_DIR/GradusMacTests/INV7Tests.swift" stage_block mac_leg_block snapshot_files snapshot_assertion_count
  stage_block="$(sed -n '/^[[:space:]]*# INV-7 runs inside/,/assert_counting_leg "GradusMac"/p' "$gate_path")"
  mac_leg_block="$(sed -n '/assert_counting_leg "GradusMac"/,/assert_counting_leg "GradusiOS-iPhone"/p' "$gate_path")"
  grep -Fq 'gradus_mac_inv7_source_root="$derived_data_dir/inv7-source/GradusMac"' "$gate_path" || return 1
  grep -Fq 'gradus_mac_snapshot_root="$derived_data_dir/snapshots/__Snapshots__"' "$gate_path" || return 1
  [[ "$stage_block" == *'/usr/bin/ditto "$GATE_REPO_ROOT/app/GradusMac/." "$gradus_mac_inv7_source_root"'* ]] || return 1
  [[ "$stage_block" == *'/usr/bin/ditto "$GATE_REPO_ROOT/app/GradusMacTests/__Snapshots__/." "$gradus_mac_snapshot_root"'* ]] || return 1
  [[ "$mac_leg_block" == *'env \
    TZ="America/New_York" \
    TEST_RUNNER_TZ="America/New_York" \
    GRADUS_DISABLE_PIPELINE=1 \
    TEST_RUNNER_GRADUS_INV7_SOURCE_ROOT="$gradus_mac_inv7_source_root" \
    TEST_RUNNER_GRADUS_SNAPSHOT_ROOT="$gradus_mac_snapshot_root" \
    TEST_RUNNER_GRADUS_BANKED_FIXTURE_PATH="$gradus_mac_banked_fixture_path" \
    xcodebuild test'* ]] || return 1
  grep -Fq 'environment[inv7SourceRootEnvironmentKey]' "$test_path" || return 1
  grep -Fq '!rawSourceRoot.isEmpty' "$test_path" || return 1
  grep -Fq 'fileExists(atPath: gradusMacDir.path, isDirectory: &isDirectory)' "$test_path" || return 1

  snapshot_files=(
    "$SCRIPT_DIR/GradusMacTests/MenuContentSnapshotTests.swift"
    "$SCRIPT_DIR/GradusMacTests/ProviderListViewSnapshotTests.swift"
  )
  snapshot_assertion_count="$(rg -o 'assertStagedSnapshot\(' "${snapshot_files[@]}" | wc -l | tr -d ' ')"
  [[ "$snapshot_assertion_count" -eq 6 ]] || return 1
  ! rg -q 'assertSnapshot\(' "${snapshot_files[@]}" || return 1
  grep -Fq 'environment[stagedSnapshotRootEnvironmentKey]' "$SCRIPT_DIR/GradusMacTests/SnapshotTestSupport.swift" || return 1
  grep -Fq '!rawRoot.isEmpty' "$SCRIPT_DIR/GradusMacTests/SnapshotTestSupport.swift" || return 1
  rg -Uq 'FileManager\.default\.fileExists\(\s*atPath: root\.path,\s*isDirectory: &isDirectory\s*\)' \
    "$SCRIPT_DIR/GradusMacTests/SnapshotTestSupport.swift" || return 1
  grep -Fq 'snapshotDirectory: snapshotDirectory.path' "$SCRIPT_DIR/GradusMacTests/SnapshotTestSupport.swift" || return 1
}

validate_inv7_staging_contract "$GATE_SCRIPT" ||
  fail "INV-7 hosted test does not use the staged, explicit source root"

validate_banked_fixture_staging_contract() {
  local gate_path="$1" test_path="$SCRIPT_DIR/GradusMacTests/BankedObservationTests.swift"
  local stage_block mac_leg_block
  stage_block="$(sed -n '/^[[:space:]]*# INV-7 runs inside/,/^[[:space:]]*echo "==> xcodebuild test — GradusMacUITests/p' "$gate_path")"
  mac_leg_block="$(sed -n '/assert_counting_leg "GradusMac"/,/assert_counting_leg "GradusiOS-iPhone"/p' "$gate_path")"

  grep -Fq "gradus_mac_banked_fixture_path=\"\$derived_data_dir/fixtures/banked-observation-v1.json\"" "$gate_path" || return 1
  [[ "$stage_block" == *"gradus_mac_banked_fixture_source=\"\$GATE_REPO_ROOT/tests/fixtures/banked-observation-v1.json\""* ]] || return 1
  [[ "$stage_block" == *"[[ ! -s \"\$gradus_mac_banked_fixture_source\" ]]"* ]] || return 1
  [[ "$stage_block" == *"/bin/cp \"\$gradus_mac_banked_fixture_source\" \"\$gradus_mac_banked_fixture_path\""* ]] || return 1
  [[ "$stage_block" == *"[[ ! -s \"\$gradus_mac_banked_fixture_path\" ]]"* ]] || return 1
  [[ "$mac_leg_block" == *"TEST_RUNNER_GRADUS_BANKED_FIXTURE_PATH=\"\$gradus_mac_banked_fixture_path\""* ]] || return 1
  grep -Fq 'environment["GRADUS_BANKED_FIXTURE_PATH"]' "$test_path" || return 1
}

validate_banked_fixture_staging_contract "$GATE_SCRIPT" ||
  fail "GradusMac banked-observation tests do not use the staged, explicit fixture"

validate_bridge_staging_contract() {
  local gate_path="$1"
  # The structural assertions live in the sibling suite; `BridgeTests.swift`
  # holds only behaviour tests, which are free to use `#filePath`.
  local test_path="$SCRIPT_DIR/GradusCredentialBridgeTests/BridgeStructureTests.swift"
  local stage_block bridge_leg_block staged_root_call_count
  stage_block="$(sed -n '/^[[:space:]]*# These structural tests must not open/,/assert_counting_leg "GradusCredentialBridge"/p' "$gate_path")"
  bridge_leg_block="$(sed -n '/assert_counting_leg "GradusCredentialBridge"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"

  grep -Fq 'gradus_bridge_stage_root="$derived_data_dir/bridge-source"' "$gate_path" || return 1
  grep -Fq 'gradus_bridge_source_root="$gradus_bridge_stage_root/app"' "$gate_path" || return 1
  [[ "$stage_block" == *'/bin/cp "$GATE_REPO_ROOT/app/project.yml" "$gradus_bridge_source_root/project.yml"'* ]] || return 1
  [[ "$stage_block" == *'/bin/cp "$GATE_REPO_ROOT/app/GradusCredentialBridgeCore/Bridge.swift"'* ]] || return 1
  [[ "$stage_block" == *'for source_directory in GradusMac GradusRefreshAgent packaging; do'* ]] || return 1
  [[ "$stage_block" == *'"$GATE_REPO_ROOT/app/$source_directory/."'* ]] || return 1
  [[ "$stage_block" == *'"$gradus_bridge_source_root/$source_directory"'* ]] || return 1
  [[ "$stage_block" == *'/usr/bin/ditto "$GATE_REPO_ROOT/gradus/." "$gradus_bridge_stage_root/gradus"'* ]] || return 1
  [[ "$stage_block" == *'could not stage non-empty GradusCredentialBridge structural-test inputs'* ]] || return 1
  [[ "$bridge_leg_block" == *'env \
    TEST_RUNNER_GRADUS_BRIDGE_SOURCE_ROOT="$gradus_bridge_source_root" \
    xcodebuild test'* ]] || return 1

  grep -Fq 'bridgeSourceRootEnvironmentKey = "GRADUS_BRIDGE_SOURCE_ROOT"' "$test_path" || return 1
  grep -Fq 'environment[Self.bridgeSourceRootEnvironmentKey]' "$test_path" || return 1
  grep -Fq '!rawRoot.isEmpty' "$test_path" || return 1
  grep -Fq 'checkout fallback is disabled' "$test_path" || return 1
  grep -Fq 'fileExists(atPath: root.path, isDirectory: &isDirectory)' "$test_path" || return 1
  staged_root_call_count="$(grep -Fc 'let appRoot = try stagedAppRoot()' "$test_path")"
  [[ "$staged_root_call_count" -eq 3 ]] || return 1
  ! grep -Fq '#filePath' "$test_path"
}

validate_bridge_staging_contract "$GATE_SCRIPT" ||
  fail "GradusCredentialBridge structural tests do not use the staged, explicit source root"

validate_local_macos_ui_contract() {
  local project_path="$1" local_block
  local_block="$(sed -n '/^  GradusMac:$/,/^  GradusiOS:$/p' "$project_path")"
  [[ "$local_block" == *'- GradusMacTests'* ]] || return 1
  [[ "$local_block" == *'- GradusMacUITests'* ]] || return 1
  [[ "$local_block" == *'GRADUS_DISABLE_PIPELINE: "1"'* ]] || return 1
  [[ "$(printf '%s\n' "$local_block" | grep -Fc -- '- GradusMacUITests' || true)" -eq 1 ]] || return 1
  [[ "$local_block" != *'TEST_RUNNER_GRADUS_INV7_SOURCE_ROOT'* ]] || return 1
  [[ "$local_block" != *'TEST_RUNNER_GRADUS_SNAPSHOT_ROOT'* ]] || return 1
}

local_scheme_keeps_macos_ui() {
  local scheme_path="$1"
  [[ -f "$scheme_path" ]] || return 1
  [[ "$(grep -Fc 'GradusMacUITests' "$scheme_path" || true)" -eq 2 ]] || return 1
  [[ "$(grep -Fc 'BuildableName = "GradusMacUITests.xctest"' "$scheme_path" || true)" -eq 1 ]] || return 1
  [[ "$(grep -Fc 'BlueprintName = "GradusMacUITests"' "$scheme_path" || true)" -eq 1 ]] || return 1
}

release_checklist_local_authority() {
  local checklist_path="$1"
  [[ -f "$checklist_path" ]] || return 1
  grep -Fq "candidate-bound local gate" "$checklist_path" || return 1
  grep -Fq "exact-source candidate evidence" "$checklist_path" || return 1
}

validate_local_macos_ui_contract "$SCRIPT_DIR/project.yml" ||
  fail "local GradusMac scheme must preserve Mac unit and UI coverage"
local_scheme_keeps_macos_ui \
  "$SCRIPT_DIR/Gradus.xcodeproj/xcshareddata/xcschemes/GradusMac.xcscheme" ||
  fail "local GradusMac scheme must include GradusMacUITests exactly twice"
release_checklist_local_authority "$SCRIPT_DIR/../RELEASE_CHECKLIST.md" ||
  fail "release checklist must name the candidate-bound local gate as authority"

grep -Fq -- '-only-testing:GradusMacUITests' "$GATE_SCRIPT" ||
  fail "local gate must select GradusMacUITests"
grep -Fq 'assert_counting_leg "GradusMacUI"' "$GATE_SCRIPT" ||
  fail "local gate must declare a GradusMacUI counting leg"

mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-local-mac-ui-contract.XXXXXX")"
sed '/- GradusMacUITests/d' "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_local_macos_ui_contract "$mutated_project"; then
  fail "local GradusMac contract accepted a missing GradusMacUITests target"
fi
rm -f "$mutated_project"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-local-mac-pipeline-contract.XXXXXX")"
sed '/GRADUS_DISABLE_PIPELINE: "1"/d' "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_local_macos_ui_contract "$mutated_project"; then
  fail "local GradusMac contract accepted a missing pipeline-disable setting"
fi
rm -f "$mutated_project"

validate_gradus_mac_deadline_contract() {
  local gate_path="$1" helper_block mac_leg_block
  helper_block="$(sed -n '/^run_with_deadline()/,/^}/p' "$gate_path")"
  mac_leg_block="$(sed -n '/assert_counting_leg "GradusMac"/,/assert_counting_leg "GradusiOS-iPhone"/p' "$gate_path")"
  [[ "$helper_block" == *'run_with_deadline()'* ]] || return 1
  [[ "$helper_block" == *'exceeded ${deadline_seconds}s; terminating'* ]] || return 1
  [[ "$helper_block" == *'kill -TERM "$child_pid"'* ]] || return 1
  [[ "$helper_block" == *'kill -KILL "$child_pid"'* ]] || return 1
  [[ "$helper_block" == *'command_status=124'* ]] || return 1
  [[ "$helper_block" == *') >/dev/null 2>&1 &'* ]] || return 1
  [[ "$helper_block" == *'rm -f "$marker"'* ]] || return 1
  [[ "$mac_leg_block" == *'run_with_deadline "$GRADUS_MAC_TEST_TIMEOUT_SECONDS" "GradusMac unit tests"'* ]] || return 1
  [[ "$mac_leg_block" != *'assert_counting_leg "GradusiOS-iPhone" run_with_deadline'* ]] || return 1
  grep -Fq 'GRADUS_MAC_TEST_TIMEOUT_SECONDS="${GRADUS_MAC_TEST_TIMEOUT_SECONDS:-600}"' "$gate_path" || return 1
}

validate_gradus_mac_deadline_contract "$GATE_SCRIPT" ||
  fail "GradusMac unit-test deadline contract is incomplete"

validate_refresh_agent_contract() {
  local gate_path="$1" project_path="$2"
  local agent_block core_target tool_target tests_target scheme_block mac_target plist_path
  agent_block="$(sed -n '/assert_counting_leg "GradusRefreshAgent"/,/CODE_SIGNING_ALLOWED=NO/p' "$gate_path")"
  core_target="$(awk '/^  GradusRefreshAgentCore:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t { print }' "$project_path")"
  tool_target="$(awk '/^  GradusRefreshAgent:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t { print }' "$project_path")"
  tests_target="$(awk '/^  GradusRefreshAgentTests:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t { print }' "$project_path")"
  scheme_block="$(awk '/^schemes:/ { in_s=1; next } in_s && /^  GradusRefreshAgent:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t { print }' "$project_path")"
  mac_target="$(awk '/^  GradusMac:/ { in_t=1; next } in_t && /^  [A-Za-z0-9_]+:/ { exit } in_t { print }' "$project_path")"
  plist_path="$SCRIPT_DIR/GradusMac/Resources/com.zerodelta.gradus.refresh-agent.plist"

  [[ "$agent_block" == *'-scheme GradusRefreshAgent'* ]] || return 1
  [[ "$agent_block" == *'-only-testing:GradusRefreshAgentTests'* ]] || return 1
  [[ "$agent_block" == *'-destination '\''platform=macOS,arch=arm64'\'''* ]] || return 1
  [[ "$agent_block" == *'-derivedDataPath "$derived_data_dir"'* ]] || return 1
  # An explicit include list, not a directory glob: the core target must never
  # absorb a file by being dropped into the directory.
  [[ "$core_target" == *'includes: [RefreshAgent.swift, RefreshAgentCollaborators.swift]'* ]] || return 1
  [[ "$tool_target" == *'includes: [GradusRefreshAgentApp.swift]'* ]] || return 1
  [[ "$tool_target" == *'- target: GradusRefreshAgentCore'* ]] || return 1
  [[ "$tests_target" == *'- target: GradusRefreshAgentCore'* ]] || return 1
  [[ "$scheme_block" == *'- GradusRefreshAgentTests'* ]] || return 1
  [[ "$mac_target" == *'subpath: Contents/Library/LaunchAgents'* ]] || return 1
  [[ "$mac_target" == *'subpath: Contents/Helpers'* ]] || return 1
  [[ -f "$plist_path" ]] || return 1
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$plist_path" 2>/dev/null)" == "Contents/Helpers/GradusRefreshAgent" ]] || return 1
  ! /usr/libexec/PlistBuddy -c 'Print :Program' "$plist_path" >/dev/null 2>&1 || return 1
  ! /usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$plist_path" >/dev/null 2>&1 || return 1
  ! rg -qi 'import Security|Keychain|Cookies\.binarycookies|CloudKit|CKContainer|dropFirst\(\)' \
    "$SCRIPT_DIR/GradusRefreshAgent"
}

validate_refresh_agent_contract "$GATE_SCRIPT" "$SCRIPT_DIR/project.yml" ||
  fail "GradusRefreshAgent target, counted gate, BundleProgram plist, or isolation contract is incomplete"

mutated_agent_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-refresh-agent-contract.XXXXXX")"
sed '/-only-testing:GradusRefreshAgentTests/d' "$GATE_SCRIPT" > "$mutated_agent_gate"
if validate_refresh_agent_contract "$mutated_agent_gate" "$SCRIPT_DIR/project.yml"; then
  fail "GradusRefreshAgent contract accepted a missing target-level selector"
fi
rm -f "$mutated_agent_gate"

# Run the real helper with hermetic commands. A normal failure keeps its exact
# status, a hung command is terminated with status 124, progress is visible,
# and the watchdog marker is removed in both paths.
deadline_test_root="$(mktemp -d "${TMPDIR:-/tmp}/gradus-deadline-selfcheck.XXXXXX")"
run_deadline_fixture() {
  local name="$1" expected_status="$2"
  shift 2
  local output="$deadline_test_root/$name.out" actual_status
  if TMPDIR="$deadline_test_root" run_with_deadline 1 "$name" "$@" >"$output" 2>&1; then
    actual_status=0
  else
    actual_status=$?
  fi
  [[ "$actual_status" -eq "$expected_status" ]] ||
    fail "deadline fixture '$name' returned $actual_status, expected $expected_status"
  grep -Fq "==> $name (deadline 1s)" "$output" ||
    fail "deadline fixture '$name' did not report its deadline"
}

run_deadline_fixture exact-status 37 bash -c 'printf "%s\\n" complete; exit 37'
run_deadline_fixture bounded-timeout 124 bash -c 'while :; do :; done'
grep -Fq 'FAIL: bounded-timeout exceeded 1s; terminating' \
  "$deadline_test_root/bounded-timeout.out" ||
  fail "deadline timeout did not emit visible termination evidence"

# A leg killed from outside is not a leg that failed. `apple-ui-test-lock`
# handing the machine on, a harness timeout, or a Ctrl-C all land here, and
# before this they printed exactly what a real assertion failure prints. The
# status still propagates -- an interrupted leg proved nothing and must not
# pass -- so only the explanation is under test.
# SIGINT is absent from this loop on purpose. Bash sets SIGINT to ignore in a
# child it starts with `&`, so a backgrounded leg cannot be INT'd through the
# same path -- measured: `kill -INT $$` inside the fixture does nothing and the
# 1s deadline fires instead, returning 124. The reporter still handles 130,
# because a leg's own process group can be signalled directly, and that branch
# is exercised below rather than pretended at here.
for signal_case in "external-sigterm TERM 143" "external-sigkill KILL 137"; do
  read -r case_name case_signal case_status <<< "$signal_case"
  run_deadline_fixture "$case_name" "$case_status" bash -c "kill -$case_signal \$\$; sleep 5"
  grep -Fq "was terminated by SIG$case_signal from outside this gate" \
    "$deadline_test_root/$case_name.out" ||
    fail "external SIG$case_signal was not reported as a kill rather than a failure"
  grep -Fq "the leg was killed, not failed" "$deadline_test_root/$case_name.out" ||
    fail "external SIG$case_signal did not say the leg proved nothing"
done

# The watchdog's own TERM must keep reading as a timeout, not as an outside
# kill: it writes the marker before it signals, and 124 is the conventional
# status the rest of the gate keys on.
grep -Fq 'from outside this gate' "$deadline_test_root/bounded-timeout.out" &&
  fail "the deadline's own termination was misreported as an external kill"

# The remaining branches of the reporter, called directly: 130 is real but not
# reachable through a backgrounded child (see above), and an ordinary nonzero
# status must stay silent so a genuine test failure is never dressed up as a
# kill.
reporter_output="$(report_external_termination sigint-case 130 2>&1)"
[[ "$reporter_output" == *"terminated by SIGINT from outside this gate"* ]] ||
  fail "the termination reporter does not describe SIGINT"
reporter_output="$(report_external_termination ordinary-failure 1 2>&1)"
[[ -z "$reporter_output" ]] ||
  fail "the termination reporter spoke for an ordinary failure: $reporter_output"
[[ -z "$(find "$deadline_test_root" -maxdepth 1 -type f -name 'gradus-test-deadline.*' -print -quit)" ]] ||
  fail "deadline watchdog marker was not cleaned up"
rm -rf "$deadline_test_root"

# A mutation that removes the deadline wrapper from the GradusMac leg must be
# rejected, so the bounded boundary cannot silently disappear.
mutated_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-mac-deadline-contract.XXXXXX")"
sed 's/run_with_deadline "\$GRADUS_MAC_TEST_TIMEOUT_SECONDS" "GradusMac unit tests" //' \
  "$GATE_SCRIPT" > "$mutated_gate"
if validate_gradus_mac_deadline_contract "$mutated_gate"; then
  fail "GradusMac deadline contract accepted a removed wrapper"
fi
rm -f "$mutated_gate"

grep -Fq 'APPLE_UI_TEST_LOCK="${APPLE_UI_TEST_LOCK:-$HOME/.agent/bin/apple-ui-test-lock}"' "$GATE_SCRIPT" ||
  fail "canonical Apple UI-test lock path is missing"
# The two simulator UI legs take the lock through `gate_ui_test_lock` rather
# than calling apple-ui-test-lock directly, each on its own simulator's lane so
# it never blocks another project's simulator. Both forms serialize identically;
# only the wrapper deletes the XCTestDevices clones xcodebuild leaves behind,
# so a regression to the direct form serializes correctly while leaking a
# simulator clone per run -- silent, and worth ~4 GB each. Pinned in both
# directions for exactly that reason.
for leg_lane in 'GradusiOS-iPad:$ipad_udid' 'GradusiOSUI:$sim_udid'; do
  leg="${leg_lane%%:*}"
  ui_block="$(sed -n "/assert_counting_leg \"$leg\"/,/CODE_SIGNING_ALLOWED=NO/p" "$GATE_SCRIPT")"
  [[ "$ui_block" == *'gate_ui_test_lock --label'* ]] ||
    fail "$leg is not serialized by gate_ui_test_lock"
  [[ "$ui_block" == *"--simulator-udid \"${leg_lane#*:}\" xcodebuild test"* ]] ||
    fail "$leg must lock only its own simulator's lane"
  [[ "$ui_block" != *'"$APPLE_UI_TEST_LOCK" --label'* ]] ||
    fail "$leg must take the lock via gate_ui_test_lock so its clones are reaped"
done
for leg in GradusMac GradusRefreshAgent GradusiOS-iPhone GradusWidget; do
  unit_block="$(sed -n "/assert_counting_leg \"$leg\"/,/CODE_SIGNING_ALLOWED=NO/p" "$GATE_SCRIPT")"
  [[ "$unit_block" != *'"$APPLE_UI_TEST_LOCK"'* && "$unit_block" != *'gate_ui_test_lock'* ]] ||
    fail "$leg unit leg must not take the Apple UI-test lock"
done

# GradusMacUI drives real HID automation against the host's focused window, so
# it takes the machine-wide lock too -- with the lock OUTSIDE the deadline, so
# an unbounded wait for a contending Apple UI test is not charged against the
# 600s budget (measured: it is, and the leg fails spuriously, when the order is
# reversed). apple-ui-test-lock execvp's in place and cannot exec a shell
# function, so `run_with_deadline` is re-entered through `bash -c` and reaches
# that shell via `export -f`. The leg's range terminator is the `-only-testing`
# flag because, unlike the unit legs, it does not end at CODE_SIGNING_ALLOWED=NO.
# Line continuations are folded so one fixed string pins presence, order, and
# composition together.
validate_gradus_mac_ui_lock_contract() {
  local gate_path="$1" ui_leg_block
  ui_leg_block="$(sed -n '/assert_counting_leg "GradusMacUI"/,/-only-testing:GradusMacUITests/p' "$gate_path" |
    sed 's/[[:space:]]*\\$//' | tr '\n' ' ' | tr -s ' ')"
  [[ "$ui_leg_block" == *'assert_counting_leg "GradusMacUI" "$APPLE_UI_TEST_LOCK" --label "GradusMac UI tests" -- bash -c '\''run_with_deadline "$@"'\'' gradus-mac-ui-leg "$GRADUS_MAC_TEST_TIMEOUT_SECONDS" "GradusMac UI tests" env GRADUS_DISABLE_PIPELINE=1 '*"xcodebuild test"* ]] || return 1
  # Both names, because `run_with_deadline` calls the reporter: exporting only
  # the wrapper leaves the re-entered shell without it, and the one leg most
  # exposed to an outside TERM loses the explanation it exists to print.
  grep -Fq 'export -f run_with_deadline report_external_termination' "$gate_path" || return 1
}

validate_gradus_mac_ui_lock_contract "$GATE_SCRIPT" ||
  fail "GradusMacUI leg is not serialized by apple-ui-test-lock outside its deadline"

validate_gradus_mac_ui_screenshot_opt_out() {
  local gate_path="$1" ui_leg_block
  ui_leg_block="$(sed -n '/assert_counting_leg "GradusMacUI"/,/-only-testing:GradusMacUITests/p' "$gate_path")"
  [[ "$ui_leg_block" == *'TEST_RUNNER_GRADUS_MAC_UI_SCREENSHOTS=0'* ]]
}

validate_gradus_mac_ui_screenshot_opt_out "$GATE_SCRIPT" ||
  fail "GradusMacUI routine leg must disable screenshot attachments"

mutated_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-mac-ui-lock-contract.XXXXXX")"
sed 's/"\$APPLE_UI_TEST_LOCK" --label "GradusMac UI tests" -- //' "$GATE_SCRIPT" > "$mutated_gate"
if validate_gradus_mac_ui_lock_contract "$mutated_gate"; then
  fail "GradusMacUI lock contract accepted an unserialized leg"
fi
sed '/^[[:space:]]*export -f run_with_deadline/d' "$GATE_SCRIPT" > "$mutated_gate"
if validate_gradus_mac_ui_lock_contract "$mutated_gate"; then
  fail "GradusMacUI lock contract accepted a leg whose deadline cannot cross the exec"
fi
sed 's/^\([[:space:]]*\)export -f run_with_deadline report_external_termination$/\1export -f run_with_deadline/' \
  "$GATE_SCRIPT" > "$mutated_gate"
if validate_gradus_mac_ui_lock_contract "$mutated_gate"; then
  fail "GradusMacUI lock contract accepted an export missing the termination reporter"
fi
sed 's/TEST_RUNNER_GRADUS_MAC_UI_SCREENSHOTS=0 //' "$GATE_SCRIPT" > "$mutated_gate"
if validate_gradus_mac_ui_screenshot_opt_out "$mutated_gate"; then
  fail "GradusMacUI opt-out contract accepted a leg missing screenshot opt-out"
fi
rm -f "$mutated_gate"

ipad_ui_line="$(grep -nF 'assert_counting_leg "GradusiOS-iPad"' "$GATE_SCRIPT" | cut -d: -f1)"
iphone_ui_line="$(grep -nF 'assert_counting_leg "GradusiOSUI"' "$GATE_SCRIPT" | cut -d: -f1)"
if ! (( ipad_ui_line < iphone_ui_line )); then
  fail "simulator UI legs must stay adjacent"
fi

validate_iphone_ui_handoff_contract() {
  local gate_path="$1" handoff_block handoff_call_line
  handoff_block="$(sed -n '/^reset_simulator_ui_session_for_iphone()/,/^}/p' "$gate_path")"
  [[ "$handoff_block" == *'xcrun simctl shutdown "$ipad_udid"'* ]] || return 1
  [[ "$handoff_block" == *'xcrun simctl shutdown "$sim_udid"'* ]] || return 1
  [[ "$handoff_block" == *'xcrun simctl boot "$sim_udid"'* ]] || return 1
  [[ "$handoff_block" == *'xcrun simctl bootstatus "$sim_udid" -b'* ]] || return 1
  # Devices are disposable now (gate_sim_create/gate_sweep own their
  # lifecycle end-to-end), so there is no "restore the pre-existing iPad"
  # step to prove anymore -- that function was removed with the persistent
  # named-device model.
  handoff_call_line="$(grep -nF 'reset_simulator_ui_session_for_iphone' "$gate_path" | tail -n 1 | cut -d: -f1)"
  [[ -n "$handoff_call_line" ]] || return 1
  (( ipad_ui_line < handoff_call_line && handoff_call_line < iphone_ui_line ))
}

validate_iphone_ui_handoff_contract "$GATE_SCRIPT" ||
  fail "iPhone UI leg lacks a deterministic post-iPad simulator handoff"

# Prove the contract rejects a destination copy/paste regression, not just
# that the current source happens to contain the expected strings.
mutated_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-gate-contract.XXXXXX")"
sed 's/platform=iOS Simulator,id=\$ipad_udid/platform=iOS Simulator,id=\$sim_udid/g' \
  "$GATE_SCRIPT" > "$mutated_gate"
if validate_ios_destination_contract "$mutated_gate"; then
  fail "destination contract accepted an iPad leg pointed at the iPhone simulator"
fi
rm -f "$mutated_gate"

# Prove the widget boundary rejects regressions: a copied selector, a
# duplicate containing-app embed, an absent target source declaration,
# a corrupted widget scheme testable list, mismatched marketing versions,
# or mismatched iOS/widget build numbers.
mutated_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-widget-selector-contract.XXXXXX")"
sed 's/-only-testing:GradusWidgetTests/-only-testing:GradusiOSTests/' \
  "$GATE_SCRIPT" > "$mutated_gate"
if validate_widget_contract "$mutated_gate" "$SCRIPT_DIR/project.yml" "$SCRIPT_DIR"; then
  fail "widget contract accepted the wrong test selector"
fi
rm -f "$mutated_gate"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-widget-embed-contract.XXXXXX")"
awk '{ print; if (!duplicated && $0 == "      - target: GradusWidget") { print; duplicated = 1 } }' \
  "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_widget_contract "$GATE_SCRIPT" "$mutated_project" "$SCRIPT_DIR"; then
  fail "widget contract accepted a duplicate containing-app embed"
fi
rm -f "$mutated_project"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-widget-source-contract.XXXXXX")"
sed 's/includes: \[GradusWidget.swift\]/includes: [MissingWidget.swift]/' \
  "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_widget_contract "$GATE_SCRIPT" "$mutated_project" "$SCRIPT_DIR"; then
  fail "widget contract accepted an absent extension source"
fi
rm -f "$mutated_project"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-widget-scheme-contract.XXXXXX")"
awk '
  /^schemes:$/ { in_s=1 }
  in_s && /- GradusWidgetTests/ { sub(/- GradusWidgetTests/, "- OtherTests") }
  { print }
' "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_widget_contract "$GATE_SCRIPT" "$mutated_project" "$SCRIPT_DIR"; then
  fail "widget contract accepted wrong testable in widget scheme"
fi
rm -f "$mutated_project"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-widget-marketing-contract.XXXXXX")"
awk '
  /^  GradusWidget:/ { in_t=1; print; next }
  in_t && /^  [A-Za-z0-9_]+:/ { in_t=0 }
  in_t && /MARKETING_VERSION:/ { sub(/MARKETING_VERSION:.*/, "MARKETING_VERSION: \"999.999.999\"") }
  { print }
' "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_widget_contract "$GATE_SCRIPT" "$mutated_project" "$SCRIPT_DIR"; then
  fail "widget contract accepted mismatched widget marketing version"
fi
rm -f "$mutated_project"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-mac-marketing-contract.XXXXXX")"
awk '
  /^  GradusMac:/ { in_t=1; print; next }
  in_t && /^  [A-Za-z0-9_]+:/ { in_t=0 }
  in_t && /MARKETING_VERSION:/ { sub(/MARKETING_VERSION:.*/, "MARKETING_VERSION: \"999.999.999\"") }
  { print }
' "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_widget_contract "$GATE_SCRIPT" "$mutated_project" "$SCRIPT_DIR"; then
  fail "widget contract accepted mismatched Mac marketing version"
fi
rm -f "$mutated_project"
mutated_project="$(mktemp "${TMPDIR:-/tmp}/gradus-widget-build-contract.XXXXXX")"
awk '
  /^  GradusWidget:/ { in_t=1; print; next }
  in_t && /^  [A-Za-z0-9_]+:/ { in_t=0 }
  in_t && /CURRENT_PROJECT_VERSION:/ { sub(/CURRENT_PROJECT_VERSION:.*/, "CURRENT_PROJECT_VERSION: \"999999\"") }
  { print }
' "$SCRIPT_DIR/project.yml" > "$mutated_project"
if validate_widget_contract "$GATE_SCRIPT" "$mutated_project" "$SCRIPT_DIR"; then
  fail "widget contract accepted mismatched iOS/widget build numbers"
fi
rm -f "$mutated_project"

# Prove the DerivedData check rejects a partial wiring regression rather than
# only recognizing the current source.
mutated_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-derived-data-contract.XXXXXX")"
sed '/-derivedDataPath "\$derived_data_dir"/d' "$GATE_SCRIPT" > "$mutated_gate"
if validate_derived_data_contract "$mutated_gate"; then
  fail "DerivedData contract accepted an Xcode test leg without isolation"
fi
rm -f "$mutated_gate"

leg_count="${#COUNTING_LEG_NAMES[@]}"
[[ "$leg_count" -eq "$EXPECTED_COUNTING_LEG_COUNT" ]] ||
  fail "live expected count does not match live leg names"
[[ "${#COUNTING_LEG_MINIMUMS[@]}" -eq "$EXPECTED_COUNTING_LEG_COUNT" ]] ||
  fail "live expected count does not match live floors"
[[ "${#COUNTING_LEG_REPORTERS[@]}" -eq "$EXPECTED_COUNTING_LEG_COUNT" ]] ||
  fail "live expected count does not match live reporters"
[[ "${#COUNTING_LEG_SOURCES[@]}" -eq "$EXPECTED_COUNTING_LEG_COUNT" ]] ||
  fail "live expected count does not match live sources"

# The fixed-size density snapshots and adaptive iPad workflows are separate
# legs so neither count can hide a zero-test result in the other.
snapshot_count="${#DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}"
ios_ui_test_count="$(rg --no-heading '^\s*func test' "$SCRIPT_DIR/GradusiOSUITests" -g '*.swift' | wc -l | tr -d ' ')"
[[ "$ios_ui_test_count" -eq 18 ]] ||
  fail "expected 18 GradusiOSUITests workflows, found $ios_ui_test_count"
ipad_leg_index=-1
density_phone_leg_index=-1
density_pad_leg_index=-1
iphone_ui_leg_index=-1
for ((index = 0; index < leg_count; index++)); do
  if [[ "${COUNTING_LEG_NAMES[index]}" == "GradusiOS-iPad" ]]; then
    ipad_leg_index="$index"
  fi
  if [[ "${COUNTING_LEG_NAMES[index]}" == "GradusiOSUI" ]]; then
    iphone_ui_leg_index="$index"
  fi
  if [[ "${COUNTING_LEG_NAMES[index]}" == "GradusiOS-DensityPhone" ]]; then
    density_phone_leg_index="$index"
  fi
  if [[ "${COUNTING_LEG_NAMES[index]}" == "GradusiOS-DensityPad" ]]; then
    density_pad_leg_index="$index"
  fi
done
if [[ "$ipad_leg_index" -lt 0 ||
      "${COUNTING_LEG_MINIMUMS[ipad_leg_index]}" -lt "$ios_ui_test_count" ]]; then
  fail "iPad floor does not protect its UI target"
fi
if [[ "$density_phone_leg_index" -lt 0 ||
      "${COUNTING_LEG_MINIMUMS[density_phone_leg_index]}" -lt "${#DENSITY_PHONE_SNAPSHOT_TEST_SELECTORS[@]}" ]]; then
  fail "phone density snapshot floor is incomplete"
fi
if [[ "$density_pad_leg_index" -lt 0 ||
      "${COUNTING_LEG_MINIMUMS[density_pad_leg_index]}" -lt "${#DENSITY_PAD_SNAPSHOT_TEST_SELECTORS[@]}" ||
      $(( ${#DENSITY_PHONE_SNAPSHOT_TEST_SELECTORS[@]} + ${#DENSITY_PAD_SNAPSHOT_TEST_SELECTORS[@]} )) -ne "$snapshot_count" ]]; then
  fail "pad density snapshot floor or selector partition is incomplete"
fi
if [[ "$iphone_ui_leg_index" -lt 0 ||
      "${COUNTING_LEG_MINIMUMS[iphone_ui_leg_index]}" -lt "$ios_ui_test_count" ]]; then
  fail "dedicated iPhone UI floor does not protect its UI target"
fi

for ((index = 0; index < leg_count; index++)); do
  floor="${COUNTING_LEG_MINIMUMS[index]}"
  [[ "$floor" -gt 1 ]] || fail "${COUNTING_LEG_NAMES[index]} floor is not above a one-test placeholder"
done

# The new hermetic suites are part of the runner manifest, not merely present
# in the checkout. Check both the declared source and its counted invocation.
for ((index = 0; index < leg_count; index++)); do
  source_name="${COUNTING_LEG_SOURCES[index]}"
  if [[ "$source_name" == *.py ]]; then
    [[ -f "$SCRIPT_DIR/$source_name" ]] ||
      fail "declared hermetic source is missing: $source_name"
    grep -Fq "assert_counting_leg \"${COUNTING_LEG_NAMES[index]}\"" "$GATE_SCRIPT" ||
      fail "declared hermetic source has no counted invocation: $source_name"
  fi
done

[[ -f "$SCRIPT_DIR/GradusKit/Tests/GradusKitTests/WidgetSnapshotTests.swift" ]] ||
  fail "widget temporary-directory hygiene tests are missing from the SwiftPM test target"
grep -Fq 'widgetTempDirectoryIsRemovedAfterSuccessAndThrow' \
  "$SCRIPT_DIR/GradusKit/Tests/GradusKitTests/WidgetSnapshotTests.swift" ||
  fail "widget temp cleanup success/failure regression is missing"
grep -Fq 'cacheTempStoreIsRemovedAfterSuccessAndThrow' \
  "$SCRIPT_DIR/GradusKit/Tests/GradusKitTests/LocalCacheStoreTests.swift" ||
  fail "cache temp cleanup success/failure regression is missing"
grep -Fq 'run_gradus_kit_tests' "$GATE_SCRIPT" ||
  fail "SwiftPM temp hygiene tests are not run by the canonical gate"
[[ "${COUNTING_LEG_MINIMUMS[0]}" -ge 127 ]] ||
  fail "SwiftPM runner floor does not cover the added temp hygiene regressions"

grep -Fq -- '-derivedDataPath "$DERIVED_DATA_PATH"' "$SCRIPT_DIR/install-mac-local.sh" ||
  fail "local Mac archive does not pin DerivedData"
grep -Fq -- '-derivedDataPath "$derived_data_path"' "$SCRIPT_DIR/notarize-mac.sh" ||
  fail "notarization archive does not pin DerivedData"
[[ "$(grep -Fc -- '-derivedDataPath "$capture_root/DerivedData"' "$SCRIPT_DIR/scripts/capture-walkthrough.sh")" -eq 2 ]] ||
  fail "walkthrough Xcode tests do not share a disposable DerivedData directory"
for mac_archive_script in "$SCRIPT_DIR/install-mac-local.sh" "$SCRIPT_DIR/notarize-mac.sh"; do
  grep -Fq 'sweep_stale_mac_derived_data "$STAGE_BASE"' "$mac_archive_script" ||
    fail "Mac archive script does not sweep its stale DerivedData prefix: $mac_archive_script"
  grep -Fq 'lsof -t +D "$candidate"' "$mac_archive_script" ||
    fail "Mac archive stale sweep does not fail closed on open paths: $mac_archive_script"
  grep -Fq 'find "$candidate" -mmin -1440' "$mac_archive_script" ||
    fail "Mac archive stale sweep lacks the recursive 24-hour age guard: $mac_archive_script"
done
grep -Fq 'sweep_stale_gate_derived_data' "$GATE_SCRIPT" ||
  fail "test gate does not sweep its scoped stale DerivedData prefix"
grep -Fq 'plutil -extract WorkspacePath' "$GATE_SCRIPT" ||
  fail "test gate stale sweep does not validate its owning workspace"
grep -Fq 'sweep_stale_walkthrough_directories' "$SCRIPT_DIR/scripts/capture-walkthrough.sh" ||
  fail "walkthrough capture does not sweep its stale temp prefix"

# UI target-level legs remain explicit rather than hidden in broad schemes.
grep -Fq -- "-only-testing:GradusiOSUITests" "$GATE_SCRIPT" ||
  fail "iOS UI target-level selector is missing from the canonical gate"

iphone_unit_block="$(sed -n '/assert_counting_leg "GradusiOS-iPhone"/,/CODE_SIGNING_ALLOWED=NO/p' "$GATE_SCRIPT")"
[[ "$iphone_unit_block" == *"-skip-testing:GradusiOSUITests"* ]] ||
  fail "iPhone unit leg must leave UI tests to their dedicated gate"
iphone_leg_index=-1
for ((index = 0; index < leg_count; index++)); do
  if [[ "${COUNTING_LEG_NAMES[index]}" == "GradusiOS-iPhone" ]]; then
    iphone_leg_index="$index"
  fi
done
[[ "$iphone_leg_index" -ge 0 && "${COUNTING_LEG_MINIMUMS[iphone_leg_index]}" -eq 363 ]] ||
  fail "iPhone integrated-gate floor must remain exactly 363"
iphone_ui_block="$(sed -n '/assert_counting_leg "GradusiOSUI"/,/CODE_SIGNING_ALLOWED=NO/p' "$GATE_SCRIPT")"
[[ "$iphone_ui_block" == *"-only-testing:GradusiOSUITests"* ]] ||
  fail "dedicated iPhone UI leg is missing its explicit selector"
grep -Fq 'gate_sim_create gradus iphone' "$GATE_SCRIPT" ||
  fail "gate must create a disposable iPhone simulator via the shared gate lib"
grep -Fq 'gate_sim_create gradus ipad' "$GATE_SCRIPT" ||
  fail "gate must create a disposable iPad simulator via the shared gate lib"
grep -Fq 'gate_sweep gradus' "$GATE_SCRIPT" ||
  fail "gate must sweep stale gate devices via the shared gate lib"

# Every declared leg passes at its live floor, exercising all three reporter
# forms and proving the self-check is using the gate's data.
# shellcheck disable=SC2034
COUNTING_LEG_RUN_COUNT=0
for ((index = 0; index < leg_count; index++)); do
  assert_counting_leg \
    "${COUNTING_LEG_NAMES[index]}" \
    emit_report "${COUNTING_LEG_REPORTERS[index]}" "${COUNTING_LEG_MINIMUMS[index]}"
done
assert_counting_legs_complete || fail "all live counting legs did not complete"

# Zero and absent reporter counts must fail, including XCTest's successful
# zero-test transcript.
for ((index = 0; index < leg_count; index++)); do
  expect_failure \
    "${COUNTING_LEG_NAMES[index]} zero count" \
    assert_counting_leg "${COUNTING_LEG_NAMES[index]}" \
      emit_report "${COUNTING_LEG_REPORTERS[index]}" 0
  expect_failure \
    "${COUNTING_LEG_NAMES[index]} absent count" \
    assert_counting_leg "${COUNTING_LEG_NAMES[index]}" emit_absent_report
  below_floor=$((COUNTING_LEG_MINIMUMS[index] - 1))
  expect_failure \
    "${COUNTING_LEG_NAMES[index]} below-floor count" \
    assert_counting_leg "${COUNTING_LEG_NAMES[index]}" \
      emit_report "${COUNTING_LEG_REPORTERS[index]}" "$below_floor"
done

# A missing invocation is distinct from a zero-count invocation and must fail
# the expected-leg check.
# shellcheck disable=SC2034
COUNTING_LEG_RUN_COUNT=0
for ((index = 0; index < leg_count - 1; index++)); do
  assert_counting_leg \
    "${COUNTING_LEG_NAMES[index]}" \
    emit_report "${COUNTING_LEG_REPORTERS[index]}" "${COUNTING_LEG_MINIMUMS[index]}"
done
expect_failure "deleted counting leg" assert_counting_legs_complete

# ---- headless / milestone mode contract ----
# The pre-push wrapper always selects --headless. Headless keeps every static,
# hermetic, SwiftPM, macOS/iOS unit, widget, and density image-snapshot leg and
# omits exactly the three screen-seizing legs. The milestone gate (default)
# keeps all three UI journeys. These checks combine a structural contract with
# sourced functions and a fake command that records any UI invocation.
validate_headless_mode_contract() {
  local gate_path="$1" adapter_path="${2:-$PROJECT_ROOT/.release/release-adapter.json}"
  local option leg_id leg_kind function_name block ui_assert ui_leg leg_total
  grep -Fq 'GATE_MODE="milestone"' "$gate_path" || return 1
  for option in headless release ui-verify; do
    grep -Eq "^[[:space:]]*--${option}\)" "$gate_path" || return 1
  done
  grep -Fq 'HEADLESS_SKIPPED_LEG_NAMES=("GradusMacUI" "GradusiOS-iPad" "GradusiOSUI")' "$gate_path" || return 1
  grep -Fq 'expected_counting_leg_count' "$gate_path" || return 1
  # The adapter is the single source of truth for which legs seize the screen:
  # gate_leg defers a `ui` leg in release and headless mode, so a leg is only
  # safe to omit from headless if the adapter declares it `ui`.
  leg_total=0
  while read -r leg_id leg_kind; do
    leg_total=$((leg_total + 1))
    function_name="leg_${leg_id//-/_}"
    grep -Eq "^[[:space:]]*run_leg ${leg_id} [0-9]+ .*-- ${function_name}\$" "$gate_path" || return 1
    block="$(sed -n "/^${function_name}() {/,/^}/p" "$gate_path")"
    [[ -n "$block" ]] || return 1
    case "$leg_id:$leg_kind" in
      mac-ui:ui) ui_assert='assert_counting_leg "GradusMacUI"' ;;
      ios-ipad-ui:ui) ui_assert='assert_counting_leg "GradusiOS-iPad"' ;;
      ios-ui:ui) ui_assert='assert_counting_leg "GradusiOSUI"' ;;
      *:headless) ui_assert="" ;;
      *) return 1 ;;
    esac
    if [[ -n "$ui_assert" ]]; then
      [[ "$block" == *"$ui_assert"* ]] || return 1
    else
      # Density snapshots and every non-UI leg stay enabled in headless.
      for ui_leg in GradusMacUI GradusiOS-iPad GradusiOSUI; do
        [[ "$block" != *"assert_counting_leg \"$ui_leg\""* ]] || return 1
      done
    fi
  done < <(python3 -I - "$adapter_path" <<'PY'
import json, sys
for leg_id, leg in json.load(open(sys.argv[1]))["gateLegs"]["legs"].items():
    print(leg_id, leg["kind"])
PY
)
  # An unreadable adapter yields no legs; that must fail, not pass vacuously.
  [[ "$leg_total" -eq 12 ]] || return 1
  [[ "$(grep -c '^[[:space:]]*run_leg ' "$gate_path")" -eq 12 ]] || return 1
}

validate_headless_mode_contract "$GATE_SCRIPT" ||
  fail "headless mode does not guard exactly the three screen-seizing UI legs"

mutated_gate="$(mktemp "${TMPDIR:-/tmp}/gradus-headless-mode-contract.XXXXXX")"
# A UI journey smuggled into a headless leg's function must be rejected.
sed 's/^leg_widget() {$/leg_widget() { assert_counting_leg "GradusiOSUI" true;/' "$GATE_SCRIPT" >"$mutated_gate"
if validate_headless_mode_contract "$mutated_gate"; then
  fail "headless mode contract accepted a UI journey inside a headless leg"
fi
# A UI leg the adapter declares headless would run under pre-push; reject it.
mutated_adapter="$(mktemp "${TMPDIR:-/tmp}/gradus-headless-adapter.XXXXXX")"
sed 's/"kind": "ui"/"kind": "headless"/' "$PROJECT_ROOT/.release/release-adapter.json" >"$mutated_adapter"
if validate_headless_mode_contract "$GATE_SCRIPT" "$mutated_adapter"; then
  fail "headless mode contract accepted a UI leg declared headless in the adapter"
fi
rm -f "$mutated_adapter"
rm -f "$mutated_gate"

# The default (milestone) invocation runs the full manifest; --headless drops
# exactly the three declared legs and never fakes a pass for them.
headless_ui_legs=(GradusMacUI GradusiOS-iPad GradusiOSUI)
saved_gate_mode="$GATE_MODE"
GATE_MODE="headless"
headless_expected_count="$(expected_counting_leg_count)"
GATE_MODE="milestone"
milestone_expected_count="$(expected_counting_leg_count)"
GATE_MODE="$saved_gate_mode"
[[ "$milestone_expected_count" -eq "$leg_count" ]] ||
  fail "milestone mode expected-leg accounting lost legs"
[[ "$headless_expected_count" -eq "$((leg_count - ${#headless_ui_legs[@]}))" ]] ||
  fail "headless mode expected-leg accounting does not omit exactly the three UI legs"
for ui_leg in "${headless_ui_legs[@]}"; do
  GATE_MODE="headless"
  if ! headless_skipped_leg "$ui_leg"; then
    fail "headless skipped-leg list does not cover '$ui_leg'"
  fi
done
GATE_MODE="headless"
for preserved_leg in GradusMac GradusiOS-iPhone GradusiOS-DensityPhone GradusiOS-DensityPad GradusWidget; do
  if headless_skipped_leg "$preserved_leg"; then
    fail "headless skipped-leg list wrongly covers '$preserved_leg'"
  fi
done
GATE_MODE="$saved_gate_mode"

headless_probe_receipt="$diagnostic_test_root/headless-ui-invocations"
ui_probe_command() {
  printf '%s\n' "$1" >>"$headless_probe_receipt"
  printf 'Executed 232 tests\n** TEST SUCCEEDED **\n'
}

# Headless must refuse each UI leg before running its command.
: >"$headless_probe_receipt"
GATE_MODE="headless"
for ui_leg in "${headless_ui_legs[@]}"; do
  expect_failure "headless UI leg '$ui_leg'" \
    assert_counting_leg "$ui_leg" ui_probe_command "$ui_leg"
done
GATE_MODE="$saved_gate_mode"
[[ ! -s "$headless_probe_receipt" ]] ||
  fail "headless mode invoked a screen-seizing UI command: $(tr '\n' ' ' <"$headless_probe_receipt")"

# All enabled headless legs must still be accounted, and a missing non-UI leg
# must still fail rather than hide under the reduced floor.
# shellcheck disable=SC2034
COUNTING_LEG_RUN_COUNT=0
GATE_MODE="headless"
for ((index = 0; index < leg_count; index++)); do
  headless_skipped_leg "${COUNTING_LEG_NAMES[index]}" && continue
  assert_counting_leg \
    "${COUNTING_LEG_NAMES[index]}" \
    emit_report "${COUNTING_LEG_REPORTERS[index]}" "${COUNTING_LEG_MINIMUMS[index]}" ||
    fail "headless-enabled leg '${COUNTING_LEG_NAMES[index]}' did not complete"
done
assert_counting_legs_complete ||
  fail "headless mode did not account for every enabled non-UI leg"
# shellcheck disable=SC2034
COUNTING_LEG_RUN_COUNT=0
for ((index = 0; index < leg_count; index++)); do
  headless_skipped_leg "${COUNTING_LEG_NAMES[index]}" && continue
  [[ "${COUNTING_LEG_NAMES[index]}" == "GradusMac" ]] && continue
  assert_counting_leg \
    "${COUNTING_LEG_NAMES[index]}" \
    emit_report "${COUNTING_LEG_REPORTERS[index]}" "${COUNTING_LEG_MINIMUMS[index]}" || true
done
expect_failure "missing non-UI leg in headless mode" assert_counting_legs_complete
GATE_MODE="$saved_gate_mode"

# Milestone mode keeps every UI journey wired through the same counted seam.
GATE_MODE="milestone"
for ui_leg in "${headless_ui_legs[@]}"; do
  : >"$headless_probe_receipt"
  assert_counting_leg "$ui_leg" ui_probe_command "$ui_leg" ||
    fail "milestone mode did not run UI leg '$ui_leg'"
  grep -Fqx "$ui_leg" "$headless_probe_receipt" ||
    fail "milestone mode did not invoke the UI command for '$ui_leg'"
done
# shellcheck disable=SC2034
COUNTING_LEG_RUN_COUNT=0
GATE_MODE="$saved_gate_mode"

# The mode option itself fails closed: unknown options are rejected before any
# gate work and --help documents the one explicit mode.
unknown_option_status=0
unknown_option_output="$(bash "$GATE_SCRIPT" --not-a-mode 2>&1)" && unknown_option_status=0 || unknown_option_status=$?
[[ "$unknown_option_status" -eq 2 &&
   "$unknown_option_output" == *"unknown test-gate option"* ]] ||
  fail "unknown test-gate option did not fail closed with status 2"
bash "$GATE_SCRIPT" --help >/dev/null 2>&1 ||
  fail "test-gate --help did not succeed"
help_output="$(bash "$GATE_SCRIPT" --help 2>&1)" || true
[[ "$help_output" == *"--headless"* ]] ||
  fail "test-gate --help does not document the headless mode"

# Regression lock: `record()`'s per-pattern comparison must be numeric, not
# lexicographic (fixed 2026-08-13 -- see HISTORY.md). A smaller-magnitude
# match recorded first must not block a later larger-magnitude match from
# winning. The real GradusiOS-iPhone incident this locks in had "Executed 20
# tests" precede "Test run with 142 tests" in the same leg's captured output;
# a lexicographic `>` keeps "20" because '1' < '2'. No declared leg's mock
# emits out-of-order magnitudes today, so this exercises the awk logic
# directly against a synthetic transcript shaped like that incident.
emit_out_of_order_magnitudes() {
  printf 'Executed 20 tests\n** TEST SUCCEEDED **\nTest run with 142 tests in 3 suites.\n'
}
[[ "${COUNTING_LEG_NAMES[2]}" == "GradusMac" ]] ||
  fail "numeric-max regression lock assumes GradusMac is index 2; array order changed"
saved_gradusmac_floor="${COUNTING_LEG_MINIMUMS[2]}"
COUNTING_LEG_MINIMUMS[2]=100
assert_counting_leg "GradusMac" emit_out_of_order_magnitudes ||
  fail "record() picked the string-comparison-losing count (20) instead of the numeric max (142)"
COUNTING_LEG_MINIMUMS[2]="$saved_gradusmac_floor"

validate_static_gate_contract() {
  local gate_path="$1" static_line first_hermetic_line
  grep -Fq 'base="${GRADUS_STATIC_BASE:-}"' "$gate_path" || return 1
  grep -Fq 'diff --name-only -z --diff-filter=ACMR "$base...HEAD"' "$gate_path" || return 1
  grep -Fq 'diff --name-only -z --diff-filter=ACMR --cached' "$gate_path" || return 1
  grep -Fq 'ls-files --others --exclude-standard -z' "$gate_path" || return 1
  grep -Fq 'scripts/check-static-tool-versions.sh' "$gate_path" || return 1
  grep -Fq 'swiftlint lint --strict --no-cache --force-exclude' "$gate_path" || return 1
  grep -Fq 'swiftformat --lint --cache ignore --config .swiftformat' "$gate_path" || return 1
  static_line="$(grep -n '^[[:space:]]*gate_step static-checks run_changed_swift_static_checks$' "$gate_path" | cut -d: -f1)"
  first_hermetic_line="$(grep -n '^[[:space:]]*run_leg hermetic-shell ' "$gate_path" | cut -d: -f1)"
  [[ -n "$static_line" && -n "$first_hermetic_line" && "$static_line" -lt "$first_hermetic_line" ]]
}

validate_static_gate_contract "$GATE_SCRIPT" ||
  fail "changed Swift static gate is incomplete or runs after test work"

validate_gradus_kit_scratch_contract() {
  local gate_path="$1" function_block
  function_block="$(sed -n '/^run_gradus_kit_tests()/,/^}/p' "$gate_path")"
  [[ "$function_block" == *'mktemp -d "${TMPDIR:-/private/tmp}/gradus-kit-tests.XXXXXX"'* ]] || return 1
  [[ "$function_block" == *'--package-path GradusKit'* ]] || return 1
  [[ "$function_block" == *'--scratch-path "$scratch_dir"'* ]] || return 1
  [[ "$function_block" == *'rm -rf "$scratch_dir"'* ]] || return 1
}

validate_gradus_kit_scratch_contract "$GATE_SCRIPT" ||
  fail "GradusKit tests must use and clean a non-checkout SwiftPM scratch directory"

fake_static_bin="$diagnostic_test_root/fake-static-bin"
mkdir -p "$fake_static_bin"
make_fake_static_tools() {
  local lint_status="$1" format_status="$2" lint_version="$3" omit_lint="${4:-0}"
  rm -f "$fake_static_bin/swiftlint" "$fake_static_bin/swiftformat" "$fake_static_bin/shellcheck"
  if [[ "$omit_lint" -eq 0 ]]; then
    sed "s/@VERSION@/$lint_version/; s/@STATUS@/$lint_status/" >"$fake_static_bin/swiftlint" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == "version" || "${1:-}" == "--version" ]] && { echo @VERSION@; exit 0; }
exit @STATUS@
FAKE
    chmod +x "$fake_static_bin/swiftlint"
  fi
  sed "s/@STATUS@/$format_status/" >"$fake_static_bin/swiftformat" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && { echo 'SwiftFormat 0.64.8'; exit 0; }
exit @STATUS@
FAKE
  cat >"$fake_static_bin/shellcheck" <<'FAKE'
#!/usr/bin/env bash
echo 'ShellCheck 0.12.0'
FAKE
  chmod +x "$fake_static_bin/swiftformat" "$fake_static_bin/shellcheck"
}

expect_failure "missing GRADUS_STATIC_BASE" env -u GRADUS_STATIC_BASE \
  bash -c 'source "$1"; run_changed_swift_static_checks' bash "$GATE_SCRIPT"
expect_failure "invalid GRADUS_STATIC_BASE" env GRADUS_STATIC_BASE=definitely-not-a-revision \
  bash -c 'source "$1"; run_changed_swift_static_checks' bash "$GATE_SCRIPT"

# These cases used to run against this repository, so their outcome depended on
# whether the developer happened to have an uncommitted Swift file: with a clean
# tree the changed scope is empty, the checks short-circuit to success, and the
# fake nonzero tools are never invoked, so "SwiftLint nonzero" and "SwiftFormat
# nonzero" both reported "unexpectedly passed" on a clean checkout. Point the
# gate at a repository this script owns instead, holding exactly one changed
# canonical Swift path, so the scope is the same on every machine.
static_scope_root="$diagnostic_test_root/static-scope-repo"
mkdir -p "$static_scope_root/app" "$static_scope_root/scripts"
cp "$PROJECT_ROOT/scripts/check-static-tool-versions.sh" "$static_scope_root/scripts/"
git -C "$static_scope_root" init -q
git -C "$static_scope_root" -c user.email=gate@example.invalid -c user.name=gate \
  -c commit.gpgsign=false commit -q --allow-empty -m "static scope base"
printf 'let staticScopeFixture = 0\n' >"$static_scope_root/app/StaticScopeFixture.swift"
run_scoped_static_checks() {
  env PATH="$fake_static_bin:/usr/bin:/bin" GRADUS_STATIC_BASE=HEAD \
    bash -c 'source "$1"; GATE_REPO_ROOT="$2"; run_changed_swift_static_checks' \
    bash "$GATE_SCRIPT" "$static_scope_root"
}

make_fake_static_tools 0 0 0.65.1
run_scoped_static_checks || fail "fake successful Swift static checks failed"
[[ "$(run_scoped_static_checks)" == *"1 changed canonical Swift file"* ]] ||
  fail "static check fixture did not present exactly one changed Swift path"
make_fake_static_tools 23 0 0.65.1
expect_failure "SwiftLint nonzero" run_scoped_static_checks
make_fake_static_tools 0 29 0.65.1
expect_failure "SwiftFormat nonzero" run_scoped_static_checks
make_fake_static_tools 0 0 9.9.9
expect_failure "wrong SwiftLint version" run_scoped_static_checks
make_fake_static_tools 0 0 0.65.1 1
expect_failure "missing SwiftLint" run_scoped_static_checks

validate_timezone_gate_contract() {
  local gate_path="$1" focused_path="$2" test_path="$3" mac_block
  mac_block="$(sed -n '/assert_counting_leg "GradusMac"/,/-only-testing:GradusMacTests/p' "$gate_path")"
  [[ "$mac_block" == *'TZ="America/New_York"'* ]] || return 1
  [[ "$mac_block" == *'TEST_RUNNER_TZ="America/New_York"'* ]] || return 1
  grep -Fq 'TZ="$SNAPSHOT_TIME_ZONE"' "$focused_path" || return 1
  grep -Fq 'TEST_RUNNER_TZ="$SNAPSHOT_TIME_ZONE"' "$focused_path" || return 1
  grep -Fq 'expected exactly ${#selectors[@]}' "$focused_path" || return 1
  grep -Fq 'GRADUS_EFFECTIVE_TIME_ZONE=' "$focused_path" || return 1
  grep -Fq 'environment["TZ"] == expected' "$test_path" || return 1
  grep -Fq 'TimeZone.current.identifier == expected' "$test_path" || return 1
  ! grep -Eq 'NSTimeZone\.default|TimeZone\.ReferenceType\.default' "$test_path"
}

validate_timezone_gate_contract \
  "$GATE_SCRIPT" "$SCRIPT_DIR/test-mac-snapshots.sh" \
  "$SCRIPT_DIR/GradusMacTests/ProviderListViewSnapshotTests.swift" ||
  fail "Mac snapshot child-timezone contract is incomplete"

cat >"$fake_static_bin/xcodebuild" <<'FAKE'
#!/usr/bin/env bash
[[ "${TZ:-}" == "America/New_York" ]] || exit 41
[[ "${TEST_RUNNER_TZ:-}" == "America/New_York" ]] || exit 42
printf 'GRADUS_EFFECTIVE_TIME_ZONE=%s\n' "$TEST_RUNNER_TZ"
printf 'Test run with %s tests\n' "${FAKE_SNAPSHOT_COUNT:-13}"
FAKE
chmod +x "$fake_static_bin/xcodebuild"
for parent_tz in UTC America/New_York; do
  TZ="$parent_tz" PATH="$fake_static_bin:/usr/bin:/bin" \
    GRADUS_MAC_SNAPSHOT_TIMEOUT_SECONDS=10 \
    bash "$SCRIPT_DIR/test-mac-snapshots.sh" >/dev/null ||
    fail "focused Mac snapshot runner failed under parent TZ=$parent_tz"
done
expect_failure "focused Mac snapshot zero-selector run" env \
  TZ=UTC PATH="$fake_static_bin:/usr/bin:/bin" FAKE_SNAPSHOT_COUNT=0 \
  GRADUS_MAC_SNAPSHOT_TIMEOUT_SECONDS=10 \
  bash "$SCRIPT_DIR/test-mac-snapshots.sh"

# Verify-once: one failing leg is recorded and the rest still run, so a single
# gate pass lists every failure instead of stopping at the first.
fake_gate_leg() {
  local leg_id="$1"
  shift
  [[ "${1:-}" == "--" ]] && shift
  GATE_LEGS_USED+=("$leg_id=digest")
  "$@"
}
# shellcheck disable=SC2034 # LEG_RAN is read by the sourced gate_leg.
passing_probe_leg() { LEG_RAN=1; return 0; }
# shellcheck disable=SC2034
failing_probe_leg() { LEG_RAN=1; return 7; }
(
  # shellcheck disable=SC2034
  GATE_LEGS_USED=()
  GATE_FAILED_LEGS=()
  COUNTING_LEG_RUN_COUNT=0
  gate_leg() { fake_gate_leg "$@"; }
  run_leg first-leg 2 -- passing_probe_leg
  run_leg second-leg 3 -- failing_probe_leg 2>/dev/null
  run_leg third-leg 1 -- passing_probe_leg
  [[ "${GATE_FAILED_LEGS[*]}" == "second-leg" ]] || exit 1
  [[ "${#GATE_LEGS_USED[@]}" -eq 3 ]] || exit 1
  # A reused leg never runs its counting assertions; its share is added instead.
  reused_probe_leg() { return 0; }
  run_leg reused-leg 4 -- reused_probe_leg
  [[ "$COUNTING_LEG_RUN_COUNT" -eq 4 ]] || exit 1
) || fail "run_leg does not collect failures and keep running the remaining legs"

# Both ui-verify and the deferred UI legs contribute nothing in headless mode.
(
  # shellcheck disable=SC2034
  GATE_LEGS_USED=()
  GATE_FAILED_LEGS=()
  COUNTING_LEG_RUN_COUNT=0
  gate_leg() { return 0; }
  run_leg deferred-ui-leg 1 -- passing_probe_leg
  [[ "$COUNTING_LEG_RUN_COUNT" -eq 0 && "${#GATE_FAILED_LEGS[@]}" -eq 0 ]] || exit 1
) || fail "a deferred UI leg was counted as run"

# The result file names the failed legs and the attempt log for the runner.
gate_result_probe="$diagnostic_test_root/gate-result"
# shellcheck disable=SC2034 # read by the sourced gate_write_result
(
  GATE_FAILED_LEGS=(pytest widget)
  GATE_ATTEMPT_LOG="$GATE_REPO_ROOT/.release-state/evidence/test-gate/local-gate-output.attempt-1.log"
  GATE_RESULT_RECEIPTS="abc123"
  GRADUS_GATE_RESULT_FILE="$gate_result_probe"
  gate_write_result
) || fail "gate_write_result failed"
[[ "$(cat "$gate_result_probe")" == $'failed=pytest,widget\nlog=.release-state/evidence/test-gate/local-gate-output.attempt-1.log\nreceipts=abc123' ]] ||
  fail "gate result file does not carry failed legs, the relative log path and the receipts digest"

# Regression: macOS Bash 3.2 skips an EXIT trap set inside a function piped
# directly to tee unless gate_entry wraps gate_main in an explicit subshell.
for expected_gate_status in 0 7; do
  gate_entry_attempt_log="$diagnostic_test_root/gate-entry-attempt-$expected_gate_status.log"
  gate_entry_stream_log="$diagnostic_test_root/gate-entry-stream-$expected_gate_status.log"
  expected_gate_body="gate-main-body:headless:$expected_gate_status"
  expected_gate_cleanup="gate-main-cleanup:$expected_gate_status"
  expected_attempt_content="${expected_gate_body}"$'\n'"${expected_gate_cleanup}"
  expected_stream_content="==> Gate attempt log: ${gate_entry_attempt_log}"$'\n'"${expected_attempt_content}"
  set +e
  (
    GATE_MODE="milestone"
    gate_open_attempt_log() {
      GATE_ATTEMPT_LOG="$gate_entry_attempt_log"
      : >"$GATE_ATTEMPT_LOG"
    }
    gate_main() {
      trap 'printf "%s\n" "$expected_gate_cleanup"' EXIT
      printf '%s\n' "$expected_gate_body"
      return "$expected_gate_status"
    }
    gate_entry --headless
  ) >"$gate_entry_stream_log" 2>&1
  actual_gate_status=$?
  set -e
  [[ "$actual_gate_status" -eq "$expected_gate_status" ]] ||
    fail "gate_entry --headless returned $actual_gate_status, expected $expected_gate_status"
  [[ -f "$gate_entry_attempt_log" &&
     "$(grep -Fxc "$expected_gate_cleanup" "$gate_entry_attempt_log" || true)" -eq 1 &&
     "$(cat "$gate_entry_attempt_log")" == "$expected_attempt_content" ]] ||
    fail "gate_entry --headless attempt log lacked exact body and single cleanup marker for status $expected_gate_status"
  [[ "$(grep -Fxc "$expected_gate_cleanup" "$gate_entry_stream_log" || true)" -eq 1 &&
     "$(cat "$gate_entry_stream_log")" == "$expected_stream_content" ]] ||
    fail "gate_entry --headless stream lacked exact body and single cleanup marker for status $expected_gate_status"
done

# CrashReporter DialogType restoration: delete the key on exit unless the
# prior value was explicit and not `none`, so a killed or overlapping run
# cannot leave crash dialogs suppressed forever.
run_crash_dialog_case() {
  local case_name="$1" initial_mode="$2" expected_mode="$3"
  local state_file="$diagnostic_test_root/crash-dialog-$case_name.state"
  rm -f "$state_file"
  if [[ "$initial_mode" != "<unset>" ]]; then
    printf '%s\n' "$initial_mode" >"$state_file"
  fi
  (
    defaults() {
      local op="$1" domain="$2" key="$3" value="${4:-}"
      [[ "$domain" == "com.apple.CrashReporter" && "$key" == "DialogType" ]] || return 99
      case "$op" in
        read)
          [[ -f "$state_file" ]] || return 1
          cat "$state_file"
          ;;
        write)
          printf '%s\n' "$value" >"$state_file"
          ;;
        delete)
          rm -f "$state_file"
          ;;
        *)
          return 99
          ;;
      esac
    }
    prior_dialog_type=""
    crash_dialog_changed=0
    suppress_crash_reporter_dialog
    [[ -f "$state_file" && "$(cat "$state_file")" == "none" ]] || exit 11
    restore_crash_reporter_dialog
    [[ "$crash_dialog_changed" -eq 0 ]] || exit 12
  ) || {
    fail "crash dialog case '$case_name' failed during suppress/restore"
    return
  }
  if [[ "$expected_mode" == "<unset>" ]]; then
    [[ ! -e "$state_file" ]] ||
      fail "crash dialog case '$case_name' left DialogType='$(cat "$state_file")' instead of deleting it"
  else
    [[ -f "$state_file" && "$(cat "$state_file")" == "$expected_mode" ]] ||
      fail "crash dialog case '$case_name' did not restore DialogType='$expected_mode'"
  fi
}

run_crash_dialog_case prior-unset "<unset>" "<unset>"
run_crash_dialog_case prior-none "none" "<unset>"
run_crash_dialog_case prior-crashreport "crashreport" "crashreport"

# Restoring when the gate never changed the preference must be a no-op.
unchanged_dialog_state="$diagnostic_test_root/crash-dialog-unchanged.state"
printf 'crashreport\n' >"$unchanged_dialog_state"
(
  defaults() { return 99; }
  prior_dialog_type=""
  crash_dialog_changed=0
  restore_crash_reporter_dialog
) || fail "restore_crash_reporter_dialog called defaults when crash_dialog_changed=0"
[[ "$(cat "$unchanged_dialog_state")" == "crashreport" ]] ||
  fail "restore_crash_reporter_dialog mutated state when crash_dialog_changed=0"

grep -Fq 'suppress_crash_reporter_dialog' "$GATE_SCRIPT" ||
  fail "test-gate.sh does not call suppress_crash_reporter_dialog"
grep -Fq 'restore_crash_reporter_dialog' "$GATE_SCRIPT" ||
  fail "test-gate.sh EXIT trap does not call restore_crash_reporter_dialog"

if [[ "$failure_count" -ne 0 ]]; then
  echo "FAIL: $failure_count test-gate self-check failure(s)" >&2
  exit 1
fi

echo "test-gate.sh counting-leg assertions passed"
