# Changelog

User-facing release notes for Gradus. Each semantic product version gets one
entry here. Individual builds and reinstall reasons stay in local `HISTORY.md`.

The `1.4 (8)` through `1.4 (10)` entries are retained as legacy candidate
history from the overnight release train. New releases use
`MAJOR.MINOR.PATCH`; build numbers do not become patch components.

## [Unreleased]

### Security

- Updated dependencies with moderate or low advisories found by the 2026-12-01 OSV scan: setuptools.
- Patched vulnerable dependencies found by the 2026-11-30 OSV scan: certifi 2026.11.20, virtualenv 21.15.14, filelock 4.3.2 on Python 3.11+. filelock stays at 4.1.0 on Python 3.10, because the fix (4.2.1) requires Python 3.11.
- Raised the minimum Python to 3.14, the interpreter gradus has run on since the August 2026 sweep. The lockfile no longer keeps a Python 3.10 branch, so filelock is 4.3.2 everywhere and the last OSV finding is cleared.

Planned as 1.11.0.

### Fixed

- Usage history recorded before Cursor was removed is readable again. Each of those records was rejected whole, which hid up to seven days of history for every other provider.
- Pressing `r` on the Now tab no longer crashes the terminal dashboard while a provider shows saved numbers, a failed history write no longer discards good readings, and an OpenCode outage is no longer shown as a sign-in prompt.
- A missing Codex sign-in now asks you to sign in, and a provider response with no usage is reported as a failure instead of looking healthy.
- The Mac menu says the data is out of date and dims the gauge after 15 minutes without new data; sync rechecks the iCloud account and shows when it is paused; low-usage alerts ignore failed readings and need two clear readings before alerting again.
- The widget skips providers without readings, the widget and phone show when the Mac took the reading, and a window past its reset says so instead of showing the old number. Phone alerts use the phone's own threshold.

### Changed

- The Mac app sends iCloud updates only when usage changes, plus a 10-minute check-in, and recreates a deleted iCloud zone and retries the save once. The iPhone and iPad app calls readings old after 15 minutes instead of 3, and its detail screen shows a reading's real age.
- Usage history appends one line per refresh instead of rewriting the day file; expired days are deleted whole, keeping 7 to 8 days of history.
- `./monitor` reads installed data by default, and every reader shows all providers on the bundled agent's two-minute cadence.
- Integrated the approved Gradus motifs across iPhone, iPad, and Mac: animated loading and waiting rail motifs in the iCloud discovery and first-publish empty states, a manual Refresh button in the mobile navigation bar, and the classic dial gauge in Mac Settings, with a simpler version without tick marks in the menu bar.
- The terminal dashboard shows one full-width bordered card per provider with aligned columns and much longer bars, replacing the two-column cards, the small cards for exhausted providers and the separate narrow layout. Exhausted providers now stay visible at every width.
- The terminal History tab is rebuilt. Every usage window appears at once on a shared timeline (7 days, 3 days or 24 hours) with its current level, low point and time spent at 0%, above a large chart of the selected window with its even-pace line and refills. Arrow keys choose the window and move through time, `z` zooms and `n` returns to now.
- The terminal header shows how old the usage data is instead of counting down to a refresh the terminal does not run. A failed manual refresh now says so and no longer closes the app.
- The terminal History tab reopens on the last window and zoom you used.
- The Mac menu no longer shows "Collecting provider usage…" during routine refreshes. It appears only when the data is missing or out of date.
- Qualified the local validation pins on macOS 27.3.
- The Mac menu-bar app now sends usage-warning notifications, once per warning episode and remembered across relaunch and reboot, with a "Usage warnings" toggle in Settings. They no longer depend on the TUI being open, and the TUI is now display-only, so opening it no longer re-sends alerts for providers already running low.

### Removed

- Cursor is no longer a supported provider. The Cursor probe, its `ac`/`ap` windows, its card and login hint, and its Keychain item (`cursor-access-token`) are gone from the monitor, the Mac menu, and the iPhone/iPad app. The credential bridge still deletes a leftover `cursor_token.json`. Earlier entries below remain as history.
- The old background job, its standalone credential bridge installer, and its snapshot mirror are gone. The bundled `GradusRefreshAgent` in `Gradus.app` collects usage every two minutes and is the only refresh path.
- Remote upload and distribution tooling is removed; Gradus is installed locally on the Mac and iPhone/iPad.
- The retired `--write-snapshot`, `--providers`, and `--interval` options are removed; `--refresh-snapshot` is the only snapshot producer.
- The README and release/testing docs now describe the bundled agent, four reader surfaces, real paths, history retention, and local installation; obsolete plan files and dead tests were removed.

### Added

- `install-ios-local.sh` prints the previous build's crashes before each install.
  `app/device_crashes.py` collects them from paired iPhones and iPads into
  `~/Library/Logs/homelab/gradus/device-crashes.log`.
- Mac and iPhone/iPad offer separate opt-in local alerts for new Codex banked
  reset credits and usage-window refills. Claude banked-credit arrival remains
  unavailable; mobile alerts may wait until Gradus opens and CloudKit syncs.
- Pilot private keyless Mac/iOS diagnostics with stable operation IDs, actual retry counts and isolated synthetic tests.
- Mistral now tracks two allowances: the included API allowance (read from the
  Mistral admin console with the same Safari sign-in) and the included Vibe Code
  allowance (what the old "Vibe" card showed). The terminal dashboard, Mac menu
  and iPhone/iPad show them as one "Mistral" card with two bars, "API" and
  "Vibe". An exhausted API allowance no longer marks the whole card depleted
  while Vibe has capacity. The published snapshot keeps them as separate
  "Vibe" and "Vibe Code" entries so a router can veto on each independently.
- The Claude card shows Claude Fable's separate weekly allowance as a "Fab"
  bar when Anthropic reports one. It is informational: running out of Fable
  does not mark Claude depleted or block routing.

### Changed

- Hide Claude’s five-hour terminal usage bar when that allowance is unavailable.

- Match local validation to Xcode 27.3 and clean up temporary simulators and builds when the test runner exits.
- Align the local validation pins with macOS 27.2.1 and SwiftFormat 0.64.7.
- The local Mac installer now rebuilds the bundled Python runtime before archiving, so a
  reinstall can no longer ship a stale refresh agent that omits new snapshot fields.

- CloudKit zone reads request user-initiated scheduling with explicit network timeouts.

- Refine local diagnostics pilot availability warnings and cancellation privacy; classify expected missing-zone waiting as informational.
- Routine pre-push validation now uses the headless gate, retaining non-UI and image-snapshot checks while reserving host HID and XCUITest journeys for the full milestone gate.
- The hermetic iOS upload suite now checks producer-evidence refresh ordering and diagnostics-wrapper error propagation against PublishCoordinator.
- iPhone and iPad Settings now keep Warning alerts and the Warning Threshold
  slider together at the top, followed by Reset alerts, Local Display and Widget;
  the read-only Connected Computer and About sections come last.
- Usage-refill alerts now cover the weekly window only by default. A new
  "Include 5-hour refills" toggle in Mac and iPhone Settings brings the 5-hour
  alerts back; it is off by default and applies only while "Usage refilled" is
  on.
- The local Warning Threshold on Mac and iPhone/iPad is now points behind
  expected pace (0-10, default 10) instead of percent left. Gradus always warns
  at 10 points behind, so lowering it only warns sooner. Local warning
  notifications now report the pace ("30% behind, 20% remaining") instead of a
  percent-left threshold. The saved value resets to the default; the old
  percent setting is not carried over. The reset-alert explanations on
  iPhone/iPad moved behind an info button.
- Removed the retired "Codex (Spark)" bucket everywhere: the monitor no longer
  probes or emits it, the TUI drops its `sp5h`/`sp1w` rows, and the Mac and
  iPhone/iPad no longer show it. The Mac deletes its old iCloud record once,
  which removes the card from iPhone and iPad.
- The Mac reset-alert notifications now use the iPhone wording: "Codex added N
  banked resets. M available." and "<provider> <window> usage is available
  again.", with readable window names such as "5 Hour" and "Weekly".

### Changed

- Release tooling (no app behavior change): the local test gate now runs every leg
  and lists all failures in one pass instead of stopping at the first. A passing leg
  is reused from `<git-common-dir>/release-receipts/gradus-ios` for byte-identical
  inputs, so pre-push results carry into the release gate and a restart keeps every
  leg that passed. Prepare, status and upload run from the tool-owned release
  checkout at a commit, and the screen-seizing UI journeys now run once per release
  through `app/verify-release-ui` instead of inside the release gate.

### Fixed

- On iPhone and iPad with iCloud sync enabled, Gradus now retries a failed push registration on the next active open and requests opportunistic iOS background refresh alongside silent pushes. iOS controls background delivery and may delay or skip background wakes, so no refresh interval is guaranteed.
- On iPhone and iPad, opening the dashboard gives a slow iCloud read up to 30 seconds to finish. Stalled reads time out so you can pull down to retry. The header shows how old the Mac data is, and cached cards remain visible when a refresh fails.
- Background sync reports new data only after saving a change. Saved cards no longer hide the iCloud confirmation for an upgrade from a version with sync turned off.
- Antigravity probing falls back read-only to `agy`'s private OAuth token file when the Keychain item is absent or expired, and a missing token now shows "run `agy` to sign in".
- Terminal sign-in shortcuts now use a normal iTerm shell, preserving login errors instead of closing the window immediately.

- Resets that fall in January are no longer published a year in the past when
  Gradus runs in December. Antigravity, Copilot and OpenCode Go now pass the
  provider's own reset time through instead of re-parsing the display text, and
  a dated reset without a year that parses more than 60 days back is read as
  next year's.
- OpenCode Go now reads the existing OpenCode v2 OAuth connection instead of
  requiring a separate API key, reloads rotated tokens, and distinguishes access
  blocks from credential rejection.
- iPhone and iPad now show reset and warning alerts while Gradus is open, and a
  background push that launches Gradus reads the iCloud account and notification
  permission before syncing, so a banked grant or usage refill is no longer
  detected and then silently dropped.
- Cursor's "Credit" line now shows only the remaining on-demand (additional)
  API spend limit. It no longer shows the plan's included usage left, and it
  is hidden when no on-demand limit is set.
- Record diagnostics attempts before fetch suspension, terminate each logical operation once and retain publish acknowledgement independently of artifact failure.
- Antigravity quota parsing now keeps a valid third-party (Claude+GPT) pool when the response omits the Gemini group, showing Gemini as unknown instead of failing the whole probe; a response with no recognized group still fails closed.
- Antigravity Gemini usage now matches the CLI by querying the daily quota host with the CLI product/version identity. The prior generic identity and production host could report 62% weekly remaining while the CLI weekly limit was exhausted.
- A Claude Keychain read that fails locally (for example mid `claude auth login`) is re-probed on the next refresh instead of being held for the 10-minute probe cooldown.
- The iPhone and iPad app no longer closes itself when new usage arrives after
  a provider was received twice in one sync, which left the dashboard stuck on
  old data.
- Claude usage no longer goes unavailable when Claude Code's access token expires
  while no Claude Code session is open. Gradus now asks Claude Code to refresh
  its own sign-in directly; the helper flag it used before was retired, so every
  refresh attempt had been failing.
- Claude usage now recovers on the next normal refresh after a temporary collector-check failure, instead of waiting through the ten-minute API cooldown.
- The Mac and iOS apps no longer hide the Mistral card when only one of its two allowances (API or Vibe) is exhausted; it counts as exhausted only when both are.
- Reset times and pace are now computed and emitted in local time. The refresh
  agent compared a naive local clock against UTC resets, which showed Claude's
  5h window as "51% behind" at 99% left. Snapshot timestamps now carry the local
  UTC offset.
- `gradus --json` no longer reports a stale snapshot or an ended usage cycle as ok.

### Removed

- The DEBUG-only CloudKit spike and schema-gate launch modes (`--cloudkit-spike`,
  `--t1-7-gate`, `--t2-5-schema-gate`) in the Mac and iOS apps.
- Xcode Cloud validation: the `GradusMacCloud` scheme and the hosted-runner
  snapshot and source-root branches in the test targets. The local gate is the
  only validation path.

**TestFlight focus**

- On Mac and iPhone/iPad, opt in to each alert kind separately and verify both
  new Codex banked reset credit and usage-window refill alerts.
- Test denied notification permission, requesting permission again, and the
  recovery path.
- On Mac and iPhone/iPad, check the Mistral card's two bars (API and Vibe)
  and that it is marked exhausted only when both allowances are.
- Set the Warning Threshold (points behind pace) and the "Include 5-hour
  refills" toggle, and confirm the new iPhone/iPad Settings order.
- Confirm Codex (Spark) is gone everywhere and the Cursor "Credit" line shows
  only the on-demand limit.

## [1.10.3] - 2026-09-05

### Fixed

- Carries the Cursor independent-pool correction and supersedes the uploaded
  but unassigned 1.10.2 candidate after release-adapter reconciliation was
  repaired.

**TestFlight focus**

- Confirm Cursor remains active when Auto/Composer is depleted and API usage
  remains available.
- Confirm Cursor appears exhausted when both pools are depleted.

## [1.10.2] - 2026-09-05

### Fixed

- Cursor is no longer reported exhausted while either its Auto/Composer or API
  pool still has capacity.

**TestFlight focus**

- Confirm Cursor remains active when Auto/Composer is depleted and API usage
  remains available.
- Confirm Cursor appears exhausted when both pools are depleted.

## [1.10.1] - 2026-08-29

### Fixed

- Clarified widget sizing and removed the normal Settings Explore Sample path.

**TestFlight focus**

- In the iOS widget gallery, select the actual small and medium Gradus widgets
  and confirm each renders the expected provider layout.
- Filter providers in Settings and confirm the widget follows that filtering.

## [1.10.0] - 2026-08-29

### Added

- Provider cards show optional account credits when a provider reports them,
  including Codex and Claude-compatible data without inventing unavailable
  balances.
- Settings can exclude selected providers from widgets without hiding them from
  the Gradus dashboard.
- A medium Home Screen widget shows up to three eligible providers, ranked by
  urgency, alongside the existing single-provider small widget.

**TestFlight focus**

- Confirm available credits match the provider source and providers without a
  reported balance do not show a fabricated value.
- Exclude and restore providers in Settings, then confirm the widget updates
  while the dashboard remains unchanged.
- Add both small and medium widgets; confirm the small widget shows one urgent
  provider and the medium widget shows up to three in the expected order.

## [1.9.0] - 2026-08-23

### Added

- A small iPhone/iPad Home Screen widget shows the most urgent provider usage
  window, remaining percentage, reset time, and age of the phone's last sync.
  Tapping it opens Gradus. Empty or unavailable data directs the user back to
  the app without exposing stale or sample usage.

**TestFlight focus**

- Add the small Gradus widget after opening the app once and confirm its
  provider, percentage, reset, and sync age match the dashboard's live data.
- Confirm the widget remains readable in light/dark mode and larger text, and
  that tapping it opens the Gradus dashboard.

## [1.8.1] - 2026-08-19

### Added

- iPhone and iPad dashboard and provider-detail cards now show a quantitative
  pace figure (for example "12% ahead") below each window's bar, matching the
  Mac menu bar and terminal dashboard.

### Fixed

- On iPad, Automatic density picked the richest layout that fit compact
  width first, then never widened further in landscape — leaving roughly
  half the screen unused. It now picks the richest rung the available width
  supports and that rung's own maximum column count.

**TestFlight focus**

- On iPad, rotate to landscape with Automatic density selected and confirm
  cards use the full width instead of stopping at a narrow column count.
- On the dashboard and provider detail screens, confirm each window shows a
  pace percentage under its bar, and that it matches the Mac menu bar for the
  same account.

## [1.8.0] - 2026-08-17

### Added

- Mac Settings now shows recently active iPhone and iPad consumers, using
  short-lived private presence records so stale devices disappear automatically.

- A new "Codex (Spark)" card tracks a separate weekly quota bucket on your
  Codex account, alongside the existing Codex card. It shows its own
  remaining percentage, reset time, and pace, independent of Codex's own
  weekly window — no separate sign-in is needed.

- A device-relative card-size slider on iPad widths that can form multiple
  columns, under Settings → Local Display. Automatic is explicit; while it is
  selected, the manual slider is disabled. Small is at the left and uses more
  columns, while Large is at the right and uses fewer. One-column devices show
  Automatic only rather than an inert slider. Every position shows every
  provider window, and the choice is stored per device like sort order and the
  exhausted-provider toggle. Existing column-count preferences are migrated
  without changing their layout.

### Fixed

- Provider refresh failures on iPhone and iPad now use actionable language
  instead of exposing raw HTTP status codes.

- The terminal dashboard again restores the separate Antigravity Claude and
  Codex Spark quota buckets from the canonical snapshot without extra provider calls.

- If you declined notification permission — or turned Gradus' notifications off
  in iOS Settings later — the app's own Notifications toggle still showed "on"
  and gave no hint that nothing would ever appear. Settings now says so, and
  offers a button that takes you straight to the right place in iOS Settings.
  It appears right away if you decline the permission prompt on first launch,
  and clears itself as soon as you come back. Note that turning notifications
  off at the iOS level does not stop syncing: the wording says so, because
  those are genuinely separate.

- The Mac menu bar, the iPhone's "N low" badge, and push notifications now agree
  on which providers need attention. They used two different rules against the
  same data: the Mac asked whether a provider's *worst* window was in trouble,
  the phone asked whether *any* window was, and with no pace data one of them
  fell back to a percentage ramp the other ignored. A provider could show a red
  bar on the phone and nothing in the menu bar, off the same sync.

- Usage percentages no longer truncate at large text sizes. A full provider cannot
  read as nearly exhausted because its percent column ran out of room.

- The terminal dashboard's Codex `5h` row briefly showed as `n/a` instead of
  disappearing when OpenAI's API doesn't report that window (which it hasn't
  since 2026-07). It's hidden again until OpenAI restores the window, matching
  how the new Codex (Spark) `sp1w` row already behaves.

**TestFlight focus**

- On iPad, confirm Automatic disables the manual slider; turn it off and move
  Small to Large, confirming columns and cards change without losing a provider
  window. On iPhone, confirm Settings shows Automatic · 1 column with no manual
  slider.
- Confirm the selected position survives quitting and reopening the app, and is
  stored separately on each device.
- At large text sizes, confirm every displayed percentage remains fully legible.
- Confirm the low-provider count in the iPhone badge matches what the Mac menu
  bar shows at the same moment.

## [1.6.0] - 2026-08-05

The iPhone half of the layout 1.5.0 shipped on iPad. Same artifact, same
version: an iPhone-only or iPad-only release is not a thing (INV-12).

### Changed

- iPhone now uses the same dense layout the iPad got in 1.5.0: every provider
  and every one of its usage windows visible at once, with a bar per window.
  Previously the phone showed a single enlarged "hero" provider and one window
  each for the rest, so seeing a provider's other windows meant opening it.
  The same account could read as healthy on the phone and not on the tablet.
- The four-line connected-computer card at the top of the iPhone screen is
  replaced by the one-line sync status ("synced 5m ago · dm5mbp") already used
  on iPad. The full computer, user, and publish-time detail remains in
  Settings under "Connected Computer".

### Removed

- The per-provider window badges that let you choose which window the main bar
  tracked are gone from the iPhone, along with the enlarged hero provider and
  the separate "Exhausted" section at the bottom. All of these existed to work
  around showing one window per provider; with every window on screen there is
  no longer a window to choose, and an exhausted provider reads as a card whose
  bars are all red, still sorted last.

**TestFlight focus**

- On iPhone, confirm every provider and every window is visible with a bar
  each, and that the list is more compact than before rather than less.
- Confirm tapping a provider still opens its detail view.
- Confirm iPhone and iPad now show the same information, differing only in
  column count and the per-row reset time.
- Confirm the sync status line at the top names the publishing Mac, and that
  Settings still shows the full connected-computer detail.

## [1.5.0] - 2026-08-05

First three-component version on this train. The build number is allocated at
upload time and recorded in `HISTORY.md`, not here.

### Added

- iPad now uses a dense two- or three-column layout that shows every provider
  and every usage window at once, with a bar per window. Previously the iPad
  reused the iPhone list, so seeing a provider's other windows meant opening
  each provider in turn and scrolling.
- The iPad header carries a one-line sync status ("synced 5m ago · dm5mbp") in
  place of the four-line connected-computer card.

### Changed

- Usage colors now reflect **pace** rather than percentage remaining, on both
  the Mac and iOS. A window that is 72% full but being spent far faster than
  its reset window now reads red, and a window down to 3% but comfortably
  ahead of pace reads green. Windows with no pace data keep the old
  percentage-based coloring.

### Fixed

- A window sitting at exactly 0.5% is no longer reported as depleted; it
  displays as 1% remaining and is still counted as spendable.

**TestFlight focus**

- On iPad, confirm all providers and all of their windows are visible without
  scrolling, in both portrait and landscape.
- Tap a provider card on iPad and confirm it opens that provider's detail view.
- Confirm a nearly-empty provider that is ahead of pace is not colored red, and
  that a fuller provider being spent too fast is.
- Confirm the iPhone layout is unchanged by this release.

## Legacy version and build history

### 1.4 (10) — 2026-08-04

#### Fixed

- Hardened the Home Screen badge reset so stale notification counts are cleared
  through UserNotifications as well as the legacy application badge property.

**TestFlight focus**

- Confirm opening Gradus or returning to it clears any stale Home Screen badge.

### 1.4 (9) — 2026-08-04

#### Fixed

- The main usage bar now follows the current worst bucket by default; tapping
  an alternate bucket badge explicitly selects it and keeps that choice across
  syncs until the bucket disappears.
- Hardened pace-marker and reset rendering so malformed provider metadata cannot
  crash the dashboard or strip the bar's signal coloring.

**TestFlight focus**

- Confirm the main bar changes when an alternate bucket badge is tapped.
- Confirm an unselected provider follows whichever valid bucket is currently
  worst after a refresh.
- Confirm the connected Mac card, compact exhausted section, and red pace
  marker remain visible.

### 1.4 (8) — 2026-08-04

#### Fixed

- Fixed the connected-computer card to show the current publishing Mac, local
  user, and friendly publish time.
- Added enough clearance between the usage bar's extended pace marker and its
  alternate-window badges to prevent visual overlap while preserving the
  compact provider spacing.

**TestFlight focus**

- Confirm the Connected Mac card shows the current computer and user.
- Tap an alternate-window badge and confirm it sits below, rather than on top
  of, the usage bar.
- Confirm the red pace marker remains visible and the provider list stays
  compact.

### 1.4 (7) — 2026-08-04

#### Fixed

- Added a connected-computer card and matching Settings rows showing the Mac
  name and short local username that most recently published the dashboard.
- Cleared the app-icon badge at launch, foreground entry, and activation so a
  stale badge from an earlier build cannot remain on the Home Screen.
- Added the selected bucket label to every main usage bar, reduced provider-row
  vertical padding, and kept exhausted providers in the compact bottom group.
- Made the expected-pace marker thicker and taller across TUI, Mac, and iOS,
  and replaced raw reset ISO strings with friendly local dates and times.

**TestFlight focus**

- Confirm the connected Mac card shows the current computer and user.
- Verify the Home Screen badge disappears after opening or returning to
  Gradus.
- Confirm every main bar has a bucket label, the red pace marker is obvious,
  and reset text reads like “Today 10:00 PM” or “Tomorrow 7:30 AM”.
- Confirm the tighter provider list shows more active providers per screen.

### 1.4 (6) — 2026-08-04

#### Fixed

- Active providers are sorted first; exhausted providers are grouped compactly
  at the bottom and can be hidden from Settings.
- Bucket badges select the window shown by a provider's main usage bar, with a
  safe fallback when a synced window disappears.
- The expected-pace redline is now shown consistently in the TUI, Mac app, and
  iOS app when pace data is valid.
- Removed the unexplained cyan card borders and fixed the compact navigation
  path that could lead back to a blank screen.
- Replaced the placeholder iOS icon with the supplied Zero Delta signal-ramp
  artwork.
- A stale home-screen badge clears when the app becomes active, and repeated
  ordinary sync updates no longer repeat warning notifications.

**TestFlight focus**

- Check sorting and the Show exhausted setting on iPhone and iPad.
- Tap each provider's bucket badges and confirm the headline bar changes.
- Confirm the redline is visible when pace data is present and absent when it
  is not.
- Confirm a Mac publish syncs normally without duplicate warning notifications.

### 1.3 (5) — 2026-08-04

#### Fixed

- Improved Mac-to-iOS sync handoff and reduced repeated warning notifications
  during ordinary usage updates.

**TestFlight focus**

- Confirm that a Mac publish reaches the iPhone and iPad, and that a warning
  notification appears once per warning episode.
