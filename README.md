# Gradus

Gradus shows how much AI coding allowance is left across Codex, Claude,
Antigravity (`agy`), Copilot, Mistral (Vibe and Vibe Code), and OpenCode Go.
It collects usage from each provider's own API using credentials already on
your Mac, keeps a credential-free snapshot on disk, and shows that same
snapshot in four places:

- the terminal dashboard,
- the macOS menu-bar app,
- an iPhone/iPad dashboard,
- the iPhone/iPad Home Screen widget.

![Now tab: one card per provider with bars, reset times and pace](docs/screenshots/dashboard.png)

![History tab: every usage window on a shared seven-day timeline](docs/screenshots/history.png)

(Both images use made-up data.)

## How It Works

One bundled agent collects usage. The macOS app `Gradus.app` in `/Applications`
contains a `GradusRefreshAgent` background agent, a `GradusCredentialBridge.app`
helper, and a frozen Python producer (`GradusRuntime.app`). The agent runs every
two minutes and calls the producer with `--refresh-snapshot`. The producer
probes every provider concurrently and atomically writes the credential-free
snapshot to `~/Library/Application Support/Gradus/Installed/snapshot-v2.json`.

The terminal dashboard, Mac menu-bar app, iPhone/iPad app, and widget read that
result. They do not each probe providers:

- **Terminal**: reads the snapshot and watches it for changes. It shows every
  provider; there is no provider filter or polling-interval option.
- **Mac menu-bar app**: reads the installed snapshot and publishes provider
  records to the `GradusZone` zone of your private CloudKit database, so the
  phone can read them off-machine. It also sends usage-warning notifications.
- **iPhone/iPad app**: reads the CloudKit records, keeps an on-device cache,
  and can receive silent pushes or opportunistic background refreshes.
- **Widget**: reads an atomic, credential-free projection from the app group
  `group.com.zerodelta.gradus` (`widget-snapshot.json`). It performs no
  network, CloudKit, notification, or credential work.

The explicit `--refresh-snapshot` command is the only snapshot producer. The
bundled agent invokes it in the normal installed setup; you can also run it by
hand. The terminal's `r` key asks for one refresh, and the terminal or `--once`
runs one refresh if no snapshot exists yet. `--json` and historical queries are
strictly read-only.

### Providers and credentials

Gradus reads existing sessions and tokens without asking for passwords:

| Provider | Sign-in / credential source | Dashboard rows |
| --- | --- | --- |
| Codex | `~/.codex/auth.json` created by `codex login` | `5h`, `1w` |
| Claude | Claude Code's OAuth token in the macOS Keychain (`Claude Code-credentials`), created by `claude auth login` | `5h`, `1w`, optional `Fab` |
| Antigravity (`agy`) | `agy` OAuth token in the macOS Keychain (service `gemini`, account `antigravity`), with read-only fallback to `~/.gemini/antigravity-cli/antigravity-oauth-token` | `5h`, `1w`, optional Claude+GPT rows `cg5`, `cg1w` |
| Copilot | `gh auth login` credentials | `mo` |
| Mistral / Vibe | Safari session for `console.mistral.ai`, read by `GradusCredentialBridge.app` into the private cache; shown as one Mistral card with `API` and `Vibe` rows | `API`, `Vibe` |
| OpenCode Go | Active OpenCode v2 Console OAuth connection from `~/.local/share/opencode/opencode.db`, read-only; falls back to macOS Keychain item `OpenCode Go`, account `default` only when no active OAuth connection exists | `5h`, `1w`, `mo` |

The provider registry, window specs, and canonical provider names live in
`gradus/providers/` and `gradus/snapshot.py`. Mistral's two allowances are kept
as separate `Vibe` and `Vibe Code` entries in the snapshot so a router can veto
on each independently; the terminal and apps merge them into one `Mistral`
card with two rows. Antigravity's Claude+GPT pool is published as the separate
`Antigravity (Claude)` schema-v2 entry and projected into `cg5`/`cg1w` rows by
the terminal.

Keychain-backed providers only read fixed macOS Keychain generic-password items
read-only, with no refresh, no write-back, and no browser cookie. The
credential bridge is the only component that reads Safari's cookie store; it
deletes left-over older browser cache files (`opencode_go_cookies.json` and
`cursor_token.json`) rather than reading them. Automated tests stub `security`
and never touch a live Keychain item. **Live signed-Keychain validation is a
separate human-executed gate**, documented in
[`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md#live-signed-keychain-validation-gate-human-executed);
it sits deliberately outside `app/test-gate.sh`.

## Requirements

- macOS for the menu-bar app, credential bridge, and installed agent.
- Python 3.14+ for the terminal and producer.
- [`rich`](https://pypi.org/project/rich/) and `certifi`, managed by `uv` or
  `pip` from `pyproject.toml`.
- A terminal with ANSI color support.
- Sign in to the providers you want to monitor:
  - `codex login` for Codex.
  - `claude auth login` for Claude.
  - `agy` sign-in for Antigravity. The first Keychain read may ask for access;
    choose "Always Allow" so background refreshes stay silent.
  - `gh auth login` for Copilot.
  - A Safari session at `https://console.mistral.ai` for Mistral.
  - An OpenCode v2 Console connection for OpenCode Go.
- For the Swift apps and Mac tests, check out the sibling `apple_developer`
  repository beside this repository (for example
  `~/Developer/Projects/apple_developer` beside `~/Developer/Projects/gradus`).
  `app/GradusKit/Package.swift` depends on the sibling `apple_developer`
  diagnostics Swift package, and `app/test-gate.sh` preflights that package
  before running app tests.

## Run

```bash
python3 -m gradus
./monitor
```

`./monitor` is a small wrapper that uses the repository virtual environment
and defaults `GRADUS_RUNTIME_MODE` to `installed`; set
`GRADUS_RUNTIME_MODE=source` to run it against checkout-local state. With
`python3 -m gradus`, source mode is the default and installed mode is selected
by `GRADUS_RUNTIME_MODE=installed`. The bundled agent always runs installed
mode.

### Options

```bash
python3 -m gradus --once
python3 -m gradus --json
python3 -m gradus --refresh-snapshot
python3 -m gradus --verify-refresh-health --duration 360
python3 -m gradus --tls-trust-report
python3 -m gradus --history-at 2026-08-04T12:00:00Z
python3 -m gradus --history-at 2026-08-04T12:00:00Z \
  --history-provider Antigravity --history-max-gap 900
python3 -m gradus --authorize-banked-access
python3 -m gradus --debug
```

| Option | What it does |
| --- | --- |
| no option | Opens the live terminal dashboard. Reads the canonical snapshot; `r` runs one producer refresh. |
| `--once` | Prints one dashboard frame and exits. Uses the canonical snapshot; if none exists, runs one producer refresh first. |
| `--json` | Prints the canonical credential-free snapshot as JSON. Read-only and machine-safe: no probes, browser, subprocess, token refresh, cache writes, or notifications. Providers are reported `ok: false` when the snapshot is older than five minutes or a usage cycle has ended. |
| `--refresh-snapshot` | Runs one credential-aware refresh: probes providers, writes schema-v1 and schema-v2 snapshots, appends history, and updates the optional banked-observation sidecar. Single-flight; exits `0` on success (including when another refresh is already running), `1` on failure. |
| `--verify-refresh-health` | Read-only health check that waits for three fresh, advancing samples over the stale threshold. Defaults: `--duration 360`, `--health-interval 120`. Exits `0` when healthy, `1` otherwise. |
| `--tls-trust-report` | Prints a credential-free JSON description of the TLS trust store used by provider probes and exits without contacting a provider. |
| `--history-at AWARE-ISO` | Repeatable historical query; prints compact JSON evidence for the nearest prior record. Read-only and no provider initialization. |
| `--history-provider NAME` | Repeatable with `--history-at`; limits the result to named providers. |
| `--history-max-gap SECONDS` | With `--history-at`; marks a match `verified: false` when farther than this gap. |
| `--authorize-banked-access` | Attended action to allow access to the local banked-observation Keychain key and clear a retry backoff. Run from Terminal when macOS prompts for access. |
| `--debug` | Lowers the Python log file level to DEBUG. Provider response bodies are never logged. |

There is no config file or provider filter: every reader shows all providers
and follows the bundled agent's two-minute cadence.

### Dashboard keys

In the terminal, the **Now** tab is the default view:

| Key | Action |
| --- | --- |
| `s` | Cycle provider sort: Name A-Z, Most urgent, Reset soonest. The choice is saved in `tui-settings.json`. |
| `r` | Run one producer refresh now. |
| `t` | Toggle the read-only History tab. |
| `q` | Quit. |
| `1`–`9` | When a provider has an auth error, open its sign-in fix (iTerm shell for CLI tools, browser for web sign-ins). |

In the **History** tab:

| Key | Action |
| --- | --- |
| `t` | Return to Now. |
| `q` | Quit. |
| `↑` / `↓` or `k` / `j` | Choose a provider/window row. |
| `←` / `→` or `h` / `l` | Move the time cursor. |
| `n` | Return the cursor to the latest reading. |
| `z` | Cycle zoom: 7 days, 24 hours, 3 days. |
| `r` | Run one producer refresh now. |

The last History window and zoom are saved in the same `tui-settings.json`.
History reports missing, empty, and corrupt journals explicitly.

### Dashboard display

Each provider renders in its own bordered card, with shared columns:
`window | percent | bar | reset | pace`.

- Percentages truncate, never round: `47.8` shows as `47%`; below 10% one
  decimal is kept so a live window is not displayed as 0%. The same rule is
  implemented in Python and `GradusKit` and pinned by a shared truth table in
  [`TESTING.md`](TESTING.md#cross-language-rules-shared-truth-tables).
- Reset times normalize to one local format: same-day resets as `HH:MM` and
  future resets as `Mon DD HH:MM`.
- Exhausted providers always appear last in the same columns at every width,
  with `0.0%`, an empty bar, their reset time, and `empty` (or `blocked` for a
  blocked capacity pool).
- A provider warns when the shared signal ramp classifies any window as orange
  or red: depleted, pace more than 10 points behind, or a window with no reset
  timestamp below 40% remaining. A red `!` follows the provider name. Warning
  notifications come from the Mac menu-bar app (once per warning episode,
  remembered across relaunch and reboot, with a "Usage warnings" toggle).
- Cached readings during a transient failure show an `offline Xm` badge; a
  provider with no values shows its error inside the card. Errors wrap when
  narrow, and the bar column is dropped on narrow terminals before columns are
  truncated.

### JSON output

`--json` prints the canonical, credential-free snapshot. The `data` block is
projected through the `SAFE_DATA_KEYS` allowlist, so account email, tokens,
cookies, and other identity fields never appear. Normalized display strings are
added under `display`. Example:

```json
{
  "updated_at": "2026-03-14T08:22:30-04:00",
  "providers": [
    {
      "name": "Codex",
      "ok": true,
      "source": "snapshot",
      "data": {
        "five_hour_reset": "Resets 13:16",
        "weekly_reset": "Resets on Mar 18, 9:00AM"
      },
      "display": {
        "five_hour_reset_display": "1:16 PM",
        "weekly_reset_display": "Mar 18 9:00 AM"
      },
      "error": null
    }
  ]
}
```

Antigravity's Claude+GPT fields and the terminal-only reconstructed `cg5`/`cg1w`
keys are excluded from `--json`; the canonical `Antigravity (Claude)` entry is
present in the snapshot. A provider is reported `ok: false` when the snapshot
is stale (five minutes or older) or its usage cycle has ended.

## Snapshot files

There are two runtime modes, selected only by `GRADUS_RUNTIME_MODE`:

- **Source mode** (`GRADUS_RUNTIME_MODE=source`, the default for
  `python3 -m gradus`): state lives in the checkout under `.state/`, private
  cache under `.cache/`, logs under `.logs/`.
- **Installed mode** (`GRADUS_RUNTIME_MODE=installed`, the default for
  `./monitor` and always used by the bundled agent): public state lives in
  `~/Library/Application Support/Gradus/Installed/`, private cache in
  `~/Library/Application Support/Gradus/Private/.cache/`, logs in
  `~/Library/Logs/Gradus/`.

The two public roots never alias. There is no shared or fallback snapshot path
between them.

| Path | What it is |
| --- | --- |
| `.state/snapshot-v2.json` or `~/Library/Application Support/Gradus/Installed/snapshot-v2.json` | Canonical schema-v2 snapshot read by the terminal, Mac app, `--json`, and history. Credential-free, atomically replaced. |
| `.state/snapshot.json` or `~/Library/Application Support/Gradus/Installed/snapshot.json` | Schema-v1 snapshot kept for consumers of the v1 shape. Credential-free. |
| `.state/history/YYYY-MM-DD.jsonl` or `~/Library/Application Support/Gradus/Installed/history/YYYY-MM-DD.jsonl` | Credential-free capacity journal, one UTC date partition per day. |
| `.state/.refresh-snapshot.lock` or `~/Library/Application Support/Gradus/Installed/.refresh-snapshot.lock` | Single-flight producer lock (installed agent also holds `.refresh-agent.lock` beside it). |
| `~/Library/Application Support/Gradus/Installed/agent-status.json` | Credential-free progress written by `GradusRefreshAgent`; read by Mac Settings and the menu state. |
| `banked-observation-v1.json` | Optional 0600 sidecar with the bounded Codex banked-reset count, random generation, and timestamps. |
| `tui-settings.json` | Saved terminal sort choice and History window/zoom. |
| `.cache/vibe_cookies.json` or `~/Library/Application Support/Gradus/Private/.cache/vibe_cookies.json` | Private Vibe cookie cache written by `GradusCredentialBridge.app` at 0600 in a 0700 directory. Never in the public state root. |
| `.logs/gradus.log` or `~/Library/Logs/Gradus/gradus.log` | Python/CLI log, rotating at 1 MB with two backups. |
| `~/Library/Logs/Gradus/GradusMac.log` | Mac app warning/error mirror, rotating at 512 KB with two backups. |
| `~/Library/Logs/homelab/gradus/device-crashes.log` | Device crash collector output (0600). |

### Schema v2

```json
{
  "schema_version": 2,
  "updated_at": "<tz-aware ISO 8601>",
  "providers": [
    {
      "name": "Codex",
      "ok": true,
      "error": null,
      "windows": [
        {
          "id": "five_hour",
          "percent_left": 74,
          "reset_iso": "2026-07-05T18:30:00+00:00",
          "window_hours": 5,
          "pace_delta": 0.12
        }
      ],
      "data": { "...allowlisted usage/reset fields only..." }
    }
  ]
}
```

All seven primary canonical providers are always present in canonical order
(Codex, Claude, Antigravity, Copilot, OpenCode Go, Vibe, Vibe Code). Schema v2
adds the synthetic `Antigravity (Claude)` entry immediately after Antigravity,
for eight entries. `percent_left` is always remaining (0-100); `pace_delta` is
a signed fraction where positive means ahead of the expected pace, finite and
unclamped. Missing or disabled providers appear as `ok: false` with
`"provider not enabled"`.

`.state/snapshot-v2.json` or the installed path is consumed by
hermes-publisher's GradusCollector and review-plugin; consumers reject
unsupported `schema_version`. Incompatible changes to the top-level payload,
provider-entry fields, or `windows[]` require a schema bump and coordinated
consumer updates.

## History files and retention

Each successful `--refresh-snapshot` cycle appends the committed schema-v2
payload to the history directory (`history/YYYY-MM-DD.jsonl` under the active
public state root) after a read-back confirms schema v2 committed. The record
envelope carries `history_schema_version`, the unchanged snapshot, safe
provenance, and probe/capacity observation metadata. It never stores
credentials, raw upstream bodies, account identifiers, or debug text.

- The directory is mode `0700`; partition files and `.history.lock` are mode
  `0600`.
- Appends are line-oriented and durable (`O_APPEND` + fsync). Duplicate or
  backward timestamps are rejected; a torn final line is repaired on the next
  append.
- History is best effort. A history failure is logged but never rolls back or
  marks a committed snapshot uncommitted.
- **Retention is seven days by UTC date partition.** On append, whole partitions
  dated earlier than the seven-day cutoff are removed; the cutoff day's file is
  kept whole. There is no background history-pruning process.
- Historical queries and the terminal History tab are read-only. They report
  missing, empty, or corrupt history explicitly.

`--history-at` returns compact JSON with `history_status`, the nearest prior
observation, distance, each provider's `capacity_state` (`observed`, `carried`,
`failed`, `not_enabled`, or `invalid`), probe outcome, synthetic status, and
safe provenance. `verified` is `false` when there is no prior record, the gap
exceeds `--history-max-gap`, history is corrupt, or a provider is absent.
`executor_auth_verified` is always `false`: this reports observed capacity
history, not proof that an executor can authenticate or serve a model.

### Logging

Python logs go to `.logs/gradus.log` in source mode and
`~/Library/Logs/Gradus/gradus.log` in installed mode, rotating at 1 MB with two
backups. WARNING and above are always recorded; `--debug` adds DEBUG. Set
`GRADUS_LOG_PATH` to redirect the Python log file (the test suite sets it so
tests cannot rotate production evidence). Provider response bodies are never
dumped, including on probe failure.

The Mac app writes to the unified log under subsystem `com.zerodelta.gradus`
and mirrors WARNING and above to `~/Library/Logs/Gradus/GradusMac.log`.
`defaults write com.zerodelta.gradus GradusDebugLogging -bool YES` or
`GRADUS_DEBUG_LOGGING` lowers that floor to DEBUG; `GRADUS_MAC_LOG_DIR` points
the mirror at a different directory (it names a directory, unlike
`GRADUS_LOG_PATH`, which names a file).

## Installing locally

### Mac app

`Gradus.app` is built and installed locally with a Developer ID Application
identity. The installer rebuilds the frozen Python runtime, regenerates the
Xcode project from `project.yml`, archives, exports, signs from the leaves
inward, audits the bundle, stages the new app beside the old one, and swaps it
into `/Applications` only after verification.

Prerequisites: Xcode, `xcodegen`, a Developer ID Application signing identity,
and the sibling `apple_developer` checkout described under
[Requirements](#requirements).

```bash
cd app
./test-install-mac-local.sh          # hermetic; Xcode/system tools faked
./install-mac-local.sh --dry-run     # archive, export, sign, audit; touch nothing
./install-mac-local.sh               # rebuild runtime and install
./install-mac-local.sh --skip-build  # reuse the existing export
```

The export is staged in a `gradus-mac-export` directory under `$TMPDIR`
(override with `GRADUS_EXPORT_ROOT`) so signing never runs inside a
file-provider-managed checkout. `INSTALL_DIR` and `BUILD_DIR` override the
install directory and archive directory. The installer writes a bundle manifest
named `gradus-mac-bundle-manifest.json` under the app build directory.

After installing:

1. Open **Gradus → Settings** and turn on **Monitor in Background**. This
   registers the nested `GradusRefreshAgent` through `SMAppService`; if macOS
   holds it, the panel offers **Open Login Items Settings**.
2. When a Safari-backed provider (Vibe) first needs a credential, Settings
   shows *Full Disk Access is denied* with **Reveal Gradus App** and **Open Full
   Disk Access Settings**. Grant Full Disk Access once to the outer
   `/Applications/Gradus.app`; macOS attributes its nested helpers to that app.
   Do not grant it to the repository Python, virtual environment, or helper
   binaries.

The agent holds `~/Library/Application Support/Gradus/Installed/.refresh-agent.lock`,
runs the credential bridge and frozen producer under bounded deadlines, writes
credential-free progress to `agent-status.json` in the installed state
directory, and restores the prior complete snapshots if the producer fails or
is cancelled. The bridge is
optional: a denied, missing, malformed, timed-out, or failed bridge is reported
as a degraded state, and the producer still runs with whatever caches remain.
Settings shows one of ten states, and only `running` claims the data is current.

The app signed with the Developer ID identity also carries the CloudKit
entitlements it needs to publish to `iCloud.com.zerodelta.gradus`. Debug Mac
builds do not read the snapshot or contact CloudKit unless launched with
`GRADUS_ENABLE_PIPELINE=1`; the test gate sets `GRADUS_DISABLE_PIPELINE=1` for
hermetic tests.

### iPhone / iPad / widget

```bash
cd app
./test-install-ios-local.sh                    # hermetic; tools faked
./install-ios-local.sh --list                  # connected devices
./install-ios-local.sh --device <id> --dry-run # build and verify; touch no device
./install-ios-local.sh --device <id>           # build, install, launch
./install-ios-local.sh --device <id> --no-launch
```

`install-ios-local.sh` regenerates the Xcode project from `project.yml` and
verifies the signed app's CloudKit environment is `Production` and that the
embedded widget does not inherit CloudKit. Automatic signing needs an Apple ID
in Xcode's accounts. Before installing, it collects the previous build's crash
reports; a failure there prints a warning and never blocks the install.
The collector, `app/device_crashes.py`, can also be run by hand:

```bash
python3 app/device_crashes.py collect [--device <id>]
python3 app/device_crashes.py since-install --device <id>
python3 app/device_crashes.py mark-install --device <id>
```

Device names, identifiers, serials, and user paths are never written to the
crash log or terminal output.

## Development

```bash
uv run pytest
uv run ruff check gradus/ tests/
uv run ruff format --check gradus/ tests/
```

The Swift apps and package require the sibling `apple_developer` checkout, so
run them beside it:

```bash
swift test --package-path app/GradusKit
bash app/test-gate.sh --headless   # routine pre-push gate
bash app/test-gate.sh              # full milestone gate, including UI journeys
GRADUS_STATIC_BASE=<base-commit> bash app/test-gate.sh
```

`app/test-gate.sh` has twelve counted legs: SwiftPM (`GradusKit`), pytest,
`GradusMac`, `GradusMacUI`, `GradusCredentialBridge`, `GradusRefreshAgent`,
`GradusiOS` iPhone unit tests, phone and pad density image snapshots,
`GradusWidget`, and iPhone/iPad UI journeys. `--headless` omits exactly the
three screen-seizing UI legs (`GradusMacUI`, `GradusiOS-iPad`, `GradusiOSUI`);
the milestone gate runs all twelve. Pre-push uses the headless gate through
`scripts/pre-push-full-gate.sh`.

Pre-commit hooks run lint, format, dead-code, SwiftLint, SwiftFormat, and
ShellCheck checks; the full testing matrix and policy live in
[`TESTING.md`](TESTING.md). Install the hooks once after cloning:

```bash
uv run pre-commit install
```

Useful focused Mac snapshot check:

```bash
bash app/test-mac-snapshots.sh
```

### Project layout

- `gradus/` - Python terminal app and producer:
  - `gradus/__main__.py` - CLI entry, producer, terminal loop
  - `gradus/paths.py` - source and installed runtime paths
  - `gradus/snapshot.py` - snapshot normalization and atomic persistence
  - `gradus/history.py` - credential-free history journal
  - `gradus/history_view.py` - terminal History tab
  - `gradus/now_view.py` and `gradus/ui.py` - terminal rendering and JSON output
  - `gradus/providers/` - provider probes and registry
  - `gradus/tui_keys.py` - terminal key decoding
  - `gradus/banked_observation.py`, `gradus/banked_keychain.py` - banked reset
    sidecar and its Keychain helper
  - `gradus/tls.py` - TLS trust store for provider probes
- `monitor` - convenience wrapper for the terminal app
- `app/` - Swift apps and local build/install tooling:
  - `app/GradusMac/` - menu-bar app (`Gradus.app`)
  - `app/GradusiOS/` - iPhone/iPad app
  - `app/GradusWidget/` - widget extension
  - `app/GradusKit/` - shared Swift package
  - `app/GradusRefreshAgent/` - bundled background agent
  - `app/GradusCredentialBridge/` and `app/GradusCredentialBridgeCore/` -
    Safari cookie bridge
  - `app/GradusMacTests/`, `app/GradusiOSTests/`, `app/GradusWidgetTests/`,
    `app/GradusKit/Tests/` - Swift test targets
  - `app/project.yml` - XcodeGen project source
  - `app/install-mac-local.sh`, `app/test-install-mac-local.sh` - local Mac
    install and its hermetic suite
  - `app/install-ios-local.sh`, `app/test-install-ios-local.sh` - local iOS
    install and its hermetic suite
  - `app/test-gate.sh`, `app/test-gate-selfcheck.sh` - local validation gate
    and its self-check
  - `app/sign-mac-bundle.sh`, `app/verify-mac-bundle.sh` - inside-out signing
    and structural audit
  - `app/build-gradus-runtime.sh`, `app/test-build-gradus-runtime.sh` - frozen
    Python runtime build and relocation checks
  - `app/device_crashes.py` - device crash report collector
  - `app/design-system/zero-delta/` - canonical Zero Delta design system
- `scripts/` - pre-push gate wrapper (`scripts/pre-push-full-gate.sh`),
  simulator cleanup, and static-tool version check
- `tests/` - Python tests
- `docs/` - screenshots, design mocks, and walkthrough notes
- [`TESTING.md`](TESTING.md), [`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md),
  [`VERSIONING.md`](VERSIONING.md), [`INVARIANTS.md`](INVARIANTS.md) - testing,
  release, versioning, and invariant contracts
- `CHANGELOG.md` - user-facing release notes
- `ledger.yaml` - invariant gate status and resolution notes

## Limitations

- Provider APIs are private or semi-private and can change without notice; a
  provider error stays inside its card until the provider probe is updated.
- Reset windows are shown only when the provider's structured response exposes
  them.
- The terminal History tab and retained partitions keep seven days of history
  by UTC date; older data is not recovered.
- Mobile delivery depends on Mac refresh and CloudKit sync, and iOS may delay
  or skip background wakes. The phone shows the age of the newest Mac
  publication and marks stale data accordingly.
- Physical-device, signed-Keychain, and live CloudKit checks are separate
  human-executed gates; see [`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md).
