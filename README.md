# gradus

The 2026-08-10 reliability/accessibility/parity reconciliation is recorded in
the dated Gradus plan under the local `.plans/gradus/` workspace; its live
queue mapping and explicit future exclusions remain in `TASKS.md`.

The latest confirmed internal TestFlight build is **1.10.3 (35)**, delivered
from source revision `357ca34`. Xcode Cloud is retired for Gradus delivery;
future candidates use the source-bound local release gate before archive,
signing, and upload. App Store submission remains
separately gated; the publication roadmap is in `RELEASE_CHECKLIST.md`, and the
live queue is in `TASKS.md`.

The release owner must review a dated, candidate-current walkthrough before the
TestFlight trigger. `python3 -m release_candidate.walkthrough` binds that
review to the exact source revision, project/artifact digests, version/build,
and route manifest, including onboarding, reachable controls, role/permission
variants, disabled/recovery states, and system-owned sheets. This handoff is
TestFlight-only; App Store submission remains a separate human-gated step.

Gradus has three surfaces over the same usage data: a terminal monitor, a
macOS menu-bar publisher, and an iPhone/iPad consumer. The iOS/iPadOS app
includes a clearly labelled, local-only `Explore Sample` flow so a clean
install is useful without a Mac or pre-existing CloudKit data. Entry is
available from the empty state; the sample dashboard and its sample Settings
variant expose reset and exit controls. Sample entry waits for
live lifecycle work to quiesce, suppresses remote pushes and notifications,
and resumes live mode explicitly after exit.

The terminal surface monitors local `codex`, `claude`, `agy`, `copilot`,
`vibe`, and `opencode go` usage.

Probes provider APIs directly using locally authenticated credentials — no PTY, no CLI scraping. Each provider uses its own HTTP or internal API path, so probes are fast and reliable.

![Warmup screen](docs/screenshots/warmup.png)

![Live dashboard](docs/screenshots/dashboard.png)

## Features

- Monitors Codex usage via the OpenAI usage API
- Monitors Claude usage through Claude Code's OAuth token and Anthropic's structured `https://api.anthropic.com/api/oauth/usage` endpoint — no PTY, terminal scraping, Safari cookies, or status-line cache
- Monitors Antigravity (`agy`) usage via the daily Cloud Code `retrieveUserQuotaSummary` API with the CLI product/version request identity — the same grouped quota `agy`'s own Models & Quota panel shows. Google selects the CLI Gemini pool by this identity; a generic identity can omit Gemini, while the production host can report a different balance. Authenticates read-only with `agy`'s OAuth token from the macOS Keychain (service `gemini`, account `antigravity`); the monitor never refreshes or rewrites that token, so it can't disturb `agy`'s own auth.
- Monitors Copilot usage via the GitHub REST API (using `gh` CLI credentials)
- Monitors Mistral usage as two entries via the Mistral billing APIs: "Vibe Code" (the included Vibe Code allowance, window `billing_cycle`) and "Vibe" (the included API allowance, window `api_billing`, read from the admin console `billing.budget` route with the same Safari session). Switchyard routes on each entry's own minimum, so the snapshot file keeps two entries; the TUI (`ui.merge_mistral_snapshots`) and the Apple apps (`GradusKit.MistralMerge`, applied on decode) show them as one "Mistral" entry with "API" and "Vibe" rows
- Monitors OpenCode Go usage using the active OpenCode v2 Console OAuth connection, with the legacy API-key endpoint retained for older setups (5h/1w/monthly quota), without Safari
- Refreshes every 120 seconds by default
- Shows Codex and Claude session-window usage, reset times, and pace indicators. Codex windows are slotted by the API's declared window span, not by position. The Codex 5-hour limit row is hidden entirely when the upstream API omits it (as OpenAI has done since 2026-07) and reappears automatically once the API reports it again.
- Shows Antigravity Gemini-group 5-hour and 1-week quota remaining, reset times, and pace indicators (matching `agy`'s Models & Quota panel), plus Claude+GPT (`cg5`, `cg1w`) rows whenever the canonical v2 snapshot contains valid tracked values. Rows render independently, including at exactly 100%; missing or malformed sibling rows are omitted. The TUI hydrates these rows from the internal `Antigravity (Claude)` synthetic entry at read time.
- Shows Copilot monthly remaining (`mo`), reset, and billing-cycle pace
- Shows Vibe monthly remaining (`mo`), reset, and billing-cycle pace
- Shows OpenCode Go 5h/1w/monthly remaining quota, reset times, and pace indicators
- Shows errors inside the provider's card, wrapping when narrow
- Retains cached usage data during transient network errors with an `offline Xm` badge inside the provider's card; shows a `stale` message after 5 minutes of continuous failure
- Supports live keyboard shortcuts (`s` cycle provider sorting, `r` refresh now, `t` toggle the read-only History tab, `q` quit, and numbered sign-in fixes), shown in the footer
- Numbered sign-in shortcuts open a normal iTerm shell so shell configuration is loaded and login errors remain visible.
- The history tab reads only the credential-free v2 journal and plots one provider/window at a time with actual remaining capacity, the canonical pace guide, and bounded `[1-9]` provider, `[/]` window, and `[j/k]` point controls. It reports missing, empty, and corrupt history explicitly; `--once` remains the bars-only reader.
- Supports `.gradus.json` (legacy `.ai_monitor.json` also read as a fallback) for provider selection and interval configuration
- Marks warning providers with a red `!` after the name. macOS warning notifications come from the GradusMac menu-bar app, not the TUI: one per warning episode, persisted across relaunch and reboot, with a "Usage warnings" Settings toggle
- Renders every provider in its own bordered card with columns shared across providers
- Places exhausted providers last in the same columns (`0.0%`, empty bar, reset, `empty`) at every width
- Canonicalizes reset displays to one local format across provider-specific strings
- Exposes `--json` output for scripting and automation, including normalized reset display fields

## Requirements

- Python 3.14+
- Codex: `~/.codex/auth.json` present (created by `codex login`). If the Codex row shows a persistent "session expired" error and the `[1]` re-auth shortcut doesn't unstick it, the server-side session has been revoked (the `codex login` refresh path re-mints a token bound to the same revoked session). Run `codex logout && codex login` for a clean OAuth flow.
- Claude: Claude Code authenticated with `claude auth login`; Gradus reads the OAuth access token read-only from the macOS Keychain (service `Claude Code-credentials`) and sends it only to Anthropic's usage endpoint. On a stale access token with a verified future refresh expiry, the credential-aware producer makes at most one bounded (30 s) call to Claude Code itself: `claude -p --model haiku --tools "" --no-session-persistence --strict-mcp-config --disable-slash-commands --settings '{"disableAllHooks":true}' --output-format json 'Reply with exactly OK.'`, run from a temporary directory. Claude Code refreshes and writes back its own grant as a side effect. Only a JSON result with `type: "result"`, boolean `is_error: false`, and `result` equal to `OK`, followed by a fresh Keychain expiry, permits a usage request; any other outcome logs one fixed reason class (`not_found`, `spawn_error`, `timeout`, `nonzero_exit`, `bad_envelope`, `keychain_reload_failed`, `still_stale`) at WARNING. Busy, failed, timed-out, or unchanged recovery retains the explicit stale state and cached reading. Consumer paths never launch Claude Code, and Gradus never mints, writes, or logs a token, handles credential material or promises automatic login. Absent or malformed refresh metadata, or no valid cached reading, reports a no-values unavailable state. The canonical provider remains `ok: false` in all of these cases so routers fail closed. Run `claude auth login` only when the refresh grant is known to have expired.
- Antigravity (`agy`): signed in via `agy` (stores its OAuth token in the macOS Keychain). The monitor reads it read-only; the first read may prompt for Keychain access — choose "Always Allow" so background refreshes stay silent. The token expires ~hourly and only `agy` refreshes it, so when the token lapses the monitor **nudges `agy` to refresh its own token** by running `agy models` (a non-interactive, quota-free authenticated command) and re-reads the Keychain — the row self-heals without manual action. If that nudge can't recover (e.g. `agy` isn't installed on `PATH`, or `agy`'s own refresh token is dead), the row falls back to an auth error; run `agy` to re-authenticate. The nudge is available only to the credential-aware producer, never to reader commands (INV-2).
- Copilot: `gh` CLI authenticated (`gh auth login` or OAuth token present)
- Mistral console session authenticated (the macOS credential bridge reads Safari cookies)
- OpenCode Go: the active Console OAuth connection in OpenCode v2 is read from `~/.local/share/opencode/opencode.db` in SQLite read-only mode. Gradus reloads the selected credential on each producer cycle and sends its access token and selected workspace only to the fixed official Console status endpoint. It never reads browser cookies, refreshes tokens, or writes OpenCode credentials. OpenCode owns token refresh; an expired access token reports unavailable until OpenCode refreshes it.
  When no active OAuth connection exists, the legacy API-key path reads Keychain service `OpenCode Go`, account `default`. OAuth rejection or an unreadable database never switches silently to that key. A Cloudflare block or permission failure is reported separately from rejected credentials. Both quota paths expose rolling, weekly, and monthly windows; Zen credit balance remains unavailable.
- `rich>=15.0` (installed automatically via `pip install` or `uv sync`)
- A terminal that supports ANSI color

## Run

```bash
python3 -m gradus
./monitor
```

Useful options:

```bash
python3 -m gradus --once
python3 -m gradus --interval 30
python3 -m gradus --interval 60
python3 -m gradus --json
python3 -m gradus --debug
python3 -m gradus --providers Claude,Codex,Copilot,Antigravity
python3 -m gradus --refresh-snapshot
python3 -m gradus --verify-refresh-health --duration 360
python3 -m gradus --tls-trust-report
python3 -m gradus --history-at 2026-08-04T12:00:00Z
python3 -m gradus --history-at 2026-08-04T12:00:00Z --history-provider Antigravity --history-max-gap 900
./monitor --once
```

`--tls-trust-report` prints a credential-free JSON description of the trust store
provider probes verify against and never contacts a provider. Every provider HTTPS
call goes through `gradus.tls.default_ssl_context()`, which is the interpreter's
default verifying context plus the pinned `certifi` bundle packaged with Gradus. That
matters for the frozen `GradusRuntime.app`: its python.org OpenSSL is compiled with an
`OPENSSLDIR` that exists only where python.org's installer ran, so without the bundle
the interpreter's own store is empty and every probe fails with
`CERTIFICATE_VERIFY_FAILED` (2026-09-06). The report's `interpreter_ca_certificates`
shows that unaided count; `ca_certificates` is what probes actually use.

`--debug` reports sanitized provider status and exception types. Provider response bodies are never dumped, including on probe failure. Reader commands (`--json`, `--once`, and the TUI) do not probe providers.

The raw payload is **not** written into the router-facing `.state/snapshot-v2.json`: the snapshot's `error` field carries only a bounded provider message. Sanitized `debug_detail` goes to **stderr** under `--debug`, never into the JSON document. `gradus --json --debug > out.json` leaves `out.json` parseable while safe detail lands on your terminal.

The explicit `--refresh-snapshot` producer can observe Codex's bounded banked manual-reset count from its existing usage GET. After the v2 snapshot is read back and its history entry is appended, it writes a separate 0600 `banked-observation-v1.json` beside v2. This sidecar contains only schema version, count, random generation UUID, snapshot timestamp, and Codex observation timestamp. Missing, invalid, failed, or cadence-carried observations emit no new sidecar; a consumer must treat the current banked state as Unavailable while any prior valid count remains only a last observation. The private identity cache holds a keyed digest and generation; its HMAC key is generated in the macOS file Keychain under distinct source and installed service items. A two-second isolated helper disables system interaction for background reads. Denied/locked access uses a typed retry backoff and does not fail ordinary usage. `--authorize-banked-access` is an explicit attended repair action that may show a macOS access prompt. A personal credential without an account ID uses the usage user ID alone, so two such accounts reporting the same user ID cannot be distinguished. Signed-runtime Keychain access still needs physical acceptance.

Mac and iPhone/iPad Settings offer separate, initially off switches for new banked resets and usage refills. Each installation silently establishes its own first-observation baseline, then schedules local notifications only after an opted-in kind crosses a fresh observed edge and system permission allows it. Codex banked counts come from the Mac sidecar; Codex and Claude reported usage windows can signal refills. Claude banked-credit arrival remains Unavailable. An absent current Codex count stays Unavailable even when a labeled last observed count exists. Mobile delivery depends on Mac refresh and CloudKit sync and may wait until Gradus opens. The v14 local checkpoint has fixture, simulator, snapshot, and walkthrough evidence: [iPhone/iPad reset-alert states](docs/walkthroughs/2026-09-24-gradus-ios-reset-alerts.md) and [Mac Settings states](docs/walkthroughs/2026-09-23-gradus-mac-reset-alerts.md). The canonical local gate passed; see the [v14 verification record](verifications/2026-09-25-gradus-v14-phase4-verification.md). Signed Keychain access, live APNs/CloudKit delivery, installed runtime, physical-device acceptance, and release acceptance remain separate gates.

The stderr channel is wired on the non-interactive reader paths (`--json` and `--once`) and the producer path (`--refresh-snapshot`). The live TUI reports through `.logs/gradus.log` while Rich owns the alt screen.

Error strings published to the devices are classified by exception **type**, not message content (`providers/_base._safe_probe_error`): a `TimeoutError` becomes `"provider probe timed out"` and a `ConnectionError` becomes `"provider probe network error"`, both of which the transient classifier recognizes so the last-known-good reading is served instead of a failure card. Exception text itself is never published, because a provider exception can embed subprocess output or a signed URL.

### Logs

Runtime logs go to `.logs/gradus.log` (gitignored, rotating at 1 MB with two backups), anchored to the package directory rather than the working directory — `local.gradus-snapshot` runs from launchd with a cwd gradus does not control. WARNING and above are always recorded; `--debug` adds DEBUG. Set `GRADUS_LOG_PATH` to redirect; the test suite sets it (see `tests/conftest.py`) so pytest's own warnings cannot rotate real production evidence out of the log.

**GradusMac logs elsewhere, on purpose.** The Mac app writes to the unified log under subsystem `com.zerodelta.gradus` and mirrors WARNING and above to `~/Library/Logs/Gradus/GradusMac.log` (rotating at 512 KB, two backups); `defaults write com.zerodelta.gradus GradusDebugLogging -bool YES`, or the `GRADUS_DEBUG_LOGGING` environment variable, lowers that floor to DEBUG. It does **not** use the repo's `.logs/`, which is the convention everywhere else in this project. The app ships from `/Applications` while the repo sits under `~/Documents`, so a repo-relative log would make a released build request a Documents TCC grant on first launch — the same consent prompt that has stalled the Mac test gate — in order to write into one developer's working copy. `~/Library/Logs/` is the platform's answer for a non-sandboxed app and needs no grant. Decided 2026-08-06; please don't "restore" the convention here.

`GRADUS_MAC_LOG_DIR` redirects it — a **directory**, deliberately not the Python side's `GRADUS_LOG_PATH`, which names a **file**; honoring one variable for both shapes would send the Mac app's rotation set into a path its owner meant as a single file. The Mac suite redirects itself without needing the variable: the test bundle is hosted inside a real GradusMac process, so `GradusLogFile.shared` in a test *is* the shipping app's sink, the same trap `PublisherViewModel` injects `UserDefaults` to avoid. The first run after the file sink landed appended ten fabricated `save failed for B: CKError 26` lines to the real log — the file `RELEASE_CHECKLIST.md` step 3 tells a reviewer to read as proof a release published cleanly. Detection is at runtime rather than in the scheme because XcodeGen regenerates the schemes.

Optional config file (`.gradus.json` in your current working directory; legacy `.ai_monitor.json` also read as a fallback):

```json
{
  "providers": ["Claude", "Codex", "Copilot", "Antigravity", "OpenCode Go", "Vibe", "Vibe Code"],
  "interval": 120
}
```

## How It Works

1. On startup, initialize one HTTP provider per enabled service.
2. Probe each provider's API endpoint using local credentials (OAuth tokens, cookie jars, etc.).
3. Parse the structured JSON response to extract usage percentages and reset timestamps.
4. Re-render the dashboard on the chosen refresh interval and evaluate normalized pace/depletion warnings.

## Output

The TUI draws one bordered card per provider with the name in the border and shared columns
inside: `window | percent | bar | reset | pace`. The bar consumes all spare columns and is
dropped below 69 columns; below 44 columns the reset column is dropped too, while full pace
wording stays intact. In a short window the cards first share edges, then become a plain list,
and a yellow line names any provider that still does not fit. Border colour follows state: the
provider's accent, yellow for cached data, red for errors and exhausted providers. Generic
providers keep their key/value lines, and errors, credits and cached/offline/retrying badges
sit inside the card.

The header shows how old the displayed data is, or `refresh failed` after a failed `r`.

Percentages **truncate, never round**, and every surface — TUI, Mac, iOS, iPad —
uses the same rule. Truncation is the correct direction for a remaining budget:
rounding up would claim headroom that does not exist, so `47.8` reads as `47%`
rather than `48%`. Below 10% the value keeps one decimal, which is correctness
rather than decoration — a window is only "exhausted" at or under 0.5%, so
whole-number truncation would print a live window at 0.7% as `0%`. The rule is
implemented twice (`_percent_str` in Python, `GradusKit.percentText` in Swift)
and pinned by a truth table both test suites read; see TESTING.md.

Exhausted providers always appear
last in the same columns, at every width, with `0.0%`, an empty bar, their reset time in red,
and `empty` (or `blocked` for a capacity-left window inside a blocked pool) in the pace column.

Codex and Claude rows show:

- `5h`: remaining usage for the current 5-hour window, reset time, pace indicator
- `1w`: remaining usage for the current 1-week window, weekly reset time, pace indicator

Codex and Claude omit the `5h` row when the API doesn't report that window and show it again when a value returns, including 0%. Their `1w` row remains visible.

Antigravity rows show (Gemini model group — the pool `agy` consumes):

- `5h`: remaining quota for the current 5-hour window, reset time, pace indicator
- `1w`: remaining quota for the current 1-week window, weekly reset time, pace indicator

The TUI hydrates the C+G rows from the canonical schema-v2 `Antigravity (Claude)` synthetic entry at read time; it does not add that internal entry as a second provider. Each valid tracked percentage produces its `cg5` (5-hour) or `cg1w` (1-week) row, including an exact 100% value. Missing or malformed sibling rows are omitted. C+G rows participate in the same red `!` warning marker and one-shot notification warning membership as other rendered windows.

Either recognized group may be absent from the quota response. The endpoint has been observed returning only the third-party `3p-*` group; in that case the Gemini `5h`/`1w` rows stay unknown (`n/a`) rather than defaulting to 0% or 100%, and the returned C+G values are still tracked. A malformed or missing sibling group never discards the other pool's valid data. A response whose groups match neither `gemini-*` nor `3p-*` bucket IDs (including an empty `groups` list) fails closed as a probe error instead of reporting invented capacity.

Copilot / Vibe rows show:

- `mo`: monthly remaining percentage, billing-cycle reset, pace indicator

Reset displays are normalized before rendering:

- Same-day resets render as `HH:MM` (24h)
- Future resets render as `Mon DD HH:MM`
- Relative vendor text like `Resets in 2h 14m` is converted to the same absolute local display

## JSON Output

`--json` prints the canonical, credential-free snapshot and is **machine-safe**: it performs no provider probes, browser launch, token refresh, cache writes, or warning notifications. The `data` block is projected through the same `SAFE_DATA_KEYS` allowlist as the persisted snapshot (no `account_email` or other PII), and normalized reset display fields are added under `display`. Antigravity's Claude+GPT fields and windows, and the TUI-only reconstructed C+G keys, are deliberately excluded from `--json`; Gemini output remains unchanged. Router-facing `--json` therefore exposes only the canonical safe provider entries, while the TUI may reconstruct internal display fields from those synthetic entries without changing the persisted or router schema. `--json` reports a provider `ok: false` when the snapshot is older than 5 minutes or its usage cycle has ended.

Example:

```json
{
  "updated_at": "2026-03-14T08:22:30",
  "providers": [
    {
      "name": "Codex",
      "ok": true,
      "source": "api",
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

## Router-facing snapshot

A sibling process or router can read `.state/snapshot-v2.json` (schema v2) instantly — no probing, no browser, no credential I/O. The canonical file is credential-free and gitignored (deliberately not `.cache/`, which holds auth cookies/tokens that a consuming router must never read).

There are two canonical public roots, one per runtime mode, and they never alias
(INV-1). Source mode writes `.state/snapshot-v2.json` in the checkout. Installed
mode — everything inside `Gradus.app` — writes
`~/Library/Application Support/Gradus/Installed/snapshot-v2.json`, and that is the
single path the Mac app, the frozen runtime, and `--json` all resolve to, so opening
the menu never requires access to this Documents-backed checkout.

Source mode *additionally* mirrors the same allowlisted payload to
`~/Library/Application Support/Gradus/snapshot-v2.json`. That legacy mirror is not a
router input and is not read by the installed app: it exists only so a rollback to the
retired launchd job has a writable path for one release. Installed mode writes no
mirror. Reading it from the installed pipeline would let a stale snapshot from a dead
producer present as fresh data, so there is deliberately no fallback to it (INV-7).

The explicit credential-aware `--refresh-snapshot` command is the only snapshot
producer, whether it is invoked by the bundled `GradusRefreshAgent` (installed mode,
the normal path) or by the legacy launchd job (source mode, retained for rollback).
The TUI, `--once`, and `--json` read and render the committed snapshot; they never
probe providers or write it.

**Read-only guarantee.** Consumer surfaces never open a browser, spawn a subprocess, refresh a token, evict a cookie cache, or send notifications. The producer writes canonical v2 atomically. History journaling is a separate best-effort output: it is attempted only after a read-back confirms that schema v2 committed, and a history failure never rolls back a valid snapshot.

**Producer coverage.** The credential-aware producer probes every
consumer-visible provider on each cycle, concurrently, and commits one coherent
snapshot. Refresh progress names each safe start/complete state. Claude probes are additionally
limited to one attempt per ten minutes, with a one-hour backoff after HTTP 429;
a 429 retains bounded windows but remains `ok: false` for fail-closed routing.
The synthesized legacy-owner unavailable marker does not count as a probe attempt, so Claude can be probed on the next tick after that owner becomes inactive.
Snapshot writers use a per-file lock and reject an older payload.

Claude cooldown cycles preserve the prior observation and its original probe
timestamp exactly. A response containing no usable usage buckets is transient,
not a successful empty reading, so it cannot erase valid displayed windows.

**Background refresh (normal path).** Everything the unattended refresh needs ships
inside one Developer-ID-signed bundle, `/Applications/Gradus.app`:

| Nested item | What it is |
| --- | --- |
| `Contents/Helpers/GradusRefreshAgent` | the `SMAppService` agent that supervises one refresh cycle |
| `Contents/Helpers/GradusCredentialBridge.app` | the only code that reads Safari's cookie store |
| `Contents/Helpers/GradusRuntime.app` | the frozen universal2 Python producer (no host Python, no venv) |

Setup is three steps and no shell script:

1. Install the app (`cd app && ./install-mac-local.sh`, or open a distributed build).
2. Open **Gradus → Settings** and turn on **Monitor in Background**. That registers the
   nested agent through `SMAppService`; if macOS holds it, the same panel says so and
   offers **Open Login Items Settings**.
3. When a Safari-backed provider first needs a credential, Settings shows
   *Full Disk Access is denied* with **Reveal Gradus App** followed by **Open Full
   Disk Access Settings**. Grant FDA to the revealed `/Applications/Gradus.app` once.
   macOS attributes the bundled refresh agent and nested bridge to that outer signed app;
   adding the nested helper produces a grant the installed refresh path does not consume (INV-6).

The agent holds its own `~/Library/Application Support/Gradus/Installed/.refresh-agent.lock`
while it runs the bridge and then the frozen producer, each under its own bounded deadline,
and writes credential-free progress to `Installed/agent-status.json` before every subprocess
wait. A denied, missing, malformed, timed-out, or failed bridge is a *degraded success*, not a
failure: the producer still runs against whatever caches remain. The bridge reports which of
those it was through its exit status alone (0 success, 1 failed, 64 usage, 65 denied, 66 missing,
67 malformed), and the agent records that word as `bridge` in `agent-status.json`. A `denied`
bridge is what makes Settings say *Full Disk Access is denied*; without it, a Vibe cache the
bridge never wrote reads as "no session", which is a sign-in problem only when the bridge
succeeded. Producer failure or cancellation restores the prior complete snapshots (INV-8).
Settings renders exactly one of ten states, and only `running` is allowed to claim the data is
current. Its buttons are real actions only: a state Gradus can merely explain (a provider
sign-in, a missing tool, a bridge that will retry) gets the explanation and no button, and the
menu offers *Fix in Settings…* only when such a button exists.

**Legacy launchd job (rollback only, one release).** The `launchd/` templates and
`app/install-credential-bridge.sh` still work and are still tested, but they are no longer the
setup path — they exist so a machine can go back to the previous shape for one release. They
install a standalone `~/Applications/GradusCredentialBridge.app` plus a
`~/Library/LaunchAgents/local.gradus-snapshot.plist` job that invokes the checkout's
`--refresh-snapshot` every ~120 s, writing source-mode state.

- Wrapper: `~/.launchd/scripts/gradus_snapshot.sh`
- Plist: `~/Library/LaunchAgents/local.gradus-snapshot.plist` (StartInterval 120, RunAtLoad, Background)
- Logs: `~/Library/Logs/homelab/gradus-snapshot/`
- Install: `./app/install-credential-bridge.sh`, approve `~/Applications/GradusCredentialBridge.app`
  for Full Disk Access, then `./launchd/install.sh`. It renders both files, idempotently reloads
  the job, and visibly verifies refresh health for six minutes before reporting success.
- Uninstall: `./launchd/install.sh uninstall`.
- After installing or changing the wrapper or plist, run
  `gradus --verify-refresh-health --duration 360` and require a successful result before
  relying on unattended refresh.

The two modes never share a canonical writer and their single-flight locks are deliberately
independent, because serializing the migration requires *verified* legacy quiescence rather than
an inferred one (INV-8).

**Cutover status: installed-only cutover and lifecycle-persistence acceptance complete.** On
2026-09-15, both named consumers produced fresh installed-path, opaque-digest receipts; the
legacy job was observed idle with no producer process and then retired through its exact
uninstall script. Its plist and wrapper are absent. The installed agent then produced three
advancing snapshots and Claude was healthy on the third; the terminal alias also uses installed
mode. After an attended reboot, the installed agent restarted without manual action, Claude became
healthy within five minutes, two normal refresh intervals advanced, and both consumers renewed
matching receipts. The lifecycle gate is complete.

`LegacyRuntimeMigrator` remains the guarded rollback-capable implementation: it refuses until
consumer receipts and legacy quiescence pass, captures the prior job state, and restores it on a
failed agent handoff. It has no filesystem-removal dependency, so no path through that migrator,
including rollback, deletes a legacy plist, wrapper, or snapshot mirror.

**Publisher watchdog (legacy path only; retired with the old wrapper).** launchd supervised the producer; nothing supervises
the macOS CloudKit publisher, which is an ordinary GUI app. When it exits, the snapshot goes on
refreshing while iOS silently freezes on the last publication — that failure ran for fourteen
hours on 2026-08-30. Each successful legacy refresh cycle therefore ends with one bounded
`gradus --publisher-watchdog` check: if the snapshot is fresh, publish evidence is more than
five minutes behind, and no process is running the publisher's exact executable path, it
relaunches `/Applications/Gradus.app` by absolute path. (Until 2026-09-06 it targeted the
pre-rename `GradusMac.app`, which kept a stale 1.10.0 publisher alive beside the installed one
and let iOS show whichever CloudKit record won the race; the installer's quit step now stops
both process names.) A publisher that *is* running but not publishing is a
wedged app or a CloudKit outage, so that case is logged and left alone; repeated relaunches
inside an hour are throttled and reported as a crash loop rather than retried forever. The check
prints only when it has something to say. `--publisher-watchdog` is opt-in and passed only by the
launchd wrapper, so no test, hermetic run, or interactive session can launch an app; set
`GRADUS_DISABLE_PUBLISHER_WATCHDOG=1` to suppress it entirely. It is absent from the installed
agent path.

**Credential bridge.** Neither the agent nor the launchd job reads Safari directly.
`GradusCredentialBridge.app` is the single-purpose, Developer-ID-signed, separately identified
app that reads Safari's cookie jar and atomically refreshes the local caches for the remaining
browser-backed providers at mode `0600` inside a `0700` cache directory; Python only consumes
those caches. Claude, and the legacy OpenCode Go API-key path are Keychain-backed and have no Safari path at
all. For the normal bundled path, grant Full Disk Access only to the outer `Gradus.app`, which
macOS treats as the responsible TCC identity for its agent and nested bridge. Do not grant it to
the repository Python, its virtual environment, the launchd wrapper, or the agent executable.
The standalone legacy bridge retains its own separate grant when that rollback path is used.

Because macOS can invalidate an app-only TCC approval when the installed bundle is replaced,
finish bridge code changes and their automated tests before installing; install and approve the
final bundle once rather than reinstalling during intermediate validation. The bridge may exit
successfully after reading Safari without finding a recognized session, so a missing browser
cache is reported as `credential_bridge cache=missing provider=...` rather than treated as proof
of authentication; a healthy refresh exit alone proves only that the snapshot refresh completed.
`./app/install-credential-bridge.sh --dry-run` builds, signs, and verifies the standalone legacy
bridge without changing `~/Applications`.

**Schema** (`schema_version: 2`):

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
      "data": { "...PII-scrubbed usage/reset fields only..." }
    }
  ]
}
```

All 8 canonical providers are always present (Codex, Claude, Antigravity, Copilot, OpenCode Go, Vibe, Vibe Code); a not-enabled or filtered provider appears as `ok: false, error: "provider not enabled"`. `percent_left` is always remaining (0–100). `pace_delta` is a signed fraction — positive means healthy (remaining capacity ahead of expected consumption rate), unclamped.

`.state/snapshot-v2.json` is consumed by hermes-publisher's GradusCollector as well as review-plugin; consumers reject unsupported schema_version. Incompatible changes to top-level payload, provider-entry fields, or windows[] require a schema bump and coordinated compatibility updates in both consumer projects. Schema v2 includes the synthetic `Antigravity (Claude)` entry so the shared third-party pool is visible to consumers. `--json` is a reader presentation of the canonical snapshot and does not select or persist a router schema.

## Credential-free capacity history

Each successful `--refresh-snapshot` run may append the committed schema-v2 payload to `.state/history/YYYY-MM-DD.jsonl`. The history envelope has its own `history_schema_version`, the unchanged snapshot, safe provider provenance, and separate probe/capacity observation metadata. It never stores credentials, raw upstream bodies, account identifiers, or debug text. The directory is mode `0700`; partitions and the lock file are mode `0600`.

History is retained for seven days using the observation timestamp, written with a private lock and atomic partition replacement. Appends reject duplicate or backward timestamps; an incomplete final JSONL line is recoverable on the next append. History is best effort and never makes a committed snapshot appear uncommitted. The stored provenance identifies the Antigravity Gemini direct pool, the shared `3p-*` Claude/GPT pool with its `Sonnet target only` downstream policy, and the host-observed OpenCode Go route. These descriptors document capacity origin; they do not prove executor credentials, model liveness, or downstream routing success.

Historical queries are read-only and initialize no providers, credentials, logging, subprocesses, or network calls:

```bash
python3 -m gradus --history-at 2026-08-04T12:00:00Z
python3 -m gradus --history-at 2026-08-04T12:00:00Z \
  --history-at 2026-08-04T13:00:00-04:00 \
  --history-provider Antigravity --history-max-gap 900
```

The compact JSON result reports `history_status`, the nearest prior observation, its distance, each provider's `capacity_state` (`observed`, `carried`, `failed`, `not_enabled`, or `invalid`), probe outcome, synthetic status, and safe provenance. A result is marked `verified: false` when there is no prior record, the requested gap exceeds `--history-max-gap`, the history is corrupt, or the provider is absent. `executor_auth_verified` is always `false`: this feature reports observed capacity history, not proof that an executor can authenticate or serve a requested model. Times before history was introduced are therefore unverified rather than inferred.

## Notes

- Antigravity probing reads `agy`'s OAuth token from the Keychain item first and, when that item is absent or expired, read-only from `~/.gemini/antigravity-cli/antigravity-oauth-token` (a regular file owned by the user with no group or other mode bits; ACLs are not inspected), then POSTs an empty body to `retrieveUserQuotaSummary` (the endpoint rejects a non-empty body with HTTP 400 and the default `Python-urllib` User-Agent with HTTP 403; the provider sets an explicit User-Agent). A fresh token from either store is used as is. Only when neither store holds a fresh token does it nudge `agy` to refresh its own token via `agy models`, then re-read both stores; only if that fails does it surface the "run `agy`" re-authenticate message. A missing token shows "run `agy` to sign in" and runs no nudge. The monitor never uses or transmits `agy`'s client secret or refresh token, and keeps only the access token and its expiry from the token file — `agy` refreshes its own token via its own OAuth client — so the read-only-toward-`agy`'s-stored-credentials guarantee holds. The probe targets the production `cloudcode-pa.googleapis.com` host, not the `daily-cloudcode-pa.googleapis.com` host, because the daily host answers the same request with only the third-party `3p-*` pool and would leave the Gemini group unreported.
- Claude's interactive provider reads Claude Code's `claudeAiOauth.accessToken` from the macOS Keychain item `Claude Code-credentials` without persisting or logging credential material, then calls Anthropic's structured `/api/oauth/usage` endpoint. The credential-aware producer may make one bounded direct `claude -p` refresh call (see the setup notes above) only for a stale access token with verified future refresh expiry; it accepts only Claude Code's exact `OK` result envelope and a subsequent fresh Keychain expiry. Busy, failed, timed-out, or unchanged recovery retains `Claude Code credential is stale; showing cached values`; no consumer path launches Claude Code and this is not automatic login. It maps `five_hour`, `seven_day`, and `seven_day_opus` utilization and reset fields into remaining-capacity windows. It also reads the Fable weekly allowance from the `limits` entry with `kind: "weekly_scoped"` and `scope.model.display_name` "Fable" (`percent` is percent used) into `fable_percent_left`/`fable_reset`; the dashboard shows it as a `Fab` row only when reported, and it is display-only: not a router window, so an exhausted Fable allowance never vetoes or depletes Claude. Headless paths report `auth required: no cached credentials`; an expired refresh grant reports `Claude Code session expired: run \`claude auth login\``. Unknown refresh expiry produces `Claude Code refresh metadata unavailable; provider not queried`, and no valid prior produces `Claude Code usage unavailable; no cached values`. Neither no-values state carries an observation. Each outcome remains `ok: false`, so routers fail closed.
- The live TUI checks the canonical snapshot every second; it does not probe automatically. Rows append valid supplemental provider credits without turning them into quota windows or alert inputs.
- Live rendering uses the `rich` library's `Live` display with alt-screen mode, eliminating scrollback buffer growth.
- In live mode, press `q` to quit, `r` to trigger an immediate refresh, `s` to cycle Most urgent, Reset soonest, and Name A-Z, `t` to toggle the read-only History tab, or a numbered key to run a sign-in fix. The sort choice is local to this TUI and persists in `.state/tui-settings.json`, along with the last History window and zoom.
- The macOS credential bridge reads Safari's binary cookie store only for Vibe. OpenCode Go reads its API key from a fixed macOS Keychain item. Claude usage is not part of this bridge: it uses Claude Code's Keychain OAuth token directly.
- **Credential storage.** `GradusCredentialBridge.app` writes only Vibe's Safari-derived `.cache/vibe_cookies.json` at mode `0600` in a `0700` directory via an atomic temporary-file rename; the Vibe provider only reads and opportunistically tightens it. Claude and OpenCode Go credentials remain in fixed macOS Keychain items and are never persisted by Gradus. The Codex `~/.codex/auth.json` continues to use the Python private-write helper. Note that `0600` protects against *other local users*; it does **not** stop iCloud replication. The cache lives under `~/Developer/Projects/gradus/.cache/`; if you ever enable **Desktop & Documents** iCloud sync, exclude this project (or its `.cache/`) from sync so the Vibe session is not copied to Apple's cloud. (Desktop & Documents sync is off by default.)
- A normalized window warns when the usage-signal ramp classifies it **orange or red** — the same rule that colors the row, not a parallel one. In practice that means depleted, or a finite pace delta below `-0.10`, or (for a window whose payload carries no reset timestamp, so no pace can be computed) below 40% remaining. Every window spec defines a pace source, so the third case is a degraded-data path rather than a normal one. Red `!` markers, the Mac menu-bar app's once-per-episode warning notifications, the Mac menu's "N low" count, the iPhone's warning tier and the CloudKit push subscription all read this one predicate, aggregated the same way: a provider warns when **any** of its windows does. iOS warning notifications identify the provider and triggering window, then state the remaining percentage and configured local threshold; the generic provider-warning fallback does not invent a threshold when no valid warning window supplies one. Antigravity's conditional C+G rows (`cg5`, `cg1w`) participate in this membership.
- Vibe uses Mistral's `usage_percentage` field as percent used directly. If Mistral shows `1.08% used`, Gradus will render about `99%` remaining after rounding.
- **Keychain boundary, rollback shape, and live validation.** Legacy OpenCode Go API keys read fixed macOS Keychain generic-password items read-only, with no refresh, no write-back, and no browser cookie; Claude is Keychain-backed the same way. Moving it off Safari is one-way by construction: `GradusCredentialBridge.app` *deletes* any legacy `opencode_go_cookies.json` (and the retired `cursor_token.json`) it finds and never reads them, so the rollback shape is a new bridge release plus a fresh Full Disk Access grant, not a flag flip on a dormant browser path. Because identity-bound Keychain ACLs cannot be exercised by an unsigned test binary, the automated suite stubs `security` and never touches a live Keychain item: **live signed-Keychain validation is a separate human-executed gate** run against a signed, installed candidate. It sits deliberately outside `app/test-gate.sh` and is tracked as a `RELEASE_CHECKLIST.md` step rather than as a unit test.

## Limitations

- This depends on current local CLI/API behavior across `codex`, `claude`, `agy`, `copilot`, `vibe`, and `opencode.ai`.
- Reset windows are only shown when the provider's structured response exposes them.
- OpenCode Go prefers the active OpenCode v2 Console OAuth credential and reads `/console/api/go/status` with its selected workspace; its legacy API-key path uses `/zen/go/v1/usage`. Neither path requires console server-function IDs or browser cookies. Console quota meters are normalized from used/limit values; absent windows stay unknown. OAuth endpoint behavior still requires live installed-runtime verification for each candidate.

## Known Issues

- **Claude usage requires an explicit credential-aware producer probe.** Gradus reads Claude Code's OAuth token from Keychain and calls Anthropic's structured usage endpoint; consumer surfaces do not access Keychain or invoke recovery. Probes run at most every 10 minutes and back off for one hour after HTTP 429. Only an expired access token with verified future refresh expiry may trigger one bounded fixed-wrapper verification; the producer reloads the Keychain and proceeds only with a fresh access expiry. Busy, failed, timed-out, or unchanged recovery retains valid cached windows for 24 hours while remaining `ok: false`; this does not perform automatic login. Otherwise Gradus exposes no values. Canonical v2 remains `ok: false` in each unavailable case, so routers fail closed. If the refresh grant is known to be expired, authenticate with `claude auth login` and run `--refresh-snapshot`.
- The Antigravity token is minted under `agy`'s own OAuth client, so this path is coupled to `agy`'s internal API. Gradus reads the Keychain item first and, when that item is absent or expired, falls back read-only to `~/.gemini/antigravity-cli/antigravity-oauth-token` (a regular file owned by the user with no group or other mode bits; ACLs are not inspected); a missing token shows "run `agy` to sign in". If a future `agy` release changes the Keychain/file layout or the `retrieveUserQuotaSummary` contract, the row will show an error until the provider is updated.

## Companion apps (macOS/iOS)

`app/` holds the Swift companion apps and iOS widget that mirror this dashboard off-machine:

The canonical Zero Delta design-system source package is preserved at
[`app/design-system/zero-delta/`](app/design-system/zero-delta/). It includes
the shared brand rules, tokens, component references, Gradus UI kits, and the
Gradus app icon assets. GradusiOS 1.4 applies the supplied signal-ramp icon,
active-first provider sorting, compact exhausted grouping, selectable bucket
badges, Settings controls for sorting/visibility, and the shared expected-pace
redline across the TUI, Mac, and iOS surfaces.

- **GradusMac** — the menu-bar app that ships as `Gradus.app`. It reads the credential-free installed canonical snapshot at `~/Library/Application Support/Gradus/Installed/snapshot-v2.json` — the same file its own nested `GradusRefreshAgent` writes — and publishes provider status to a private CloudKit database (`GradusZone`, one record per provider, last-writer-wins). It never touches `.cache/`, any credential path, or the Documents-backed checkout (INV-7) — its only input is the monitor-owned snapshot copy, threaded through a single injected path dependency. Each publish also carries the Mac's user-visible computer name, short local username, and publish timestamp so iOS can show the connected computer and when it last reported; it never sends an email, serial number, path, or credential. The dropdown shows active providers as name + percentage + usage bar (metadata only where it needs attention), appends the same valid supplemental credit text as iOS and the TUI, and follows with a compact exhausted section — name and earliest reset, one line each. With no provider data, its header says `usage unavailable` rather than claiming all providers are healthy. The menu's Settings… row opens a settings window holding the same device-local display preferences iOS has — sort mode, warning threshold, and Show exhausted — alongside the sync and launch-at-login toggles. While running, the app also sends the usage-warning notifications (`WarningAlertMonitor`): it applies the menu's own attention rule to every snapshot and posts one local notification when a provider goes from not warning to warning, even with the TUI closed. The set of providers in warning is persisted in the app's defaults, so a relaunch or reboot does not re-alert a continuing episode, and the first run records a silent baseline. A "Usage warnings" Settings toggle (default on) can mute them; edges are still tracked while off, so turning it back on never bursts. Sample and UI-test fixtures never post. That window is an `NSWindow` this app builds itself (`SettingsWindow`) rather than SwiftUI's `Settings` scene: on macOS 26.5.2 `showSettingsWindow:` returns `true` and opens nothing, so the idiomatic route fails silently. See `SettingsWindow.swift` for the measurements.
- **Menu-bar display:** Settings → Display lets you keep the gauge icon or select one provider bucket, such as Codex / Weekly. The selected percentage is capacity remaining; `*` marks stale data and `—` means unavailable. The selection stays local and updates while the menu is closed. Background collection status is observed separately from snapshots, so completion can clear the collecting message without another provider refresh.
- A failed CloudKit publish records only the safe operation-level error code/name in the Mac log; record contents, localized error text, and other metadata are deliberately excluded. A successful publish updates local evidence that the CloudKit write completed.
  - **Debug safety:** Debug GradusMac builds do not read the snapshot mirror or contact CloudKit unless launched with `GRADUS_ENABLE_PIPELINE=1`. This keeps hosted `xcodebuild test` runs hermetic even when a command bypasses the Xcode scheme; `app/test-gate.sh` additionally exports `GRADUS_DISABLE_PIPELINE=1` for its Mac leg. Release/distribution builds start the pipeline normally.
- Provider ordering is defined **once**, in `app/Shared/ProviderRanking.swift`, which is compiled into both app targets. `rankedPartition()` splits active from exhausted before applying any presentation comparator — so no sort mode can pull a depleted provider back among the actionable ones — then tiers each partition errored → attention-needed → normal and sorts by the chosen mode with a deterministic name tie-break. Each app conforms its own model (`ProviderEntry` on the Mac, `ProviderStatus` on iOS) to `RankableProvider`; the Mac recomputes depletion locally because, unlike the CloudKit model, the snapshot model has no stored `isDepleted`. This lives in `Shared/` rather than `GradusKit` deliberately: the rules are device-local presentation, so putting them in the kit would widen its INV-7-governed scope.
- **GradusiOS** — a fully-featured mobile dashboard (iOS 17+). Implements the "Zero Delta Design System": a hero-ranked "Now" screen, a Provider Detail drill-in showing all windows per provider, and a functional Settings screen with per-device warning-threshold override and notification toggle. No independent data source — renders whatever the Mac last published, kept current via a `CKRecordZoneSubscription` (silent push, delta sync with `CKFetchRecordZoneChangesOperation`) plus a silent `CKQuerySubscription`; the app compares cached warning state and emits one local notification when a provider enters a warning episode. The local-only `Explore Sample` flow uses an isolated sample cache/preferences suite, waits for live operations to quiesce before entry, suppresses remote pushes and notification registration while active, and resumes the live lifecycle only after explicit exit. Uses the shared `rankedPartition()` described above, rendering active providers as full density cards and exhausted ones as compact name + reset cells beneath them.
  - The **dashboard header** shows the age of the newest Mac publication with source information. After three minutes it says **Stale**, even if the phone just checked iCloud and found the same data. Pull down on the provider cards to refresh. A failed read leaves the cards and publication age visible. If an earlier version had iCloud sync turned off, choose **Continue** to enable it before the saved dashboard returns.
  - **Background sync** uses silent pushes and opportunistic iOS app refresh. iOS can delay or skip either one. After an explicit push registration failure, Gradus tries again on the next active opening with iCloud sync enabled. A pending registration does not block sync. Background callbacks never prompt for permission. Visible alerts are optional. Sample mode and unconfirmed sync suppress live work.
  - **Refresh timing** gives pushes 20 seconds and scheduled refreshes 25 seconds, including checks and retries. The host app requests the next opportunity at least 30 minutes out and preserves earlier pending work. Only scheduled refresh can skip a read after a successful local save less than three minutes ago. Pushes still check. Overlapping requests can share a read, and Gradus reports changes only after saving them. Opening Gradus or pulling down gives the foreground zone read up to 30 seconds. The header measures age from the latest Mac publication.
  - **Private diagnostics** in `sync-wake-history.json` summarize up to 35 UTC days of wake sources, stages, outcomes, counts and times, plus the last failure and most recent gap of at least 24 hours between successful saves. `push-diagnostics.json` holds the last 32 push events. Neither stores payloads, account details, device identifiers, tokens or raw errors. Fetch attempts remain separate in GradusDiagnostics. Recording is best effort, so a missing event cannot establish why a wake was missed. Keep these files private. See [signed-device verification and rollback](RELEASE_CHECKLIST.md#live-ios-background-sync-physical-verification-gate-separately-authorized).
  - **Design system components**: `ProviderDensityCard` (a provider and every one of its windows, as `WindowRow`s), `ListRow` (generic row with single trailing accessory), `MobileNavBar` (single title + one trailing slot), `IconButton` (44pt minimum tap target). The original `StatTile` — a hero tile plus a compact ranked-list variant, each showing one window per provider behind selection badges — was deleted on 2026-08-06 once both size classes had moved to the dense every-window layout.
  - **Card density** (Settings → Local Display): Automatic is separate from the Small-to-Large size slider, and disables it while selected. Every manual position uses the same `ProviderDensityCard` and still shows all of a provider's windows — larger means bigger rows, never fewer. One-column devices show Automatic only, because a manual stop cannot change their geometry. The measurements live in one `DensityMetrics` value (`DashboardDensity.swift`) that is threaded down rather than re-derived per view, and `.compact` remains 1.6.0's shipped geometry. Small uses more columns; Large uses fewer. Because larger densities scale the row's fixed label/percentage/reset columns as well as its height, the adaptive grid's column minimum is part of the metrics too: at large an 11" iPad seats one column in portrait and two in landscape. Device-local, like the sort and exhausted-visibility preferences beside it — a phone and iPad intentionally keep their own choices. Density governs the exhausted section at the bottom of the dashboard as well as the cards above it: the reason to pick a larger density is that the small type is hard to read, so a screen that scaled its top half and not its bottom would fail the request for exactly the providers it applies to. Those cells stay *relatively* compact at every density — that is a claim about how much screen a spent provider deserves, not about how big its text is. On a phone they sit two-up at compact and one-up from standard onward; the crossover is set by where `.adaptive` flips its column count relative to actual device widths, not by where the reset string stops fitting, and `theExhaustedGridPacksAsIntendedOnEveryPhone` pins the result at all six iPhone sizes. That test predicts phone layout with a reconstruction of `.adaptive`'s packing rule, so the reconstruction itself is pinned to SwiftUI's real output by `theColumnFormulaMatchesWhatSwiftUIActuallyRenders`, which asserts it against four cell widths measured off the committed iPad baselines. Provider Detail is deliberately outside the axis: it is a single provider on a full screen, already drawn at `.title2`/`.headline`/`.subheadline` — larger than any dashboard density — so there is nothing there for the setting to enlarge.
  - **Design tokens** (Phase 1): `Colors.swift` with `SignalColor.forPercent()` (4-tier urgency ramp: `#87D787`/`#FFD75F`/`#FFAF5F`/`#FF5F5F` at ≥70/≥40/≥20/<20) and provider-accent constants; `Icon.swift` bridges SF Symbols to semantic names (offline, syncing, warning, settings, etc.).
  - **Now screen** (Phase 3): hero provider (worst-case first, including errored providers) + ranked list of remaining providers, with active providers before a compact exhausted section and a populated `NavigationStack` root for compact iPhone navigation.
  - **Provider Detail** (Phase 4): all windows per provider rendered at full size, with age metadata.
  - **Settings** (Phase 5): Sync toggle (moved from toolbar), Notifications toggle (independent of sync, unsubscribes from CloudKit on toggle-off with success-gated UI update), local warning-threshold slider (points behind expected pace, 0-10, default 10; the shared ramp already warns at 10 behind, so lower values only warn sooner), provider sorting, Automatic plus the device-relative Small-to-Large dashboard-card-size slider where multiple columns are possible, Show exhausted, connected-computer details, provider count, and app version. Display preferences are device-local; one-column devices show Automatic only. Widget size is selected in the iOS Home Screen widget gallery; Settings only chooses widget providers.
  - **Window ID labels** (Phase 4): verified against `gradus/snapshot.py`'s `V2_WINDOW_SPECS` (the schema-v2 window specs that actually flow to CloudKit/iOS), with explicit labels for the nine confirmed ids (`five_hour`/`weekly`/`monthly`/`premium`/`cg_five_hour`/`cg_weekly`/`ac`/`ap`/`billing_cycle`) plus legacy `cg5`/`cg1w` aliases, and raw-ID fallback for unknown ids.
- **GradusWidget** — one WidgetKit extension embedded in GradusiOS (`com.zerodelta.gradus.ios.widget`) with `systemSmall` and `systemMedium` layouts and its own dedicated App Store provisioning profile ("Gradus Widget App Store (API-created)"). The release pipeline enforces inside-out nested signing (extension first, containing app second) and strict version/build parity with GradusiOS. The main app writes an atomic, allowlisted JSON projection of up to three providers to `group.com.zerodelta.gradus`; the extension reads only that file and performs no network, CloudKit, notification, or credential work. The small layout shows the most urgent included provider/window; medium shows up to three. iOS Settings can exclude providers from widget ranking without changing the dashboard, alerts, cache, or CloudKit data. Both layouts show remaining percentage, signal rails, and the phone's last successful sync age; the small layout also shows reset time. Missing or invalid data asks the user to open Gradus. Tapping opens the app dashboard. Sample and UI-test fixtures never publish widget data. Physical device acceptance requires verifying both sizes and the add/remove lifecycle on hardware.
- Both apps share `GradusKit`, a CloudKit-free Swift package holding the reconciliation logic and the fixed `windowWarns` threshold, so it can be unit-tested against mocks instead of live CloudKit. `windowWarns` is defined as `signalLevel(...).needsAttention`, and `providerNeedsAttention` aggregates it over every window — one predicate with one aggregation, which is what keeps the Mac's badge and the iPhone's warning count from disagreeing about the same snapshot. Only one of the two models stores the answer: the Mac evaluates it, and stamps it onto each CloudKit record as `isWarning` for iOS and the push subscription to read. The device-local warning threshold is kept out of GradusKit per INV-7 scope — it lives in `app/Shared/` with the ranking rules, where both apps can reach it without widening the kit.
- The expected-pace marker is defined once per concern: `expectedRemaining()` in GradusKit says *where* it goes, and `markerOffset(fraction:barWidth:markerWidth:)` beside it says how that maps to a leading-edge offset. Both apps call both. The offset moved into the kit after the two drifted — iOS clamped the marker inside its bar and the Mac did not, so a Mac window at 0% or 100% drew half a marker hanging off the end. Its colour is shared the same way, as `SignalColor.paceMarker` (`#005FD7`, matching the TUI's `bar.marker`) — deliberately outside the four-tier ramp, because the marker is a reference line rather than a signal level, and blue is the one hue no tier uses. Only the marker's *size* stays per-app, because the two bars are different heights. The TUI shares the colour but not the shape: it draws the marker as one whole cell of the bar's own fill glyph rather than a thin line. That is a constraint of the character grid, not a style choice — a thin stroke there has to change glyph to move within a cell, which changes its width, and can never ink as much of its cell as the fill does, so the terminal background shows through around it. The Swift bars position a real rectangle at a continuous offset and have neither problem.
- Sync is opt-in per device (off by default) and independent per device — pairing two devices doesn't couple them beyond both reading the same published snapshot.

Xcode Cloud validation is retired (2026-10-03): the `GradusMacCloud` scheme
and the hosted-runner (`CI_XCODE_CLOUD`, `CI_WORKSPACE_PATH`) snapshot and source
roots in the test targets were removed, so the local gate is the only validation
path. `app/Gradus.xcodeproj` is generated from `project.yml`; shared
project/workspace/scheme files are committed and per-user Xcode state remains
ignored.

### App icons

The two platforms need **different artwork for the same design**, and the Mac
icon is generated rather than hand-maintained:

```bash
swift app/make-mac-appicon.swift   # idempotent; rewrites only what changed
```

iOS masks a square 1024 image into the app shape at render time, so
`GradusiOS/…/icon-1024.png` is full-bleed and opaque to its corners. macOS does
no masking — the artwork must supply its own rounded shape and margin, or it
renders as a hard-cornered tile beside every other app. The generator draws the
same design (geometry mirrored from `design-system/…/gradus-app-icon.svg`) into
the centre 824 of a 1024 canvas behind a continuous-corner rounded rect.

Both the grid and the corner radius were measured against macOS 26.5.2's own
icons rather than taken from documentation: Calculator, Notes, Reminders and
Safari agree exactly on 824-in-1024, and a curve fit against Notes at 1024 puts
the radius at **214.5** (RMS 0.30px, max deviation 1px). The widely-quoted
185.4 is pre-Big Sur and scores RMS ~13px against the current shape. Re-fit
before assuming these hold on a future macOS.

Two macOS-specific traps, both silent:

- **The single-1024 entry that works for iOS compiles to nothing on macOS** —
  no `Assets.car`, no `CFBundleIconName`, and no build error. macOS needs the
  full `idiom: mac` ladder (16→512 at 1x/2x), which is why the two
  `Contents.json` files differ.
- **A target with no `ASSETCATALOG_COMPILER_APPICON_NAME` builds clean with no
  icon at all.** GradusMac shipped that way until 2026-08-05; `LSUIElement`
  hides it (a menu-bar agent has no Dock icon) but Finder, Login Items,
  notifications, and TCC permission prompts all showed the generic placeholder.

`GradusMacTests/AppIconTests.swift` locks all three properties against the built
bundle — plist keys, a decodable `AppIcon.icns`, and a transparent corner (the
assertion that fails if anyone copies the iOS square across).

Gradus follows [`TESTING.md`](TESTING.md): every new feature and user-facing
UI element needs automated regression coverage in the same change. Swift
Testing/XCTest cover logic and integration, snapshot tests cover important
visual states, and XCUITest covers interactive iOS workflows. The full gate
must discover and pass the new tests.

Project docs for the Swift side live at the repo root alongside the Python ones (`INVARIANTS.md`, `ledger.yaml`) — INV-7 covers the CloudKit publisher's credential isolation.

Cross-platform changes follow [`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md)
and INV-9: when GradusiOS depends on a new GradusMac-published field or
behavior, both sides are built and tested together, the matching Mac binary is
launched locally to verify the publish, and only then is the iOS build uploaded.
The Mac does not need notarization for that local republish; a Mac artifact
distributed to users still requires the notarization workflow.

### GradusiOS release workflow (profile 2.0 adopted)

Release versioning follows [`VERSIONING.md`](VERSIONING.md): use
`MAJOR.MINOR.PATCH` for product releases, and keep Apple's build number as a
separate upload counter. A new TestFlight build is reserved for a completed,
gate-green release candidate or a release-blocking correction; small
non-blocking tweaks are batched into the next patch release.

**Current release policy:** `app/release_local_gate.py` binds the readiness
manifest to both the current source and checked Git tree, streams
`app/test-gate.sh`, and emits the candidate's local-gate proof only after all
local app tests pass. Set `GRADUS_STATIC_BASE` to the commit preceding the
candidate changes when invoking the local gate; it forwards that scope to the
Swift static checks. `app/prepare-testflight-candidate` then performs
production archive and signing, and `app/deploy-testflight --attended` performs
upload, processing, and internal-tester assignment against the Gradus iOS App
Store Connect record. If an active failed pre-upload candidate belongs to the
current marketing version, preparation uses the framework's
successor-correction route. If that candidate belongs to an older marketing
version, the wrapper first retires it through the framework's `retire-failed`
command and then prepares the new train through the ordinary fresh-candidate
route. Both paths preserve the prior candidate ledger and fail closed if its
state cannot be validated.
The readiness operation performs that credential-free legacy-state check
before the expensive local Xcode/UI gate. A delivered but unassigned
predecessor may roll over only when its candidate-local delivery receipt, the
chain-valid central `uploaded` transition for those exact artifact bytes, the
central identity proof, and the legacy allocation all bind the same predecessor.
Readiness and production preparation call one shared predicate, and the successor
must use a greater build number without decreasing the marketing version. The
predecessor is archived from its real state; delivery is never
recorded as assignment. Readiness and production-build failures publish only
schema-validated, bounded diagnostic codes through their declared evidence
paths, never captured subprocess output.
Do not use the `Gradus iOS Internal TestFlight` Cloud workflow for delivery: the
account's Cloud product is attached to the GradusMac app record, so its iOS
builds cannot reach the Gradus AI beta group.

Xcode Cloud is not a delivery path for this project. iOS ships through the local
`app/archive-upload-ios.sh`, which routes by bundle ID and costs no Cloud
minutes; the account's one Cloud product is bound to the GradusMac app record
and cannot be rebound, so Cloud-built iOS builds are undeliverable. As of
2026-09-08 all three workflows are disabled and the full local gate is the only
authority confirming the snapshot baselines.

New candidates' readiness and local-gate evidence is content-bound rather than
time-bound: source or proof-contract drift invalidates it; elapsed time alone
does not.

The fixed release entry points are:

- `app/prepare-testflight-candidate` — prepares and stages a candidate; it does
  not upload.
- `app/deploy-testflight --attended` — performs the attended publication
  boundary.
- `app/release-status` — read the current local candidate status.
- `app/release-testflight` — compatibility-only dispatcher for the old
  `--prepare-only` and `--upload` arguments.

Profile 2.0 adoption was proven historically for candidate
`gradus-ios-18-a4acb3118b78faff`. The candidate-bound bridge canary returned
`adoption-authorized` after broker identity lookup, Xcode signing verification,
and App Store Connect reconciliation. That result is historical adoption
evidence, not candidate-current release authority. The fixed preparation and
deployment wrappers derive current authorization and evidence for each
successor candidate.

The legacy `archive-upload-ios.sh`, `testflight-setup.py`, and
`testflight-setup-safe.sh` entry points remain available for compatibility;
they are not additional public release routes. A prepared upload rechecks the
checkout revision and clean status against its candidate record before any
upload work, and source drift fails closed.

The central fleet audit reports Gradus as adopted. Pre-commit hooks stay fast and
lightweight, while pre-push runs the authoritative headless Gradus gate;
the candidate-bound local gate is the authoritative app-validation path.
Optional hosted results remain separate from candidate-bound canary evidence.

Every semantic product release gets one concise entry in `CHANGELOG.md`. Copy
its release summary and test-focus text into App Store Connect's “What to
Test” field; keep individual candidate-build details and re-upload reasons in
`HISTORY.md`.

The release workflow requires the release-owner-confirmed candidate ID,
internal-group identity, candidate ledger, candidate-specific evidence file,
and a receipt journal inside that candidate's workspace. Assignment records
the workspace-local receipt before transitioning the ledger to `assigned`;
external receipt-journal paths are rejected. Status and long-running release
progress remain visible on their documented output channels.

The source checkout must be clean for upload, local installation, and
notarization. The only allowed untracked path is the exact internal verification
report `verifications/2026-08-09-internal-testflight-candidate-migration-verification.md`.

### Installing Gradus locally

`install-mac-local.sh` rebuilds the frozen Python runtime (`build-gradus-runtime.sh`) from
the clean checkout, then archives, exports, signs inside out, audits, installs into
`/Applications`, and relaunches. The rebuild is unconditional so the bundled refresh agent
always matches the source; `--skip-build` skips it along with the archive. This is the path for putting a build on this machine;
notarization is only for handing the app to someone else, since Gatekeeper enforces it on
quarantined files and a bundle built here never carries `com.apple.quarantine`.

The shipped wrapper is `Gradus.app`. `GradusMac` survives as the scheme name and the archive
name (`build/GradusMac.xcarchive`); those are internal engineering identifiers and no user ever
sees them.

**Mac UI handoff rule.** After a change to `app/GradusMac/` that needs visual
validation on this Mac, the normal finalization step is `./install-mac-local.sh`
before requesting a screenshot or manual check. Test builds in DerivedData are
not visual-validation artifacts, and a matching marketing/build version does
not prove `/Applications/Gradus.app` contains the current source. Keep the
test gate hermetic; the installer is the explicit post-test handoff that
replaces and relaunches the local app. Do this automatically unless David asks
to defer installation.

**Build artifact lifetimes.** `app/build/` retains the frozen runtime, credential
bridge build, Mac archive, and bundle manifest for later runs. The signed export
stays under `$TMPDIR/gradus-mac-export` so `--skip-build` can reuse it. Mac archive,
test gate, and walkthrough builds place DerivedData in run-scoped temp directories
and remove those directories when the command exits.

```bash
cd app
./test-install-mac-local.sh   # hermetic; every Xcode/system tool faked, never touches /Applications
./install-mac-local.sh --dry-run     # archive, export, verify; stop before installing
./install-mac-local.sh               # the real thing (rebuilds the Python runtime first)
./install-mac-local.sh --skip-build  # reuse the existing export
```

### Installing Gradus on an iOS device

CloudKit zone reads use user-initiated scheduling, a 30-second request timeout,
and a 60-second resource timeout. These are CloudKit network settings, not an
application-level deadline for every queued operation.

`install-ios-local.sh` is the iOS counterpart and the local alternative to
`archive-upload-ios.sh`: it builds for a physical device, installs, and launches, with no
App Store Connect and no TestFlight. Automatic signing needs an Apple ID in Xcode's
accounts; without one the build fails with `No Accounts` rather than anything about
entitlements.

```bash
cd app
./test-install-ios-local.sh                  # hermetic; xcodebuild/xcrun/codesign all faked
./install-ios-local.sh --list                # connected devices
./install-ios-local.sh --device <id> --dry-run   # build and verify; touch no device
./install-ios-local.sh --device <id>         # build, install, launch
```

**Why it verifies the signed product.** `com.apple.developer.icloud-container-environment`
decides which CloudKit container the app reads, and Xcode inherits it from the provisioning
profile unless the entitlements pin it — so a Debug build signed with a *development*
profile reads the Development container while the Mac publishes to Production. Nothing
errors: the dashboard sits on "Waiting for First Publish" while the Mac logs successful
publishes every two minutes, which is indistinguishable from a broken CloudKit read.
`project.yml` pins it to `Production` for the `GradusiOS` target, and the script refuses to
install unless the *signed* binary still says so — and, separately, that the embedded
widget carries no such entitlement, since the leak below is the failure it was written
around. It regenerates the project from `project.yml` first, like every sibling build
script, so a tree whose spec is ahead of the generated files cannot build stale. Pin it in `project.yml`, never in
`GradusiOS/GradusiOS.entitlements`: that file is XcodeGen output and `xcodegen generate`
overwrites a hand edit to it. Do not restore the `CODE_SIGN_ENTITLEMENTS=` override
that predated the pin: a command-line build setting applies to every target, so it also
hands the app's push and iCloud entitlements to the embedded widget, which should carry
only its app group.

**Two device facts worth not rediscovering.** `devicectl` identifiers are CoreDevice UUIDs,
not the hardware UDIDs a provisioning profile lists, so there is no useful pre-flight
membership check — the install is the check. And a device connected over `localNetwork` can
refuse the developer-disk-image mount with `kAMDMobileImageMounterDeviceLocked` while
plainly unlocked; `ddiServicesAvailable: false` is the real signature and a cable is the
usual fix.

**Signing.** `exportArchive` does not sign what a run script copied in, so the exported
`Contents/Helpers/GradusRuntime.app` and everything under it arrives ad-hoc — which Apple's
notary service rejects. `sign-mac-bundle.sh` therefore walks an explicit inventory deepest-first
(nested bundles, then loose Mach-O, then the wrapper last) and re-signs every code item with a
secure timestamp and the hardened runtime. `codesign --deep` is never the signing algorithm; it
appears only on the verify side as defense in depth. The re-sign *preserves* each item's existing
entitlement blob rather than rebuilding it from `GradusMacProduction.entitlements`, because Xcode
injects `com.apple.application-identifier` and `com.apple.developer.team-identifier` from the
provisioning profile: the exported wrapper carries six keys where the source file declares four,
and an app rebuilt from the file alone is signed, hardened, timestamped, holds no *extra*
privilege, passes every subset check, and cannot reach CloudKit. `verify-mac-bundle.sh` matches
the wrapper's entitlement set **exactly** for that reason.

**Where the export lives.** The archive stays in `build/`, but the export, the signing pass, and
the audit run under `$TMPDIR/gradus-mac-export` — outside the checkout. `~/Documents` is synced
by the iCloud Drive file provider, which re-stamps `com.apple.FinderInfo` onto `.app` directories
within about two seconds of it being cleared; `codesign` refuses any item carrying that
attribute, and `ditto` would copy it straight into the zip sent to Apple. `GRADUS_EXPORT_ROOT`
overrides the location, and the signer refuses outright — with no override flag — if the
destination turns out to be file-provider managed too.

**Verification.** The audit checks shipped names, the embedded helper inventory, a
bundle-relative LaunchAgent program path, every Mach-O's signature/identity/architecture, file
modes and frozen-runtime drift, quarantine and resource-fork metadata, and the strict deep seal,
then writes `build/gradus-mac-bundle-manifest.json` (code identities, architectures,
entitlements, versions, the source revision, and opaque digests — nothing else). A current build
audits 56 code items.

The bundle is then verified a **second** time after installation, and that is the reason this
script exists rather than a two-line `ditto`: copying into `/Applications` re-applies
`com.apple.provenance`, so a bundle that passed `codesign --verify --deep --strict` on export can
fail it once installed. The new copy is staged beside the old one as `.Gradus.app.incoming`,
stripped and verified *there*, and swapped in by rename only if it passes — a failed verify
leaves the working install untouched rather than having already destroyed it. `INSTALL_DIR`,
`BUILD_DIR`, and `GRADUS_EXPORT_ROOT` override the destination, the archive directory, and the
staging root.

It exports with Developer ID rather than development signing on purpose: the installed app holds the `~/Documents` TCC grant, and that grant records the signing requirement of whichever build was approved. Expect the next Mac test gate after an install to prompt, and run it attended — see the TCC row in `TASKS.md` for why the two signing identities cannot both hold the grant.

### Device crash reports

The iOS app once crash-looped 32 times over 40 hours unnoticed, so `app/device_crashes.py`
(stdlib only, Python 3.14) reads Gradus crash reports from every paired physical iPhone and
iPad through `devicectl`. It appends one JSON line per new crash (`incident_id`,
`crashed_at`, `bundle_id`, `version`, `build`, product type, OS, exception, termination, up to
8 faulting-thread frames) to `~/Library/Logs/homelab/gradus/device-crashes.log` (mode 0600; the
log is also the dedupe store) and raises one macOS notification per run, marked
`(crash loop)` when 3 or more happen within 60 minutes. Device names, identifiers, serials and
user paths are never logged. A device that is asleep or unreachable is one stderr line, not a
failure; the exit status is 1 only when a device list or report cannot be parsed.

```bash
python3 app/device_crashes.py collect [--device <id>]   # log new crashes and notify
python3 app/device_crashes.py since-install --device <id>
python3 app/device_crashes.py mark-install --device <id>  # state in .state/device-installs.json
launchd/install-device-crashes.sh                        # every 10 minutes; `uninstall` removes it
```

`install-ios-local.sh` runs `collect` and `since-install` before installing, so the previous
build's crashes print first, and `mark-install` after a successful install. A collector failure
only prints a warning. The agent runs `/opt/homebrew/bin/python3` (`GRADUS_PYTHON_PATH`
overrides it) and never runs at load.

### Notarizing Gradus

`notarize-mac.sh` archives, exports, signs inside out, audits, uploads, waits for Apple,
staples, and packages `Gradus.app`. It uses the same signer, the same auditor, and the same
`$TMPDIR` staging as the local installer; the audit runs *before* the zip, so a bundle that fails
it is never uploaded. **Submission is opt-in**: without `--attended` the script stops after the
audit and uploads nothing. The upload stays visible, and the submission ID is recorded before
polling in the gitignored `.state/notary-submissions.tsv` ledger.

`spctl -a -vv -t install` — the Gatekeeper *acceptance* check — runs here, after stapling, where
it means something. It is deliberately not part of the local audit: an un-notarized bundle is
rejected by `spctl` by design, so running it earlier would only produce a failure that proves
nothing.

```bash
cd app
./test-notary-scripts.sh   # hermetic; fake Apple/Xcode tools, never submits
./notary-status.sh         # one live check of every locally tracked submission
./notary-status.sh --watch # poll while pending; stop on acceptance or terminal failure
./notary-status.sh --monitor --interval 30  # leave a live dashboard running until Ctrl-C
./notarize-mac.sh          # creates and submits a new build; run only after review
```

The status command prints its Apple check time, status source, submission name, full ID, creation time, and current state. Exit `0` means all displayed submissions are `Accepted`; in one-shot mode, `2` means at least one is still `In Progress`; `3` means a terminal non-accepted result; `4` means no tracked or matching submission was returned. Usage, dependency, and `notarytool`/profile failures use `64`, `69`, and `70`. Watch mode polls while submissions remain pending, then exits when all are accepted or as soon as any terminal failure appears.

If polling is interrupted, resume the existing submission without uploading again:

```bash
./notary-status.sh --watch --id SUBMISSION_UUID
```

For a dashboard that should stay open while Apple processes the queue, use
`--monitor`. It refreshes Apple history every cycle, discovers newly submitted
`Gradus.app.zip` jobs even when the local ledger is absent or changing, and
keeps running through empty, accepted, pending, terminal, and transient request
failures. `--interval SECONDS` controls the delay. Interactive Terminal output
redraws in place; redirected stdout emits complete ANSI-free snapshots. Press
Ctrl-C (or send TERM) to stop.

A sandboxed agent may not see the login-Keychain profile even when it exists. `notary-status.sh` reports that case explicitly; run it in Terminal or approve an outside-sandbox, read-only check rather than recreating `gradus-notary`.

## Development

```bash
# Run tests
uv run pytest

# Lint + format check
uv run ruff check gradus/ tests/
uv run ruff format --check gradus/ tests/
```

### VM profile-free test configuration

The switchyard macOS VM lane runs this project's Xcode tests inside a guest that
has no Apple Development identity, no team membership, and no provisioning
profile. `scripts/vm-test-build.sh` is the entry point that builds under those
constraints and then verifies the result rather than assuming it:

```bash
scripts/vm-test-build.sh GradusMac               # macOS, ad-hoc signed
scripts/vm-test-build.sh GradusCredentialBridge  # macOS, ad-hoc signed
scripts/vm-test-build.sh GradusiOS               # iOS simulator, no overrides needed
```

The macOS schemes build with `CODE_SIGN_IDENTITY=-` and an empty
`DEVELOPMENT_TEAM`, `PROVISIONING_PROFILE_SPECIFIER`, and
`CODE_SIGN_ENTITLEMENTS`. Ad-hoc is not a convenience: `CODE_SIGNING_ALLOWED=NO`
produces an unsigned Mach-O that AMFI SIGKILLs at `exec` on Apple silicon, and
xcodebuild reports that as `Test crashed with signal kill before establishing
connection` — a signing failure wearing a test failure's clothes.

`CODE_SIGN_INJECT_BASE_ENTITLEMENTS` is deliberately *not* overridden. GradusMac's
Debug config already sets it to `NO` so local Mac tests do not depend on a stale
profile; pinning it in the script would make the guest build something the host
never tests. `GradusiOS` needs no overrides at all, because Xcode already signs
simulator products ad-hoc and strips their entitlements. The script still asserts
that every produced bundle is ad-hoc with no `TeamIdentifier`, which is what
catches a target regaining a `DEVELOPMENT_TEAM` later.

There is deliberately **no `VMProfileFreeTest` build configuration**. Do not
hand-edit `app/Gradus.xcodeproj/project.pbxproj`: `xcodegen generate` rebuilds
the committed shared project data from `project.yml`. A script that passes
settings on the command line survives regeneration, and a third configuration
would propagate through every target and SPM dependency to buy nothing this
project needs.

**Capabilities unavailable under this configuration.** Tests that need any of
these cannot run in the VM and must run on the host against a real profile:

| Capability | Entitlement | Effect in the VM |
|---|---|---|
| CloudKit | `com.apple.developer.icloud-services`, `com.apple.developer.icloud-container-identifiers` | No `iCloud.com.zerodelta.gradus` container access; CloudKit calls fail rather than sync |
| Push notifications | `com.apple.developer.aps-environment` | No APNs registration; remote-notification paths are unreachable |
| Full Disk Access (`Gradus.app` bundled path; standalone bridge for legacy rollback) | TCC grant, keyed to the signed responsible bundle | An ad-hoc build is a different signing identity than the host's approved copy, so it holds no FDA grant and cannot read provider credential files |

For `GradusMac` the first two are already absent from Debug builds on the host,
so the VM loses no coverage the host had; the entitlements files
(`GradusMac.entitlements`, `GradusMacProduction.entitlements`,
`GradusiOS.entitlements`) are unchanged and Release keeps its full signing
contract, because the overrides are command-line only.

### Agent validation approvals

During one Gradus implementation, repeated in-scope local validation commands should use one narrow reusable approval before their first run, rather than interrupting for every equivalent invocation. Run validation at the relevant phase boundaries; do not defer it all to the end. Require a separate approval for a new dependency or package source, external writes, destructive actions, or any broader command/scope.

Decision gates follow the G/A/R autonomy contract: `~/.agent/prompts/_shared/gar.md` (Green = do; Amber = do + ledger; Red = human-only). Never end a turn on a recoverable obstacle.

### Two conventions this project learned by paying for them

Both were derived from repeat incidents, not from style preference. Treat them as defaults
for new work rather than as advice.

**macOS attributes TCC grants to the responsible process, not the logical reader.** When a
bundle launches a helper — a login agent, a nested privileged bridge, an XPC service — the
permission prompt and the stored grant land on the *outermost* responsible identity, not on
whichever binary actually calls `open()`. This cost three separate investigations here: the
`~/Documents` `cdhash` saga, the credential bridge reading as a denied Vibe sign-in, and the
Full Disk Access confusion that was only resolved by granting FDA to the outer `Gradus.app`
and nothing else (see *Installing Gradus locally*). Design any new nested-helper arrangement
assuming outermost-identity attribution from the start: decide up front which single bundle
holds the grant, and make every helper's access flow through it. Do not plan to grant a
helper its own permission and then discover you cannot.

**No new App Store Connect mode ships without a captured response fixture in its test.**
Apple's API schema is not reliably inferable from the documentation, and guessing it has
produced wrong code three times in this repo — `allocate_identity.py` invented
`testConfiguration.devices`, then invented `testDestinations`, and the app-record binding was
misdiagnosed three separate ways before a real read settled it. The rule: before writing the
parser, make one real read-only call through the registered broker consumer, commit the
response shape as a fixture, and write the test against that fixture. A read-only ASC `GET`
costs nothing and is not a publishing action; a wrong schema costs a submission queue wait.
The same rule is why App Store Connect record questions here are settled by
`bws-secret-exec gradus-app-store-connect -- --list-app-records` (or `--list-beta-groups`,
`--list-app-builds`) rather than by reasoning about what the API probably supports.

### Project layout

- `gradus/providers/` — provider package:
  - `__init__.py` — re-exports + provider registry
  - `_base.py` — shared utilities, private-file helpers, headless guard
  - `_codex_helpers.py` — Codex window helpers
  - `_seroval.py` — SolidStart seroval decoder
  - `antigravity.py`, `claude.py`, `codex.py`, `copilot.py`, `opencode_go.py`, `vibe.py`
- `gradus/parsing.py` — status dataclasses
- `gradus/snapshot.py` — snapshot normalization and persistence
- `gradus/ui.py` — terminal dashboard
- `gradus/__main__.py` — CLI entry, provider registry iteration
- `tests/test_providers.py` — provider base helpers, snapshot fetch, failure classification, reset formatting, HTTP, and seroval tests
- `tests/test_provider_copilot.py` — Copilot HTTP provider tests
- `tests/test_provider_vibe.py` — Vibe provider, API, cookie cache, and cache resilience tests
- `tests/test_provider_codex.py` — Codex window classification and HTTP provider tests
- `tests/test_provider_claude.py` — Claude HTTP provider tests
- `tests/test_provider_antigravity.py` — Antigravity provider tests
- `tests/test_antigravity_token_file.py` — Antigravity token-file fallback, file-safety checks, and the suite-wide live-token guard
- `tests/test_provider_credentials.py` — JWT expiry, headless/read-only, lazy acquire, credential cache permissions, Safari-free, and Keychain documentation contract tests
- `tests/test_snapshot.py` — normalization tests
- `tests/test_snapshot_property.py` — Hypothesis property tests
- `tests/test_ui.py` — UI tests
- `tests/test_main.py` — CLI and integration tests

### Git hooks (enforcement)

Pre-commit hooks provide fast feedback (lint, format, and dead-code checks), while
pre-push runs the authoritative headless Gradus gate and the candidate-bound
local gate provides app validation before release preparation.
Python hooks run through [`pre-commit`](https://pre-commit.com) using the project's `uv run`
tools; SwiftLint, SwiftFormat, and ShellCheck are PATH tools with exact versions
enforced by `scripts/check-static-tool-versions.sh`.

One-time bootstrap after cloning:

```bash
uv run pre-commit install   # installs the pre-commit and pre-push hooks
```

- **pre-commit** (fast): `ruff check` + `ruff format --check` on changed Python files,
  plus a fail-closed check requiring SwiftLint 0.65.1, SwiftFormat 0.64.8, and
  ShellCheck 0.12.0,
  plus strict SwiftLint and non-mutating SwiftFormat checks on changed Swift
  files, plus ShellCheck on changed shell scripts. SwiftLint uses the committed `.swiftlint-baseline.json` for the
  existing debt; any new warning or error fails the hook. SwiftFormat uses the
  explicit `.swiftformat` policy and `--cache ignore`; it never rewrites files.
  ShellCheck runs at warning severity, so every finding fails; it never
  rewrites files.
  The hook receives only changed Swift paths, so the current legacy formatting
  debt is not a full-tree waiver and existing sources are not mass-reformatted.
- **pre-push**: runs the routine headless Gradus gate via
  `scripts/pre-push-full-gate.sh`. It keeps static, hermetic, SwiftPM,
  macOS/iOS unit, widget, and phone/pad density image-snapshot checks, while
  omitting only GradusMacUI, GradusiOS-iPad, and GradusiOSUI. The hook is
  unconditional (`always_run: true`, `pass_filenames: false`,
  `require_serial: true`), so every push runs it. The full milestone gate
  remains available with `bash app/test-gate.sh` and no mode option.
  The routine gate can take over simulator resources (running under `caffeinate -disu`
  without an outer UI lock), derives its static comparison base from the upstream
  merge base (`git merge-base HEAD "$upstream"`), and supports an explicit
  `GRADUS_STATIC_BASE` override. Because pre-commit buffers hook output, the wrapper
  also mirrors gate output to the controlling terminal when one is available.
  `GRADUS_PROGRESS_DEVICE` is an explicit diagnostic/test override for that mirror.
  Physical-device acceptance and signed-Keychain acceptance remain explicitly separate.
- **verify-once release gate**: `app/test-gate.sh` runs every leg and lists every
  failure instead of stopping at the first. Its twelve legs are declared in the
  adapter's `gateLegs`: nine `headless` (`hermetic-shell`, `release-python`,
  `graduskit`, `pytest`, `mac-unit`, `mac-helpers`, `ios-unit`, `ios-snapshots`,
  `widget`) and three screen-seizing `ui` legs (`mac-ui`, `ios-ipad-ui`, `ios-ui`).
  A passing leg records a receipt under `<git-common-dir>/release-receipts/gradus-ios`
  keyed by its input digest, shared by every worktree; a later pre-push or release
  run with byte-identical inputs prints `gate-leg <id>: reused` and skips it. Modes:
  `--headless` (pre-push), `--release <candidate-id>` (used by
  `app/release_local_gate.py`; binds the receipts it relied on into the candidate and
  names their digest as `legReceiptsSha256` in the local-gate proof) and `--ui-verify`.
  A failed release gate leaves `local-gate-diagnostic.json` naming each failed leg and
  its attempt log (`.release-state/evidence/test-gate/local-gate-output.attempt-N.log`).
  `app/prepare-testflight-candidate` builds from the tool-owned release checkout under
  `<git-common-dir>/release-checkouts/gradus-ios` (moved to HEAD); `app/deploy-testflight`
  and `app/release-status` run there without moving it. `.release/tester-group.json` is
  copied into it. Upload is blocked with `ui-verification-required` until
  `app/verify-release-ui` has passed the three UI legs for the candidate's source; run
  it only when away from the Mac, after walking through the candidate.
- **milestone gate**: `app/test-gate.sh` runs the full local macOS and
  simulator test set, including all three UI journeys, against candidate-bound
  source. Physical-device acceptance remains a separate owner gate. Supply the
  commit preceding your changes, for example
  `GRADUS_STATIC_BASE=<base-commit> caffeinate -disu bash app/test-gate.sh`.
  Add `--headless` to run the same gate without host HID or XCUITest.
  Routine Xcode test legs disable automatic diagnostic collection; failed-leg
  command output remains available for targeted follow-up. Direct Xcode test
  invocations can opt into Mac UI screenshot attachments by setting
  `TEST_RUNNER_GRADUS_MAC_UI_SCREENSHOTS=1`.
  The gate and walkthrough remove their created simulators on exit; pre-push sweeps abandoned Gradus gate devices.
  Static checks cover changed Swift files before app automation starts.
  For focused Mac image checks, run `bash app/test-mac-snapshots.sh`; its 13
  selectors include six light/dark Reset Alerts Settings states. The test child
  uses America/New_York and a staged copy of the baselines. To refresh only
  those six Mac images after a reviewed visual change, run
  `bash app/scripts/record-mac-settings-snapshots.sh`; it validates the staged
  capture before copying the named files and protects the seven older Mac PNGs.
  Its three UI legs each take `apple-ui-test-lock` themselves: the Mac leg takes
  the whole machine and each simulator leg takes only its own simulator. That
  lock is not re-entrant, so launching the gate underneath an outer hold hangs
  those legs on a lock their own ancestor owns.

Config lives in `.pre-commit-config.yaml`, with SwiftFormat policy in
`.swiftformat`, Swift source scope and generated directory exclusions in
`.swiftlint.yml`; shell scripts are selected by the ShellCheck hook's
`types: [shell]` filter (the intentional `monitor` shell/Python polyglot is
excluded because ShellCheck cannot parse its Python half). Run the checks manually with
`uv run pre-commit run --all-files`.

Project docs:

- **README.md** — setup, usage, architecture overview
- **HISTORY.md** — change log for every session (features, bugs, regressions)
- **TASKS.md** — backlog and in-progress work
- **pyproject.toml** — dependencies (`ruff`, `pytest`, `pre-commit`) and tool config
- **.pre-commit-config.yaml** — local pre-commit hook definitions
- **scripts/check-static-tool-versions.sh** — fail-closed static-tool version gate
- **.swiftformat** — SwiftFormat version/policy configuration for changed files
- **.swiftlint.yml** / **.swiftlint-baseline.json** — Swift source scope and
  current-debt baseline for the strict pre-commit gate
- **tests/test_shellcheck_gate.py** — ShellCheck hook contract and clean-script
  self-checks


### Local diagnostics pilot

GradusKit now references the local AppDiagnostics product at
`../../../apple_developer/diagnostics_contracts/swift` relative to its package.
This is a sibling-checkout pilot dependency, not a portable published release pin.
GradusKit requires iOS17, matching all current iOS app/widget/test consumers.
The lazy actor adapter derives production identity/version/build from Bundle.main,
creates private finite app-support storage off the main actor, and captures keylessly.
Missing/invalid identity reports a content-free unavailable state; no install,
candidate, crash or signing evidence is invented. Extensions have no logging hooks.
Existing Mac unified/rotating warning logs remain; debug opt-in remains explicit.

Publish attempts count actual modify/save and conflict-fetch calls under one operation
UUID across retries. Zone creation is a separate storage operation, so content-hash
noops add no publish attempt. Full/delta fetches retain their UUID across token retry;
waits, token resets and offline guards add no attempt. Typed records contain bounded
counts/outcomes and allowlisted coded error domains, never raw error text or payloads.
Adapter status/flush expose admission loss, capacity refusal, uncertainty and unbound
trust separately from persistence. Full sync per event limits throughput; a withheld
receipt eventually fills the finite spool. Production receipt trust/transport remains
unconfigured and owner-gated.

Hosted tests/direct menu fixtures suppress the default typed sink; tests inject private
canonical temporary SDK configurations. Direct menu fixtures also redirect the legacy
file log. Synthetic tests do not constitute OS consent or device qualification. See
the owner's private Apple development permissions guide (`apple_developer/documents/apple-development-permissions.md`)
for host identity/permission boundaries. The relative guide reference was resolved on
this host; portable checkout availability remains a dependency.

Pilot checks and build evidence are under the sibling apple_developer
`.logs/observability/collector-phase/swift-producer/gradus-pilot-*` records. Headless
package tests/unsigned app compilation do not prove app launch, signed installation,
live CloudKit, crash/dSYM collection, central/Hermes receipt acceptance or full fleet adoption.


The corrected pilot prepares its SDK logger on the adapter actor before live lifecycle
work. Operation handles admit attempts synchronously before transport; short locks own
only counters/terminal state, with encoding and SDK admission outside those locks.
No filesystem work or actor suspension is added between a returned fetch and epoch/cache
reconciliation. Each operation emits at most one terminal: stale epochs cancel and
exhausted token retries fail. Success means acknowledged CloudKit saves or completed
fetch/reconciliation, not confirmed cache/token disk durability. First successful zone
save per coordinator and all failures persist; redundant zone success is suppressed while
actual-call counters continue. Optional artifact errors are separate storage events after
publish acknowledgement. Known partial errors retain coded classification. Hosted tests,
SwiftPM helper and direct fixtures suppress the normal sink; injected tests stay isolated.

Final pilot guards emit one fixed content-free unified-log warning per adapter for
unavailable production identity/storage or refused/invalid admission; deliberately
isolated tests stay silent. SDK persistence failures retain their own reporting.
Cancelled terminals omit error attributes. Expected missing/deleted Mac-owned zones
remain informational waiting outcomes, preserving cache reset and future notification
behavior. Attempt counts mean invoked transport calls, not retries scheduled or successful
persistence. No app lifecycle shutdown hook was added: abrupt termination can lose the
bounded admitted tail not yet confirmed by SDK flush. The sibling source dependency must
be pinned or packaged before portable release; signing, receipt trust and live qualification
remain owner gates.
