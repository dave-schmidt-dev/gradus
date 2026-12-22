#!/usr/bin/env bash
# Phase-gate for the Gradus iOS/macOS work: boots the pinned simulator and
# runs `xcodebuild test` for all pinned destinations. Exits non-zero on any
# failure (preflight mismatch, build failure, or test failure) so it's safe
# to wire into CI/pre-push as a hard gate.
#
# The gate is a list of legs (declared as `gateLegs` in
# .release/release-adapter.json). Each leg is a function run through
# `gate_leg`, so a leg whose inputs are byte-identical to an earlier pass is
# reused from any worktree instead of rerun. A failing leg never stops the
# others: every leg runs, and the gate lists every failed leg at the end.
#
# Four modes share this one gate. The default is the full milestone gate,
# which runs every leg including the host HID and XCUITest UI journeys.
#   --headless          routine pre-push mode; omits exactly the three
#                       screen-seizing legs in HEADLESS_SKIPPED_LEG_NAMES
#   --release <id>      candidate-bound release mode: headless legs, and the
#                       receipts they used are bound into candidate <id>
#   --ui-verify         only the three screen-seizing legs; the one UI step
#                       per release (app/verify-release-ui)
# Unknown options fail closed.

# Resolve the repository before the executable path can change the working
# directory.  Functions may run after the main body has cd'd into app/, so a
# relative BASH_SOURCE path is no longer rooted at the caller's checkout.
GATE_SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE_REPO_ROOT="$(cd -P "$GATE_SCRIPT_DIR/.." && pwd)"

# Keep this manifest aligned with every test command wrapped by
# `assert_counting_leg`.  The Python paths are intentionally listed here so
# the self-check can detect a new hermetic suite that is not wired into the
# canonical gate.
EXPECTED_COUNTING_LEG_COUNT=20
COUNTING_LEG_NAMES=(
  "swift-testing"
  "pytest"
  "GradusMac"
  "GradusMacUI"
  "GradusCredentialBridge"
  "GradusRefreshAgent"
  "GradusiOS-iPhone"
  "GradusiOS-DensityPhone"
  "GradusiOS-DensityPad"
  "GradusWidget"
  "GradusiOS-iPad"
  "release-candidate"
  "release-candidate-validation"
  "asc-api"
  "build-upload"
  "release-reconcile"
  "testflight-assignment"
  "candidate-walkthrough"
  "release-bridge"
  "GradusiOSUI"
)
COUNTING_LEG_REPORTERS=(
  "swift-testing"
  "pytest"
  "xctest"
  "xctest"
  "xctest"
  "xctest"
  "aggregate-xctest-swift"
  "swift-testing"
  "swift-testing"
  "swift-testing"
  "aggregate-xctest-swift"
  "pytest"
  "pytest"
  "pytest"
  "pytest"
  "pytest"
  "pytest"
  "pytest"
  "pytest"
  "xctest"
)
# Fixed-size image snapshots run in separate, explicitly destination-bound
# phone and pad legs. The iPad UI leg remains independent so neither class of
# evidence can hide a zero-test result in the other.
#
# GradusiOS-iPhone's floor (index 6) is pinned to its exact integrated-gate
# count (363) rather than a loose lower bound, so a test silently dropping out
# of selection fails the gate instead of hiding under slack. Raise it
# deliberately when adding tests there -- and take the number from a real gate
# run, not from the self-check's fixtures, which echo the declared floor back
# and so always look like an exact match. The leg mixes Swift Testing and
# XCTest in one target, so its reporter is `aggregate-xctest-swift` (sum of
# both frameworks' max-seen counts, 336 + 27 here), not `xctest` (max across
# patterns) -- the latter would let the smaller XCTest count silently ride
# under the larger Swift Testing one without ever binding to the
# reported/floor-checked total.
#
# The 2026-09-24 gate observed 130 SwiftPM and 1240 pytest tests. Their floors
# are sized just under those counts, rather than pinned exactly like index 6 --
# GradusiOS-iPhone is a fixed scenario set, while these two grow on most
# commits, and an exact floor there would make every added test a gate edit.
# Slack of a few tests still fails a leg that collapses.
#
# `GradusMac` (index 2) observed 240 tests on 2026-09-24. It retains five tests
# of growth slack, like index 0, while still failing a collapsed suite.
#
# `GradusMacUI` (index 3) is pinned exactly, like index 6: it is a fixed
# scenario set (menu, required-iCloud, quit lifecycle), so losing one is a lost
# behavior rather than ordinary churn.
COUNTING_LEG_MINIMUMS=(127 1200 235 4 16 20 363 3 9 20 18 6 5 5 15 5 5 4 31 18)
COUNTING_LEG_SOURCES=(
  "GradusKit"
  "../tests"
  "GradusMac"
  "GradusMacUITests"
  "GradusCredentialBridgeTests"
  "GradusRefreshAgentTests"
  "GradusiOS-iPhone"
  "GradusiOSTests/DensityLayoutSnapshotTests.swift"
  "GradusiOSTests/DensityLayoutSnapshotTests.swift"
  "GradusWidgetTests"
  "GradusiOS-iPad"
  "test_release_candidate.py"
  "test_release_candidate_validation.py"
  "test_asc_api.py"
  "test_asc_build_upload.py"
  "test_release_reconcile.py"
  "testflight-setup-tests.py"
  "test_walkthrough.py"
  "test_gradus_release_bridge.py"
  "GradusiOSUITests"
)

# These are pixel baselines, not every test in DensityLayoutSnapshotTests.
# The label-fixture semantic test remains in the ordinary iPhone unit suite.
DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS=(
  "GradusiOSTests/densePadPortraitLight()"
  "GradusiOSTests/densePadPortraitDark()"
  "GradusiOSTests/densePadLandscapeDark()"
  "GradusiOSTests/densityStandardPadPortraitLight()"
  "GradusiOSTests/densityLargePadPortraitLight()"
  "GradusiOSTests/densityLargePadPortraitExtraExtraExtraLarge()"
  "GradusiOSTests/densityCompactPadPortraitExtraExtraExtraLarge()"
  "GradusiOSTests/densityLargePhoneDark()"
  "GradusiOSTests/densityCompactPhoneAccessibility1()"
  "GradusiOSTests/densityCompactPhoneAccessibility5()"
  "GradusiOSTests/densityLargePadPortraitAccessibility1()"
  "GradusiOSTests/densityLargePadPortraitAccessibility5()"
)
DENSITY_PHONE_SNAPSHOT_TEST_SELECTORS=(
  "GradusiOSTests/densityLargePhoneDark()"
  "GradusiOSTests/densityCompactPhoneAccessibility1()"
  "GradusiOSTests/densityCompactPhoneAccessibility5()"
)
DENSITY_PAD_SNAPSHOT_TEST_SELECTORS=(
  "GradusiOSTests/densePadPortraitLight()"
  "GradusiOSTests/densePadPortraitDark()"
  "GradusiOSTests/densePadLandscapeDark()"
  "GradusiOSTests/densityStandardPadPortraitLight()"
  "GradusiOSTests/densityLargePadPortraitLight()"
  "GradusiOSTests/densityLargePadPortraitExtraExtraExtraLarge()"
  "GradusiOSTests/densityCompactPadPortraitExtraExtraExtraLarge()"
  "GradusiOSTests/densityLargePadPortraitAccessibility1()"
  "GradusiOSTests/densityLargePadPortraitAccessibility5()"
)
COUNTING_LEG_RUN_COUNT=0

# Routine pushes select --headless; the full milestone gate keeps every leg.
# Headless omits exactly the screen-seizing legs below -- host HID automation
# (GradusMacUI) and the two simulator XCUITest legs -- and its expected-leg
# accounting subtracts them instead of pretending they ran. The phone and pad
# density image snapshots are XCTest unit legs and stay enabled.
GATE_MODE="milestone"
GATE_CANDIDATE_ID=""
HEADLESS_SKIPPED_LEG_NAMES=("GradusMacUI" "GradusiOS-iPad" "GradusiOSUI")

gate_mode_runs_ui_legs() {
  [[ "$GATE_MODE" == "milestone" || "$GATE_MODE" == "ui-verify" ]]
}

# The receipt mode gate_leg understands for each gate mode.
gate_legs_mode() {
  case "$GATE_MODE" in
    milestone) printf 'full\n' ;;
    headless | release | ui-verify) printf '%s\n' "$GATE_MODE" ;;
    *) return 1 ;;
  esac
}

headless_skipped_leg() {
  local leg_name="$1" skipped_leg
  for skipped_leg in "${HEADLESS_SKIPPED_LEG_NAMES[@]}"; do
    [[ "$leg_name" == "$skipped_leg" ]] && return 0
  done
  return 1
}

expected_counting_leg_count() {
  case "$GATE_MODE" in
    milestone) printf '%s\n' "$EXPECTED_COUNTING_LEG_COUNT" ;;
    ui-verify) printf '%s\n' "${#HEADLESS_SKIPPED_LEG_NAMES[@]}" ;;
    *) printf '%s\n' "$((EXPECTED_COUNTING_LEG_COUNT - ${#HEADLESS_SKIPPED_LEG_NAMES[@]}))" ;;
  esac
}

is_canonical_swift_path() {
  local path="$1"
  [[ "$path" == app/*.swift || "$path" == app/**/*.swift ]] || return 1
  case "$path" in
    app/build/*|app/GradusKit/.build/*|app/DerivedData/*|app/.build/*|app/Pods/*|app/Carthage/*|app/Packages/*|app/Generated/*|app/*/Generated/*)
      return 1
      ;;
  esac
}

collect_changed_swift_paths() {
  local base="$1" path existing candidate_index records_file
  CHANGED_SWIFT_PATHS=()
  CHANGED_SWIFT_PATH_COUNT=0
  records_file="$(mktemp "${TMPDIR:-/private/tmp}/gradus-static-paths.XXXXXX")" || return 1
  if ! {
    git -C "$GATE_REPO_ROOT" diff --name-only -z --diff-filter=ACMR "$base...HEAD" --
    git -C "$GATE_REPO_ROOT" diff --name-only -z --diff-filter=ACMR --cached --
    git -C "$GATE_REPO_ROOT" diff --name-only -z --diff-filter=ACMR --
    git -C "$GATE_REPO_ROOT" ls-files --others --exclude-standard -z --
  } >"$records_file"; then
    rm -f "$records_file"
    echo "FAIL: could not enumerate changed Swift paths" >&2
    return 1
  fi
  while IFS= read -r -d '' path; do
    is_canonical_swift_path "$path" || continue
    [[ -f "$GATE_REPO_ROOT/$path" ]] || continue
    existing=0
    for ((candidate_index = 0; candidate_index < CHANGED_SWIFT_PATH_COUNT; candidate_index++)); do
      [[ "${CHANGED_SWIFT_PATHS[candidate_index]}" == "$path" ]] && existing=1 && break
    done
    if [[ "$existing" -eq 0 ]]; then
      CHANGED_SWIFT_PATHS[CHANGED_SWIFT_PATH_COUNT]="$path"
      CHANGED_SWIFT_PATH_COUNT=$((CHANGED_SWIFT_PATH_COUNT + 1))
    fi
  done <"$records_file"
  rm -f "$records_file"
}

run_changed_swift_static_checks() {
  local base="${GRADUS_STATIC_BASE:-}"
  if [[ -z "$base" ]]; then
    echo "FAIL: GRADUS_STATIC_BASE must name the Git revision used for changed Swift static checks" >&2
    return 2
  fi
  if ! git -C "$GATE_REPO_ROOT" cat-file -e "$base^{commit}" 2>/dev/null; then
    echo "FAIL: GRADUS_STATIC_BASE is not a valid Git commit: $base" >&2
    return 2
  fi

  echo "==> Static preflight: pinned SwiftLint and SwiftFormat versions"
  "$GATE_REPO_ROOT/scripts/check-static-tool-versions.sh" || return $?
  collect_changed_swift_paths "$base" || return $?
  if [[ "$CHANGED_SWIFT_PATH_COUNT" -eq 0 ]]; then
    echo "    Changed Swift scope is empty; SwiftLint and SwiftFormat have no files to inspect."
    return 0
  fi

  echo "==> SwiftLint: $CHANGED_SWIFT_PATH_COUNT changed canonical Swift file(s)"
  (cd "$GATE_REPO_ROOT" && swiftlint lint --strict --no-cache --force-exclude \
    --config .swiftlint.yml --baseline .swiftlint-baseline.json "${CHANGED_SWIFT_PATHS[@]}") || return $?
  echo "==> SwiftFormat lint: $CHANGED_SWIFT_PATH_COUNT changed canonical Swift file(s)"
  (cd "$GATE_REPO_ROOT" && swiftformat --lint --cache ignore --config .swiftformat \
    "${CHANGED_SWIFT_PATHS[@]}") || return $?
}

validate_counting_leg_declarations() {
  local leg_count="${#COUNTING_LEG_NAMES[@]}"
  if [[ "$leg_count" -ne "$EXPECTED_COUNTING_LEG_COUNT" ||
        "${#COUNTING_LEG_REPORTERS[@]}" -ne "$EXPECTED_COUNTING_LEG_COUNT" ||
        "${#COUNTING_LEG_MINIMUMS[@]}" -ne "$EXPECTED_COUNTING_LEG_COUNT" ||
        "${#COUNTING_LEG_SOURCES[@]}" -ne "$EXPECTED_COUNTING_LEG_COUNT" ]]; then
    echo "FAIL: counting-leg declarations disagree (expected $EXPECTED_COUNTING_LEG_COUNT, names $leg_count, reporters ${#COUNTING_LEG_REPORTERS[@]}, floors ${#COUNTING_LEG_MINIMUMS[@]}, sources ${#COUNTING_LEG_SOURCES[@]})" >&2
    return 1
  fi

  local index
  for ((index = 0; index < leg_count; index++)); do
    if ! [[ "${COUNTING_LEG_MINIMUMS[index]}" =~ ^[1-9][0-9]*$ ]]; then
      echo "FAIL: counting leg '${COUNTING_LEG_NAMES[index]}' has invalid minimum '${COUNTING_LEG_MINIMUMS[index]}'" >&2
      return 1
    fi
  done

  if ! gate_legs_mode >/dev/null; then
    echo "FAIL: unknown gate mode '$GATE_MODE' (expected milestone, headless, release or ui-verify)" >&2
    return 1
  fi

  # The headless subtraction is only trustworthy while every omitted leg is a
  # real manifest entry: a typo here would silently lower the expected count.
  local skipped_leg skipped_found
  for skipped_leg in "${HEADLESS_SKIPPED_LEG_NAMES[@]}"; do
    skipped_found=0
    for ((index = 0; index < leg_count; index++)); do
      if [[ "${COUNTING_LEG_NAMES[index]}" == "$skipped_leg" ]]; then
        skipped_found=1
        break
      fi
    done
    if [[ "$skipped_found" -ne 1 ]]; then
      echo "FAIL: headless-skipped leg '$skipped_leg' is not a declared counting leg" >&2
      return 1
    fi
  done
}

validate_density_image_snapshot_selectors() {
  local selector
  if [[ "${#DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}" -ne 12 ]]; then
    echo "FAIL: expected 12 canonical density image snapshots, found ${#DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}" >&2
    return 1
  fi
  for selector in "${DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}"; do
    if [[ ! "$selector" =~ ^GradusiOSTests/[A-Za-z0-9_]+\(\)$ ]]; then
      echo "FAIL: invalid density image snapshot selector '$selector'" >&2
      return 1
    fi
  done
}

persist_test_gate_diagnostic() {
  # Every command captured by this gate is credential-free. Preserve failed
  # transcripts beside the existing local release evidence so release_tools
  # can discard its child streams without making the failing leg unknowable.
  local leg_name="$1" output_file="$2" diagnostic_root diagnostic_name diagnostic_path
  diagnostic_root="${GRADUS_TEST_GATE_DIAGNOSTIC_ROOT:-$GATE_REPO_ROOT/.release-state/evidence/test-gate}"
  diagnostic_name="${leg_name//[^A-Za-z0-9._-]/_}"
  diagnostic_path="$diagnostic_root/${diagnostic_name}-$(date -u '+%Y%m%dT%H%M%SZ')-${BASHPID:-$$}-${RANDOM:-0}.log"
  if mkdir -p "$diagnostic_root" \
      && chmod 700 "$diagnostic_root" \
      && /bin/cp "$output_file" "$diagnostic_path" \
      && chmod 600 "$diagnostic_path"; then
    echo "    Diagnostic output preserved at $diagnostic_path" >&2
    rm -f "$output_file"
    return 0
  fi
  echo "FAIL: could not preserve diagnostic output for counting leg '$leg_name'" >&2
  [[ ! -d "$diagnostic_root" ]] || rm -f "$diagnostic_path"
  rm -f "$output_file"
  return 1
}

sweep_stale_test_gate_transcripts() {
  local tmp_root="${TMPDIR:-/tmp}" transcript lsof_result lsof_status
  [[ -d "$tmp_root" ]] || return 0
  command -v lsof >/dev/null 2>&1 || return 0
  while IFS= read -r -d '' transcript; do
    if lsof_result="$(lsof -t "$transcript" 2>&1)"; then
      continue
    else
      lsof_status=$?
    fi
    # lsof exits 1 with no output when no process has the exact path open.
    # Any warning, other status, or open descriptor makes the sweep skip it.
    [[ "$lsof_status" -eq 1 && -z "$lsof_result" ]] || continue
    rm -f "$transcript" 2>/dev/null || true
  done < <(find "$tmp_root" -maxdepth 1 -type f -name 'gradus-test-gate.*' -mmin +1440 -print0 2>/dev/null)
}

sweep_stale_gate_derived_data() {
  local tmp_root="${TMPDIR:-/tmp}" uid app_root candidate owner info_plist workspace_path
  local recent foreign open_output open_status
  [[ -d "$tmp_root" && ! -L "$tmp_root" ]] || return 0
  tmp_root="$(cd -P "$tmp_root" && pwd -P)" || return 0
  command -v lsof >/dev/null 2>&1 || return 0
  app_root="$(cd -P "$GATE_SCRIPT_DIR" && pwd -P)" || return 0
  uid="$(id -u)" || return 0
  while IFS= read -r -d '' candidate; do
    [[ ! -L "$candidate" ]] || continue
    owner="$(stat -f '%u' "$candidate" 2>/dev/null)" || continue
    [[ "$owner" == "$uid" ]] || continue
    info_plist="$candidate/info.plist"
    [[ -f "$info_plist" && ! -L "$info_plist" ]] || continue
    workspace_path="$(/usr/bin/plutil -extract WorkspacePath raw -o - "$info_plist" 2>/dev/null)" || continue
    [[ -d "$workspace_path" ]] || continue
    workspace_path="$(cd -P "$workspace_path" && pwd -P)" || continue
    [[ "$workspace_path" == "$app_root/Gradus.xcodeproj" || \
       "$workspace_path" == "$app_root/Gradus.xcodeproj/project.xcworkspace" ]] || continue
    if recent="$(find "$candidate" -mmin -1440 -print -quit 2>/dev/null)"; then
      [[ -z "$recent" ]] || continue
    else
      continue
    fi
    if foreign="$(find "$candidate" ! -uid "$uid" -print -quit 2>/dev/null)"; then
      [[ -z "$foreign" ]] || continue
    else
      continue
    fi
    echo "==> Checking stale gate DerivedData for open files: $candidate" >&2
    if open_output="$(lsof -t +D "$candidate" 2>&1)"; then
      continue
    else
      open_status=$?
    fi
    [[ "$open_status" -eq 1 && -z "$open_output" ]] || continue
    if rm -rf "$candidate" 2>/dev/null; then
      echo "    Removed stale gate DerivedData: $candidate" >&2
    fi
  done < <(find "$tmp_root" -mindepth 1 -maxdepth 1 -type d -name 'gate-derived-data.*' -print0 2>/dev/null)
}

assert_counting_leg() {
  local leg_name="$1"
  shift
  local leg_index=-1
  local index
  for ((index = 0; index < ${#COUNTING_LEG_NAMES[@]}; index++)); do
    if [[ "${COUNTING_LEG_NAMES[index]}" == "$leg_name" ]]; then
      leg_index="$index"
      break
    fi
  done
  if [[ "$leg_index" -lt 0 ]]; then
    echo "FAIL: undeclared counting leg '$leg_name'" >&2
    return 1
  fi

  # The mode guard lives at the one seam every counted leg passes through, so
  # headless and release modes cannot execute a screen-seizing leg even if a
  # caller forgets to wrap it. The command is refused before it is invoked.
  if ! gate_mode_runs_ui_legs && headless_skipped_leg "$leg_name"; then
    echo "FAIL: counting leg '$leg_name' is screen-seizing and excluded in $GATE_MODE mode" >&2
    return 1
  fi

  local output_file
  output_file="$(mktemp "${TMPDIR:-/tmp}/gradus-test-gate.XXXXXX")"
  local prior_int_trap prior_term_trap
  prior_int_trap="$(trap -p INT || true)"
  prior_term_trap="$(trap -p TERM || true)"
  trap 'rm -f "$output_file"; exit 130' INT
  trap 'rm -f "$output_file"; exit 143' TERM
  local command_status=0
  if "$@" 2>&1 | tee "$output_file"; then
    :
  else
    command_status="$?"
  fi
  if [[ "$command_status" -ne 0 ]]; then
    echo "FAIL: counting leg '$leg_name' exited with status $command_status" >&2
    persist_test_gate_diagnostic "$leg_name" "$output_file" || true
    if [[ -n "$prior_int_trap" ]]; then eval "$prior_int_trap"; else trap - INT; fi
    if [[ -n "$prior_term_trap" ]]; then eval "$prior_term_trap"; else trap - TERM; fi
    return "$command_status"
  fi

  local reported_count reporter
  reporter="${COUNTING_LEG_REPORTERS[leg_index]}"
  if [[ "$reporter" == "aggregate-xctest-swift" ]]; then
    reported_count="$(awk '
      function number(value) {
        gsub(/[^0-9]/, "", value)
        return value + 0
      }
      {
        if (match($0, /Test run with [0-9]+ tests?/)) {
          value = number(substr($0, RSTART, RLENGTH))
          if (value > swift_testing) swift_testing = value
        }
        if (match($0, /Executed [0-9]+ tests?/)) {
          value = substr($0, RSTART, RLENGTH)
          sub(/^Executed /, "", value)
          value = number(value)
          if (value > xctest) xctest = value
        }
      }
      END { if (swift_testing || xctest) print swift_testing + xctest }
    ' "$output_file")"
  else
    reported_count="$(awk '
    function record(value) {
      gsub(/[^0-9]/, "", value)
      if (value != "") {
        value = value + 0
        if (value > maximum) maximum = value
      }
      found = 1
    }
    {
      if (match($0, /Test run with [0-9]+ tests?/)) {
        value = substr($0, RSTART, RLENGTH)
        sub(/^Test run with /, "", value)
        record(value)
      }
      if (match($0, /[0-9]+ passed/)) {
        record(substr($0, RSTART, RLENGTH))
      }
      if (match($0, /Executed [0-9]+ tests?/)) {
        value = substr($0, RSTART, RLENGTH)
        sub(/^Executed /, "", value)
        record(value)
      }
    }
    END { if (found) print maximum }
    ' "$output_file")"
  fi
  if [[ -z "$reported_count" ]]; then
    echo "FAIL: counting leg '$leg_name' reported no recognized test count" >&2
    persist_test_gate_diagnostic "$leg_name" "$output_file" || true
    if [[ -n "$prior_int_trap" ]]; then eval "$prior_int_trap"; else trap - INT; fi
    if [[ -n "$prior_term_trap" ]]; then eval "$prior_term_trap"; else trap - TERM; fi
    return 1
  fi
  if [[ "$reported_count" -lt "${COUNTING_LEG_MINIMUMS[leg_index]}" ]]; then
    echo "FAIL: counting leg '$leg_name' reported $reported_count tests; minimum is ${COUNTING_LEG_MINIMUMS[leg_index]}" >&2
    persist_test_gate_diagnostic "$leg_name" "$output_file" || true
    if [[ -n "$prior_int_trap" ]]; then eval "$prior_int_trap"; else trap - INT; fi
    if [[ -n "$prior_term_trap" ]]; then eval "$prior_term_trap"; else trap - TERM; fi
    return 1
  fi
  rm -f "$output_file"
  if [[ -n "$prior_int_trap" ]]; then eval "$prior_int_trap"; else trap - INT; fi
  if [[ -n "$prior_term_trap" ]]; then eval "$prior_term_trap"; else trap - TERM; fi

  COUNTING_LEG_RUN_COUNT=$((COUNTING_LEG_RUN_COUNT + 1))
  echo "    $leg_name: $reported_count tests reported (minimum ${COUNTING_LEG_MINIMUMS[leg_index]}). OK."
}

assert_counting_legs_complete() {
  local expected_count
  expected_count="$(expected_counting_leg_count)"
  if [[ "$COUNTING_LEG_RUN_COUNT" -ne "$expected_count" ]]; then
    echo "FAIL: ran $COUNTING_LEG_RUN_COUNT of $expected_count expected counting legs ($GATE_MODE mode)" >&2
    return 1
  fi
}

# xcodebuild can leave an orphaned test runner behind while its parent remains
# alive indefinitely. Keep the deadline local to the one leg that has shown
# this failure mode; ordinary command exits retain their exact status, while a
# deadline produces the conventional 124 timeout status and visible evidence.
run_with_deadline() {
  local deadline_seconds="$1" label="$2"
  shift 2
  if ! [[ "$deadline_seconds" =~ ^[1-9][0-9]*$ ]]; then
    echo "FAIL: invalid deadline for $label: '$deadline_seconds'" >&2
    return 2
  fi
  if [[ "$#" -eq 0 ]]; then
    echo "FAIL: no command supplied for $label" >&2
    return 2
  fi

  local marker child_pid watchdog_pid command_status
  marker="$(mktemp "${TMPDIR:-/tmp}/gradus-test-deadline.XXXXXX")" || return 1
  rm -f "$marker"
  echo "==> $label (deadline ${deadline_seconds}s)"
  "$@" &
  child_pid=$!
  (
    sleep "$deadline_seconds"
    if kill -0 "$child_pid" >/dev/null 2>&1; then
      printf '%s\n' timed_out > "$marker"
      kill -TERM "$child_pid" >/dev/null 2>&1 || true
      for _ in {1..20}; do
        kill -0 "$child_pid" >/dev/null 2>&1 || exit 0
        sleep 0.25
      done
      if kill -0 "$child_pid" >/dev/null 2>&1; then
        echo "FAIL: $label did not exit after TERM; killing" >&2
        kill -KILL "$child_pid" >/dev/null 2>&1 || true
      fi
    fi
  ) >/dev/null 2>&1 &
  watchdog_pid=$!

  if wait "$child_pid"; then
    command_status=0
  else
    command_status="$?"
  fi
  kill "$watchdog_pid" >/dev/null 2>&1 || true
  wait "$watchdog_pid" >/dev/null 2>&1 || true
  if [[ -s "$marker" ]]; then
    command_status=124
    echo "FAIL: $label exceeded ${deadline_seconds}s; terminating" >&2
  else
    report_external_termination "$label" "$command_status"
  fi
  rm -f "$marker"
  return "$command_status"
}

# Say so when a leg was killed rather than failed.
#
# The watchdog above writes the marker before it signals, so a termination
# status reaching here with an empty marker came from outside this gate --
# `apple-ui-test-lock` handing the machine to another holder, a harness
# timeout, or someone at the keyboard. Without this the leg printed the same
# "failed" line a real assertion failure prints, and the run was read as a
# regression in code that was never allowed to finish.
#
# The status still propagates unchanged: an interrupted leg proved nothing, so
# the gate must not pass. Only the explanation changes. A test binary that
# exits 130/137/143 on its own would be described this way too; nothing in the
# exit status distinguishes the two, and mislabelling a real failure as a kill
# is the safer error here because both stop the gate.
report_external_termination() {
  local label="$1" status="$2" signal
  case "$status" in
    130) signal="SIGINT" ;;
    137) signal="SIGKILL" ;;
    143) signal="SIGTERM" ;;
    *) return 0 ;;
  esac
  echo "FAIL: $label was terminated by $signal from outside this gate" >&2
  echo "      (exit $status, no deadline fired) -- the leg was killed, not failed," >&2
  echo "      so it proved nothing about the code. Re-run it before reading this" >&2
  echo "      as a regression." >&2
}

validate_macos_version_pin() {
  local pin_path="$1"
  local active_version="$2"
  local pinned_version

  if [[ ! -f "$pin_path" ]]; then
    echo "FAIL: macOS version pin is missing: $pin_path" >&2
    return 1
  fi
  if ! pinned_version="$(<"$pin_path")"; then
    echo "FAIL: could not read macOS version pin: $pin_path" >&2
    return 1
  fi
  # sw_vers omits a zero patch component (macOS 27.2, not 27.2.0), so both
  # forms are valid; the comparison below stays an exact string match.
  if [[ ! "$pinned_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "FAIL: macOS version pin is malformed: '$pinned_version' ($pin_path)" >&2
    return 1
  fi
  if [[ ! "$active_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "FAIL: sw_vers returned a malformed macOS version: '$active_version'" >&2
    return 1
  fi
  if [[ "$active_version" != "$pinned_version" ]]; then
    echo "FAIL: active macOS is $active_version, pinned to $pinned_version (.macos-version)" >&2
    echo "      snapshot baselines are host-OS-specific — update the pin and baselines deliberately on upgrade." >&2
    return 1
  fi
}

# Must match the local package dependency declared by
# app/GradusKit/Package.swift.
GRADUSKIT_DIAGNOSTICS_SDK_MANIFEST_RELATIVE_PATH="../../../apple_developer/diagnostics_contracts/swift/Package.swift"

diagnostics_sdk_manifest_path() {
  local gradus_kit_dir="$1"
  printf '%s/%s\n' "$gradus_kit_dir" "$GRADUSKIT_DIAGNOSTICS_SDK_MANIFEST_RELATIVE_PATH"
}

preflight_diagnostics_sdk_manifest() {
  local manifest_path="$1"
  if [[ ! -f "$manifest_path" || ! -r "$manifest_path" ]]; then
    echo "FAIL: required sibling apple_developer diagnostics SDK Package.swift is missing or unreadable: $manifest_path" >&2
    return 1
  fi
}

run_gradus_kit_tests() {
  local scratch_dir status=0
  scratch_dir="$(mktemp -d "${TMPDIR:-/private/tmp}/gradus-kit-tests.XXXXXX")" || return 1

  # SwiftPM's in-checkout test bundle inherits File Provider metadata under
  # ~/Documents, which codesign rejects as resource-fork/Finder detritus. Keep
  # the entire disposable build outside the synced checkout instead of
  # mutating the package cache or weakening signing.
  assert_counting_leg "swift-testing" swift test \
    --package-path GradusKit \
    --scratch-path "$scratch_dir" || status=$?

  rm -rf "$scratch_dir"
  return "$status"
}

# ---- Leg runner --------------------------------------------------------------
#
# Every leg below is a function so its argv is stable: `gate_leg` keys a
# receipt on the exact argv, and a leg that named a DerivedData directory or a
# simulator UDID on its command line could never be reused. Everything
# per-run (DerivedData, simulators, staged sources) is a global the leg
# functions create on demand, so a reused leg costs no simulator and no build.
#
# `set -e` is inert inside a function called from an `||` list, which is how
# `gate_leg` is called; each step therefore ends `|| return $?` (or collects a
# status) instead of relying on it.

GATE_FAILED_LEGS=()
GATE_RESULT_RECEIPTS=""
LEG_RAN=0
XCODE_ENV_READY=0
IPHONE_SIM_READY=0
IPAD_SIM_READY=0
prior_dialog_type=""
crash_dialog_changed=0
derived_data_dir=""

# A crashing test (e.g. a segfault inside a snapshot-diffing dependency)
# still produces a valid, useful .ips in ~/Library/Logs/DiagnosticReports --
# only the interactive "GradusiOS quit unexpectedly" dialog is suppressed,
# scoped to this run and restored on exit. If the prior value was unset or
# already `none` (for example from a killed or overlapping run), delete the
# key on exit instead of preserving `none` forever.
suppress_crash_reporter_dialog() {
  prior_dialog_type="$(defaults read com.apple.CrashReporter DialogType 2>/dev/null || true)"
  crash_dialog_changed=1
  defaults write com.apple.CrashReporter DialogType none
}

restore_crash_reporter_dialog() {
  [[ "$crash_dialog_changed" -eq 1 ]] || return 0
  if [[ -n "$prior_dialog_type" && "$prior_dialog_type" != "none" ]]; then
    defaults write com.apple.CrashReporter DialogType "$prior_dialog_type"
  else
    defaults delete com.apple.CrashReporter DialogType >/dev/null 2>&1 || true
  fi
  crash_dialog_changed=0
}

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# `rm -rf` on DerivedData does not unregister what LaunchServices already
# recorded: every gate run built `GradusMac.app` under a fresh temp path,
# xcodebuild registered it, and the entry outlived the directory. By
# 2026-08-26 that had accumulated 404 dead Gradus bundles, all named
# `GradusMac`, all `com.zerodelta.gradus.mac.dev`. Unregister before deleting.
gate_unregister_bundles() {
  local bundle
  [[ -n "$derived_data_dir" && -d "$derived_data_dir" ]] || return 0
  [[ -x "$LSREGISTER" ]] || return 0
  # Prune the index store, which is the only large subtree here and holds no
  # bundles, then take every `.app` at any depth -- including helpers nested
  # inside a test runner, which LaunchServices records as their own entries.
  # A depth cap would be shorter and would silently miss whatever sat deeper.
  while IFS= read -r bundle; do
    "$LSREGISTER" -u "$bundle" >/dev/null 2>&1 || true
  done < <(find "$derived_data_dir" -type d -name Index.noindex -prune -o \
    -type d -name "*.app" -print 2>/dev/null)
}

sim_udid=""
ipad_udid=""

# The pins every simulator leg shares. They are context for the receipt digest
# as well as the create arguments, so a runtime or device change reruns them.
SIM_OS_VERSION="26.5"
SIM_RUNTIME_ID="com.apple.CoreSimulator.SimRuntime.iOS-26-5"
SIM_DEVICETYPE_ID="com.apple.CoreSimulator.SimDeviceType.iPhone-16"
# The iPad destination exists because it is the only one where the adaptive
# grid resolves to more than one column -- the iPhone runs the same dense
# cards in a single column (INV-12), so both destinations execute
# `DensityLayoutXCUITests` for real and neither is proven by the other.
# Image baselines are iPad-canonical because they require fixed 834x1194 host
# geometry; iPhone coverage remains UI tests and non-snapshot units.
# Pinned to the 11-inch (834x1194 points) because that is exactly the geometry
# `DensityLayoutSnapshotTests` records its baselines at; a different iPad
# would still be "regular width" but would no longer describe the same layout
# the snapshots do. The iPad leg selects the UI tests and the 12 canonical
# image snapshot functions; rerunning the whole iOS suite on a second simulator
# would roughly double the gate's slowest phase.
IPAD_DEVICETYPE_ID="com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-12GB"

# Print a Python >= 3.11 for release_tools (receipts call it). The release
# wrappers resolve the same way: Homebrew Python at /opt/homebrew/bin/python3
# first (3.14+), never macOS system Python 3.9.
gate_release_python() {
  local candidate
  for candidate in \
    "${GRADUS_RELEASE_PYTHON:-}" \
    /opt/homebrew/bin/python3 \
    python3 python3.13 python3.12 python3.11 \
    /usr/local/bin/python3; do
    [[ -n "$candidate" ]] || continue
    candidate="$(command -v "$candidate" 2>/dev/null)" || continue
    "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null || continue
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
}

# run_leg <leg-id> <counting-legs> [gate_leg options] -- <function>
#
# Run or reuse one declared leg and record a failure instead of stopping. A
# reused leg never executes its counting assertions, so its share of the
# expected total (<counting-legs>) is added here; a leg `gate_leg` deferred
# (a UI leg outside milestone and ui-verify) contributes nothing.
run_leg() {
  local leg_id="$1" counted="$2" status=0 used_before
  shift 2
  LEG_RAN=0
  used_before="${#GATE_LEGS_USED[@]}"
  gate_leg "$leg_id" "$@" || status=$?
  if [[ "$status" -ne 0 ]]; then
    GATE_FAILED_LEGS+=("$leg_id")
    echo "FAIL: gate leg '$leg_id' failed (status $status)" >&2
    return 0
  fi
  if [[ "$LEG_RAN" -eq 0 && "${#GATE_LEGS_USED[@]}" -gt "$used_before" ]]; then
    COUNTING_LEG_RUN_COUNT=$((COUNTING_LEG_RUN_COUNT + counted))
  fi
}

# gate_step <name> <command...>: a check that is not a receipted leg. The
# changed-Swift static checks depend on GRADUS_STATIC_BASE, a revision the
# input digest does not cover, so they always run.
gate_step() {
  local name="$1" status=0
  shift
  "$@" || status=$?
  if [[ "$status" -ne 0 ]]; then
    GATE_FAILED_LEGS+=("$name")
    echo "FAIL: gate step '$name' failed (status $status)" >&2
  fi
  return 0
}

# Preflight, project generation and run-scoped state shared by every Xcode
# leg. It runs once, the first time an Xcode leg actually executes.
ensure_xcode_env() {
  [[ "$XCODE_ENV_READY" -eq 0 ]] || return 0
  local active_xcode_version active_macos_version

  echo "==> Preflight: Xcode + simulator OS must match the pins (PM-9)"
  # One `awk` that reads to EOF, rather than `| head -1 | awk ...`. `head` exits
  # as soon as it has its line, and if `xcodebuild` is still writing it takes
  # SIGPIPE; under `set -euo pipefail` that surfaces as the gate aborting with
  # 141 right here, before a single test runs, and the log just stops after the
  # banner above with no error text -- which reads like a clean run to anything
  # tailing it. Observed once in three runs on 2026-08-06.
  #
  # Note `awk 'NR==1{print $2; exit}'` would NOT fix it: that `exit` closes the
  # pipe exactly as early as `head` does. Consuming the whole stream is the
  # point, not matching only the first line.
  active_xcode_version="$(xcodebuild -version | awk 'NR==1{print $2}')"
  if [[ "$active_xcode_version" != "$PINNED_XCODE_VERSION" ]]; then
    echo "FAIL: active Xcode is $active_xcode_version, pinned to $PINNED_XCODE_VERSION (.xcode-version)" >&2
    echo "      floating minor versions silently break OS-specific snapshot baselines — regenerate deliberately on upgrade." >&2
    return 1
  fi

  if ! active_macos_version="$(sw_vers -productVersion)"; then
    echo "FAIL: could not read the active macOS version with sw_vers -productVersion" >&2
    return 1
  fi
  validate_macos_version_pin "$PINNED_MACOS_VERSION_PATH" "$active_macos_version" || return 1

  if ! grep -q "iOS $SIM_OS_VERSION " < <(xcrun simctl list runtimes); then
    echo "FAIL: iOS $SIM_OS_VERSION runtime is not installed (pinned simulator OS)" >&2
    return 1
  fi
  echo "    Xcode $active_xcode_version, macOS $active_macos_version, iOS $SIM_OS_VERSION runtime present. OK."

  echo "==> Regenerating Xcode project from project.yml"
  xcodegen generate || return $?

  suppress_crash_reporter_dialog

  echo "==> Sweeping stale Gradus gate simulators (>24h)"
  local swept_count
  swept_count="$(gate_sweep gradus)"
  echo "    Swept $swept_count stale gate device(s)."

  # All Xcode test legs use one fresh, run-scoped DerivedData directory. This
  # prevents a stale Mac XCTest runner (especially one produced by an older
  # unsigned invocation) from being rediscovered by testmanagerd on the next
  # run. The iOS legs also need isolation so snapshot resources cannot survive a
  # source change. Sharing the directory within this gate keeps package/build
  # reuse while making the entire test run disposable.
  derived_data_dir="$(gate_derived_data)"
  gradus_mac_inv7_source_root="$derived_data_dir/inv7-source/GradusMac"
  gradus_mac_snapshot_root="$derived_data_dir/snapshots/__Snapshots__"
  gradus_mac_banked_fixture_path="$derived_data_dir/fixtures/banked-observation-v1.json"
  gradus_bridge_stage_root="$derived_data_dir/bridge-source"
  gradus_bridge_source_root="$gradus_bridge_stage_root/app"
  XCODE_ENV_READY=1
}

ensure_iphone_simulator() {
  [[ "$IPHONE_SIM_READY" -eq 0 ]] || return 0
  ensure_xcode_env || return $?
  echo "==> Creating disposable Gradus gate iPhone simulator (iOS $SIM_OS_VERSION)"
  sim_udid="$(gate_sim_create gradus iphone "$SIM_DEVICETYPE_ID" "$SIM_RUNTIME_ID")" || return $?
  echo "    Simulator UDID: $sim_udid"
  xcrun simctl bootstatus "$sim_udid" -b || true
  IPHONE_SIM_READY=1
}

ensure_ipad_simulator() {
  [[ "$IPAD_SIM_READY" -eq 0 ]] || return 0
  ensure_xcode_env || return $?
  echo "==> Creating disposable Gradus gate iPad simulator (iOS $SIM_OS_VERSION)"
  ipad_udid="$(gate_sim_create gradus ipad "$IPAD_DEVICETYPE_ID" "$SIM_RUNTIME_ID")" || return $?
  echo "    iPad UDID: $ipad_udid"
  xcrun simctl bootstatus "$ipad_udid" -b || true
  IPAD_SIM_READY=1
}

is_simulator_booted() {
  local udid="$1"
  xcrun simctl list devices "$SIM_OS_VERSION" |
    grep -F "$udid) (Booted)" >/dev/null
}

# A completed iPad XCTest runner can leave testmanagerd's Accessibility session
# attached to the wrong CoreSimulator device. Restart the iPhone target after
# retiring the iPad runner so the next AX-loaded notification is fresh. Only
# the UI legs need this handoff; the unit legs never churn simulator sessions.
reset_simulator_ui_session_for_iphone() {
  echo "==> Resetting simulator UI session before iPhone UI tests"
  if [[ -n "$ipad_udid" ]] && is_simulator_booted "$ipad_udid"; then
    xcrun simctl shutdown "$ipad_udid" || return $?
  fi
  if is_simulator_booted "$sim_udid"; then
    xcrun simctl shutdown "$sim_udid" || return $?
  fi
  xcrun simctl boot "$sim_udid" || return $?
  xcrun simctl bootstatus "$sim_udid" -b || return $?
}

# ---- Legs --------------------------------------------------------------------

# Hermetic shell suites. Each one fails loudly on its own; they are not
# counting legs (the counting legs are the test-*framework* reporters), and
# one failing never hides the others.
leg_hermetic_shell() {
  LEG_RAN=1
  local status=0

  echo "==> Hermetic notarization script behavior tests"
  ./test-notary-scripts.sh || status=1

  # Not a counting leg: it is a shell suite like the ones around it.
  echo "==> Hermetic Mac bundle signing and structure tests"
  ./test-mac-bundle-structure.sh || status=1

  echo "==> Hermetic test-count gate behavior tests"
  ./test-gate-selfcheck.sh || status=1

  echo "==> Hermetic iOS upload wrapper behavior tests"
  ./test-archive-upload-ios.sh || status=1

  echo "==> Hermetic local Mac install behavior tests"
  ./test-install-mac-local.sh || status=1

  echo "==> Hermetic local iOS device install behavior tests"
  ./test-install-ios-local.sh || status=1

  echo "==> Hermetic credential bridge install behavior tests"
  ./test-install-credential-bridge.sh || status=1

  echo "==> Hermetic universal2 Gradus runtime build and relocation tests"
  bash ./test-build-gradus-runtime.sh || status=1

  return "$status"
}

# The release-tooling pytest suites, one counting leg each.
leg_release_python() {
  LEG_RAN=1
  local status=0

  echo "==> Hermetic release-candidate ledger tests"
  assert_counting_leg "release-candidate" uv run pytest -q test_release_candidate.py || status=1

  echo "==> Hermetic release-candidate validation tests"
  assert_counting_leg "release-candidate-validation" uv run pytest -q test_release_candidate_validation.py || status=1

  echo "==> Hermetic App Store Connect client tests"
  assert_counting_leg "asc-api" uv run pytest -q test_asc_api.py || status=1

  # Transport for the App Store Connect REST build-uploads flow that replaced
  # altool. Hermetic: every test drives a fake transport, so no credential or
  # network access is required to run this leg.
  assert_counting_leg "build-upload" uv run pytest -q test_asc_build_upload.py || status=1

  echo "==> Hermetic release reconciliation tests"
  assert_counting_leg "release-reconcile" uv run pytest -q test_release_reconcile.py || status=1

  echo "==> Hermetic TestFlight assignment tests"
  assert_counting_leg "testflight-assignment" uv run pytest -q testflight-setup-tests.py || status=1

  echo "==> Hermetic candidate walkthrough tests"
  assert_counting_leg "candidate-walkthrough" uv run pytest -q test_walkthrough.py || status=1

  echo "==> Hermetic release bridge dispatch tests"
  assert_counting_leg "release-bridge" uv run pytest -q test_gradus_release_bridge.py || status=1

  return "$status"
}

# INV-11 declares `area:` over app/GradusKit/**, gradus/**, and tests/** with
# this script as its gate_test -- but the `xcodebuild test` invocations below
# cover none of those three. GradusKit is consumed as a SwiftPM package
# *dependency*, so `xcodebuild test -scheme ...` builds its library product and
# never its test targets; XcodeGen can't add them to a scheme's `test:` block
# either, since they aren't project targets. Result (found 2026-08-05): 47
# passing GradusKit tests -- the reconciliation core both apps import -- sat
# entirely outside the release gate, and the Python suite only ran via
# pre-push. Both run here now, ordered before the slow simulator work so the
# gate fails fast.
leg_graduskit() {
  LEG_RAN=1
  echo "==> swift test — GradusKit package (SwiftPM; not reachable via either app scheme)"
  run_gradus_kit_tests
}

leg_pytest() {
  LEG_RAN=1
  echo "==> pytest — Python producer suite (INV-1..INV-6, INV-8)"
  assert_counting_leg "pytest" bash -c 'cd .. && uv run pytest -q'
}

leg_mac_unit() {
  LEG_RAN=1
  ensure_xcode_env || return $?

  echo "==> xcodebuild test — GradusMac (platform=macOS)"
  # Tests execute local Debug products and do not produce a distributable artifact.
  # Keeping signing disabled here avoids provisioning/account state becoming a false test gate;
  # archive, export, and notarization scripts retain their normal signing paths.
  # INV-7 runs inside the hosted GradusMac test process. Stage exactly the source
  # tree it scans outside the checkout before launching that host, then pass the
  # staged root explicitly so the test never reads ~/Documents through #filePath.
  mkdir -p "$(dirname "$gradus_mac_inv7_source_root")"
  /usr/bin/ditto "$GATE_REPO_ROOT/app/GradusMac/." "$gradus_mac_inv7_source_root"
  staged_gradus_mac_file="$(find "$gradus_mac_inv7_source_root" -type f -print -quit)"
  if [[ ! -d "$gradus_mac_inv7_source_root" ]] ||
     [[ -z "$staged_gradus_mac_file" ]]; then
    echo "FAIL: could not stage non-empty GradusMac source for INV-7" >&2
    return 1
  fi
  mkdir -p "$(dirname "$gradus_mac_snapshot_root")"
  /usr/bin/ditto "$GATE_REPO_ROOT/app/GradusMacTests/__Snapshots__/." "$gradus_mac_snapshot_root"
  staged_gradus_mac_snapshot="$(find "$gradus_mac_snapshot_root" -type f -print -quit)"
  if [[ ! -d "$gradus_mac_snapshot_root" ]] ||
     [[ -z "$staged_gradus_mac_snapshot" ]]; then
    echo "FAIL: could not stage non-empty GradusMac snapshot baselines" >&2
    return 1
  fi
  gradus_mac_banked_fixture_source="$GATE_REPO_ROOT/tests/fixtures/banked-observation-v1.json"
  if [[ ! -s "$gradus_mac_banked_fixture_source" ]]; then
    echo "FAIL: GradusMac banked-observation test fixture is missing or empty" >&2
    return 1
  fi
  mkdir -p "$(dirname "$gradus_mac_banked_fixture_path")"
  /bin/cp "$gradus_mac_banked_fixture_source" "$gradus_mac_banked_fixture_path"
  if [[ ! -s "$gradus_mac_banked_fixture_path" ]]; then
    echo "FAIL: could not stage non-empty GradusMac banked-observation test fixture" >&2
    return 1
  fi
  assert_counting_leg "GradusMac" run_with_deadline "$GRADUS_MAC_TEST_TIMEOUT_SECONDS" "GradusMac unit tests" env \
    TZ="America/New_York" \
    TEST_RUNNER_TZ="America/New_York" \
    GRADUS_DISABLE_PIPELINE=1 \
    TEST_RUNNER_GRADUS_INV7_SOURCE_ROOT="$gradus_mac_inv7_source_root" \
    TEST_RUNNER_GRADUS_SNAPSHOT_ROOT="$gradus_mac_snapshot_root" \
    TEST_RUNNER_GRADUS_BANKED_FIXTURE_PATH="$gradus_mac_banked_fixture_path" \
    xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusMac \
    -destination 'platform=macOS,arch=arm64' \
    -only-testing:GradusMacTests \
    CODE_SIGNING_ALLOWED=NO
}

# Screen-seizing: host HID automation against the focused window.
leg_mac_ui() {
  LEG_RAN=1
  ensure_xcode_env || return $?
  echo "==> xcodebuild test — GradusMacUITests (platform=macOS; exact GradusMac product)"
  # This leg drives real HID automation against the host's focused window, so it
  # takes the same machine-wide lock the simulator UI legs take; without it a
  # concurrent Apple UI test in another project and this one fight over focus and
  # both fail. The lock is deliberately the OUTER wrapper: waiting for it is
  # unbounded, exactly as on the iOS UI legs, and must not be charged against the
  # deadline. Measured 2026-09-01 -- with the deadline outside instead, a
  # contending run in another repository held the lock past 600s and this leg
  # reported a spurious `exceeded 600s` failure without ever starting xcodebuild.
  # The lock execvp's in place, so `run_with_deadline` still runs as its own
  # process, still governs only xcodebuild, and its TERM still reaches it;
  # `export -f` is what carries the function across that exec -- and it has to
  # carry the helper `run_with_deadline` calls too, or the one leg most likely to
  # be killed by an external TERM (this is the leg that waits on the machine-wide
  # lock) would lose the explanation at exactly the moment it is needed.
  export -f run_with_deadline report_external_termination
  assert_counting_leg "GradusMacUI" \
    "$APPLE_UI_TEST_LOCK" --label "GradusMac UI tests" -- \
    bash -c 'run_with_deadline "$@"' gradus-mac-ui-leg \
    "$GRADUS_MAC_TEST_TIMEOUT_SECONDS" "GradusMac UI tests" env \
    GRADUS_DISABLE_PIPELINE=1 \
    TEST_RUNNER_GRADUS_MAC_UI_SCREENSHOTS=0 \
    xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusMac \
    -destination 'platform=macOS,arch=arm64' \
    -only-testing:GradusMacUITests
}

leg_mac_helpers() {
  LEG_RAN=1
  local status=0
  ensure_xcode_env || return $?

  echo "==> xcodebuild test — GradusCredentialBridge (platform=macOS)"
  # These structural tests must not open the checkout below ~/Documents from the
  # hosted XCTest process. Stage exactly the files and trees they inspect under
  # gate-owned DerivedData, preserving the app/repository layout they validate.
  mkdir -p "$gradus_bridge_source_root/GradusCredentialBridgeCore"
  /bin/cp "$GATE_REPO_ROOT/app/project.yml" "$gradus_bridge_source_root/project.yml"
  /bin/cp "$GATE_REPO_ROOT/app/GradusCredentialBridgeCore/Bridge.swift" \
    "$gradus_bridge_source_root/GradusCredentialBridgeCore/Bridge.swift"
  for source_directory in GradusMac GradusRefreshAgent packaging; do
    /usr/bin/ditto "$GATE_REPO_ROOT/app/$source_directory/." \
      "$gradus_bridge_source_root/$source_directory"
  done
  /usr/bin/ditto "$GATE_REPO_ROOT/gradus/." "$gradus_bridge_stage_root/gradus"

  staged_bridge_file="$(find "$gradus_bridge_stage_root" -type f -print -quit)"
  if [[ -z "$staged_bridge_file" ]] ||
     [[ ! -s "$gradus_bridge_source_root/project.yml" ]] ||
     [[ ! -s "$gradus_bridge_source_root/GradusCredentialBridgeCore/Bridge.swift" ]]; then
    echo "FAIL: could not stage non-empty GradusCredentialBridge structural-test inputs" >&2
    return 1
  fi
  for staged_directory in \
    "$gradus_bridge_source_root/GradusMac" \
    "$gradus_bridge_source_root/GradusRefreshAgent" \
    "$gradus_bridge_source_root/packaging" \
    "$gradus_bridge_stage_root/gradus"; do
    if [[ ! -d "$staged_directory" ]] ||
       [[ -z "$(find "$staged_directory" -type f -print -quit)" ]]; then
      echo "FAIL: staged GradusCredentialBridge input is empty: $staged_directory" >&2
      return 1
    fi
  done

  assert_counting_leg "GradusCredentialBridge" env \
    TEST_RUNNER_GRADUS_BRIDGE_SOURCE_ROOT="$gradus_bridge_source_root" \
    xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusCredentialBridge \
    -destination 'platform=macOS,arch=arm64' \
    -only-testing:GradusCredentialBridgeTests \
    CODE_SIGNING_ALLOWED=NO || status=1

  echo "==> xcodebuild test — GradusRefreshAgent (platform=macOS)"
  assert_counting_leg "GradusRefreshAgent" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusRefreshAgent \
    -destination 'platform=macOS,arch=arm64' \
    -only-testing:GradusRefreshAgentTests \
    CODE_SIGNING_ALLOWED=NO || status=1

  return "$status"
}

density_snapshot_skip_args=()
density_phone_only_args=()
density_pad_only_args=()
for selector in "${DENSITY_IMAGE_SNAPSHOT_TEST_SELECTORS[@]}"; do
  density_snapshot_skip_args+=("-skip-testing:$selector")
done
for selector in "${DENSITY_PHONE_SNAPSHOT_TEST_SELECTORS[@]}"; do
  density_phone_only_args+=("-only-testing:$selector")
done
for selector in "${DENSITY_PAD_SNAPSHOT_TEST_SELECTORS[@]}"; do
  density_pad_only_args+=("-only-testing:$selector")
done

leg_ios_unit() {
  LEG_RAN=1
  ensure_iphone_simulator || return $?
  echo "==> xcodebuild test — GradusiOS (iPhone 16 / iOS $SIM_OS_VERSION simulator)"
  assert_counting_leg "GradusiOS-iPhone" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusiOS \
    -destination "platform=iOS Simulator,id=$sim_udid" \
    -skip-testing:GradusiOSUITests \
    "${density_snapshot_skip_args[@]}" \
    CODE_SIGNING_ALLOWED=NO
}

leg_ios_snapshots() {
  LEG_RAN=1
  local status=0
  ensure_iphone_simulator || return $?
  ensure_ipad_simulator || return $?

  echo "==> xcodebuild test — GradusiOS phone density snapshots (iPhone 16 / iOS $SIM_OS_VERSION simulator)"
  assert_counting_leg "GradusiOS-DensityPhone" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusiOS \
    -destination "platform=iOS Simulator,id=$sim_udid" \
    "${density_phone_only_args[@]}" \
    CODE_SIGNING_ALLOWED=NO || status=1

  echo "==> xcodebuild test — GradusiOS pad density snapshots ($ipad_udid / iOS $SIM_OS_VERSION simulator)"
  assert_counting_leg "GradusiOS-DensityPad" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusiOS \
    -destination "platform=iOS Simulator,id=$ipad_udid" \
    "${density_pad_only_args[@]}" \
    CODE_SIGNING_ALLOWED=NO || status=1

  return "$status"
}

leg_widget() {
  LEG_RAN=1
  ensure_iphone_simulator || return $?
  echo "==> xcodebuild test — GradusWidget (iPhone 16 / iOS $SIM_OS_VERSION simulator)"
  assert_counting_leg "GradusWidget" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusWidget \
    -destination "platform=iOS Simulator,id=$sim_udid" \
    -only-testing:GradusWidgetTests \
    CODE_SIGNING_ALLOWED=NO
}

# GradusiOSUITests has its own named iPhone leg below. Keeping it out of the
# broad unit-test pass prevents Xcode from bootstrapping the same UI runner
# twice, while the dedicated leg still makes loss of UI coverage visible.

# `DensityLayoutXCUITests` runs on the iPhone destination below too, but only
# here does the adaptive grid resolve to multiple columns. The test carries no
# idiom skip, so removing this step would not make it go silently green -- it
# would just stop covering the multi-column geometry. Kept as a named,
# separate gate line so that loss is visible if anyone deletes it.
leg_ios_ipad_ui() {
  LEG_RAN=1
  ensure_ipad_simulator || return $?
  echo "==> xcodebuild test — GradusiOS UI tests ($ipad_udid / iOS $SIM_OS_VERSION simulator)"
  assert_counting_leg "GradusiOS-iPad" gate_ui_test_lock --label "GradusiOS UI tests ($ipad_udid)" \
    --simulator-udid "$ipad_udid" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusiOS \
    -destination "platform=iOS Simulator,id=$ipad_udid" \
    -only-testing:GradusiOSUITests \
    CODE_SIGNING_ALLOWED=NO
}

leg_ios_ui() {
  LEG_RAN=1
  ensure_iphone_simulator || return $?
  reset_simulator_ui_session_for_iphone || return $?
  echo "==> xcodebuild test — GradusiOSUITests target (iPhone 16 / iOS $SIM_OS_VERSION simulator)"
  assert_counting_leg "GradusiOSUI" gate_ui_test_lock --label "GradusiOSUITests" \
    --simulator-udid "$sim_udid" xcodebuild test \
    -collect-test-diagnostics never \
    -project Gradus.xcodeproj \
    -derivedDataPath "$derived_data_dir" \
    -scheme GradusiOS \
    -destination "platform=iOS Simulator,id=$sim_udid" \
    -only-testing:GradusiOSUITests \
    CODE_SIGNING_ALLOWED=NO
}

# ---- Attempt log and result file ----------------------------------------------

# Give this attempt its own log (templates/attempt_log.sh) so a retry, a
# restart or a second run never overwrites another attempt's output.
gate_open_attempt_log() {
  local root="${GRADUS_TEST_GATE_DIAGNOSTIC_ROOT:-$GATE_REPO_ROOT/.release-state/evidence/test-gate}"
  # shellcheck source=/dev/null
  source "$GATE_CENTRAL_ROOT/release_tools/templates/attempt_log.sh" || return 1
  mkdir -p "$root" && chmod 700 "$root" || return 1
  # Attempt logs are kept, pass or fail; only month-old ones are pruned.
  find "$root" -type f -name 'local-gate-output.attempt-*.log' -mtime +30 -delete 2>/dev/null || true
  GATE_ATTEMPT_LOG="$(attempt_log_open "$root" local-gate-output)" || return 1
  chmod 600 "$GATE_ATTEMPT_LOG" || return 1
}

# Tell release_local_gate.py how the attempt went: the failed legs, the
# attempt log (repository-relative, as a diagnostic's detailPath must be) and
# the digest of the receipts bound into the candidate.
gate_write_result() {
  local result_file="${GRADUS_GATE_RESULT_FILE:-}" failed_list="" log_path=""
  [[ -n "$result_file" ]] || return 0
  if [[ "${#GATE_FAILED_LEGS[@]}" -gt 0 ]]; then
    failed_list="$(IFS=,; printf '%s' "${GATE_FAILED_LEGS[*]}")"
  fi
  case "${GATE_ATTEMPT_LOG:-}" in
    "$GATE_REPO_ROOT"/*) log_path="${GATE_ATTEMPT_LOG#"$GATE_REPO_ROOT"/}" ;;
  esac
  {
    printf 'failed=%s\n' "$failed_list"
    printf 'log=%s\n' "$log_path"
    printf 'receipts=%s\n' "$GATE_RESULT_RECEIPTS"
  } >"$result_file"
}

# ---- Gate --------------------------------------------------------------------

gate_main() {
  local diagnostics_sdk_manifest macos_version phone_context
  diagnostics_sdk_manifest="$(diagnostics_sdk_manifest_path "$GATE_REPO_ROOT/app/GradusKit")"
  preflight_diagnostics_sdk_manifest "$diagnostics_sdk_manifest" || return $?

  sweep_stale_test_gate_transcripts
  sweep_stale_gate_derived_data

  cd "$GATE_SCRIPT_DIR" || return 1

  validate_counting_leg_declarations || return $?
  validate_density_image_snapshot_selectors || return $?

  PINNED_XCODE_VERSION="$(cat .xcode-version)"
  PINNED_MACOS_VERSION_PATH="$GATE_SCRIPT_DIR/.macos-version"
  # In the milestone gate three legs take this lock: GradusMacUI takes it
  # exclusively, and each simulator UI leg takes only its own simulator's lane,
  # so other projects' simulators can run alongside. Headless and release modes
  # omit all three and never touch it. The two simulator legs take it through simctl_gate_lib.sh's
  # `gate_ui_test_lock`, which also deletes the XCTestDevices clones xcodebuild
  # creates for them; GradusMacUI calls the binary directly because a macOS UI
  # test runs on the host and produces no simulator clone for that wrapper to
  # reap. `flock` is per open-file-description, so a *nested* acquisition is not
  # re-entrant: running this gate underneath an outer `apple-ui-test-lock` hold
  # makes each of those legs wait forever on a lock its own ancestor owns. Run
  # the gate bare -- `GRADUS_STATIC_BASE=<git-commit> caffeinate -disu bash app/test-gate.sh` -- and let the legs
  # take the lock themselves.
  APPLE_UI_TEST_LOCK="${APPLE_UI_TEST_LOCK:-$HOME/.agent/bin/apple-ui-test-lock}"
  GRADUS_MAC_TEST_TIMEOUT_SECONDS="${GRADUS_MAC_TEST_TIMEOUT_SECONDS:-600}"
  if ! [[ "$GRADUS_MAC_TEST_TIMEOUT_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
    echo "FAIL: GRADUS_MAC_TEST_TIMEOUT_SECONDS must be a positive integer" >&2
    return 2
  fi

  # This gate's own EXIT trap only handles state it owns directly (the
  # CrashReporter dialog override and DerivedData). It is set BEFORE sourcing
  # the shared simctl gate lib below, on purpose: the lib's
  # own EXIT-trap installation composes onto whatever trap already exists at
  # source time (see simctl_gate_lib.sh's header) rather than clobbering it, so
  # simulator create/delete lifecycle is entirely the shared lib's
  # responsibility from here on -- this gate no longer tracks whether a device
  # pre-existed, because gate_sim_create always makes a fresh disposable one.
  # Declared empty (and bound before any leg) so the trap always has a variable
  # to rm -rf even if the run fails first -- `rm -rf ""` is a safe no-op, never
  # `rm -rf` of cwd.
  derived_data_dir=""

  trap '
    restore_crash_reporter_dialog
    gate_unregister_bundles
    rm -rf "$derived_data_dir"
  ' EXIT

  # shellcheck source=/dev/null
  source "$GATE_CENTRAL_ROOT/release_tools/templates/simctl_gate_lib.sh"
  # shellcheck source=/dev/null
  source "$GATE_CENTRAL_ROOT/release_tools/templates/gate_receipts.sh"

  RELEASE_TOOLS_PYTHON="$(gate_release_python)" || {
    echo "FAIL: no Python >= 3.11 is available for release_tools; set GRADUS_RELEASE_PYTHON" >&2
    return 1
  }
  export RELEASE_TOOLS_PYTHON
  gate_legs_init "$GATE_CENTRAL_ROOT" "$GATE_REPO_ROOT/.release/release-adapter.json" "$(gate_legs_mode)" || return $?

  macos_version="$(sw_vers -productVersion)" || return 1
  phone_context=(--context "macos=$macos_version" --context "runtime=$SIM_RUNTIME_ID" --context "device=${SIM_DEVICETYPE_ID##*.}")

  echo "==> Gradus test gate mode: $GATE_MODE"
  if ! gate_mode_runs_ui_legs; then
    echo "    $GATE_MODE mode omits screen-seizing UI legs: ${HEADLESS_SKIPPED_LEG_NAMES[*]}"
    echo "    Expected counting legs: $(expected_counting_leg_count) of $EXPECTED_COUNTING_LEG_COUNT"
  fi

  if [[ "$GATE_MODE" != "ui-verify" ]]; then
    # Fail closed on drift before any test, simulator, or other disruptive gate
    # work -- and keep going, so the report lists this with every other failure.
    gate_step static-checks run_changed_swift_static_checks

    run_leg hermetic-shell 0 -- leg_hermetic_shell
    run_leg release-python 8 -- leg_release_python
    run_leg graduskit 1 -- leg_graduskit
    run_leg pytest 1 -- leg_pytest
    run_leg mac-unit 1 --context "macos=$macos_version" -- leg_mac_unit
  fi
  run_leg mac-ui 1 --context "macos=$macos_version" -- leg_mac_ui
  if [[ "$GATE_MODE" != "ui-verify" ]]; then
    run_leg mac-helpers 2 --context "macos=$macos_version" -- leg_mac_helpers
    run_leg ios-unit 1 "${phone_context[@]}" -- leg_ios_unit
    run_leg ios-snapshots 2 "${phone_context[@]}" --context "padDevice=${IPAD_DEVICETYPE_ID##*.}" -- leg_ios_snapshots
    run_leg widget 1 "${phone_context[@]}" -- leg_widget
  fi
  run_leg ios-ipad-ui 1 "${phone_context[@]}" --context "padDevice=${IPAD_DEVICETYPE_ID##*.}" -- leg_ios_ipad_ui
  run_leg ios-ui 1 "${phone_context[@]}" -- leg_ios_ui

  if [[ "${#GATE_FAILED_LEGS[@]}" -eq 0 ]]; then
    assert_counting_legs_complete || GATE_FAILED_LEGS+=("counting-legs")
  fi

  if [[ "${#GATE_FAILED_LEGS[@]}" -eq 0 && "$GATE_MODE" == "release" ]]; then
    gate_legs_finish "$GATE_CANDIDATE_ID" || GATE_FAILED_LEGS+=("leg-receipts")
    GATE_RESULT_RECEIPTS="${GATE_LEG_RECEIPTS_SHA256:-}"
  else
    gate_legs_finish "" || true
  fi
  gate_write_result

  if [[ "${#GATE_FAILED_LEGS[@]}" -gt 0 ]]; then
    echo "FAIL: ${#GATE_FAILED_LEGS[@]} gate leg(s) failed: ${GATE_FAILED_LEGS[*]}" >&2
    return 1
  fi
  echo "==> test-gate.sh: all destinations green"
}

gate_usage() {
  echo "Usage: GRADUS_STATIC_BASE=<git-commit> bash test-gate.sh [--headless | --release <candidate-id> | --ui-verify]"
  echo "  (no mode option runs the full milestone gate, including the host HID"
  echo "   and simulator XCUITest UI journeys)"
  echo "  --headless          routine gate: skip only GradusMacUI, GradusiOS-iPad, GradusiOSUI"
  echo "  --release <id>      candidate-bound headless gate; binds the leg receipts it used to <id>"
  echo "  --ui-verify         run only the three screen-seizing legs (app/verify-release-ui)"
}

gate_entry() {
  set -euo pipefail
  local status=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --help)
        gate_usage
        return 0
        ;;
      --headless)
        GATE_MODE="headless"
        ;;
      --release)
        if [[ "$#" -lt 2 || ! "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
          echo "FAIL: --release requires a candidate id" >&2
          return 2
        fi
        GATE_MODE="release"
        GATE_CANDIDATE_ID="$2"
        shift
        ;;
      --ui-verify)
        GATE_MODE="ui-verify"
        ;;
      *)
        echo "FAIL: unknown test-gate option '$1'" >&2
        return 2
        ;;
    esac
    shift
  done

  GATE_CENTRAL_ROOT="$GATE_REPO_ROOT/../apple_developer"
  gate_open_attempt_log || {
    echo "FAIL: could not open an attempt log for this gate run" >&2
    return 1
  }
  echo "==> Gate attempt log: $GATE_ATTEMPT_LOG" >&2

  # The pipeline streams the gate's output live while keeping this attempt's
  # own copy. macOS Bash 3.2 skips EXIT traps set inside a function piped
  # directly; an explicit `( gate_main )` subshell runs its EXIT trap cleanup
  # once before tee closes the log.
  ( gate_main ) 2>&1 | tee -a "$GATE_ATTEMPT_LOG" || status="${PIPESTATUS[0]}"
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  gate_entry "$@"
fi
