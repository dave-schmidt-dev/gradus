# Gradus release checklist

This is the release gate for changes that cross the GradusMac publisher,
GradusKit contract, and GradusiOS consumer.

The companion policies are [`VERSIONING.md`](VERSIONING.md) and
[`TESTING.md`](TESTING.md). The generalized Apple-development standard lives
in the shared `apple_developer` project under `RELEASE_STANDARDS.md`.

## App Store publication roadmap (planned; not submission-authorized)

The current release path is local install. Public App Store submission is a
later, human-authorized trigger. Gradus is free end-to-end: the Mac publisher
is not a paid prerequisite, and this version has no subscription or
In-App Purchase.

Before that trigger, the release owner must verify:

1. A normal Release `Explore Sample` path works on a clean iPhone/iPad install
   without GradusMac or pre-existing CloudKit data. It is labelled as sample
   data, exercises the normal dashboard, writes nothing to CloudKit, waits for
   live lifecycle work to quiesce before entry, suppresses remote pushes and
   notification registration while active, and has reset/exit paths from both
   the sample dashboard and its Settings variant.
2. The Antigravity card no longer reports a transient error during a healthy
   refresh cycle; a regression test and live health-window evidence exist.
3. The data-flow/security audit records each outbound data path, CloudKit
   permission, diagnostic/provider destination, retention/deletion behavior,
   credential boundary, and encryption classification.
4. Dead code, UI/gate coverage, public docs, local release evidence, and
   provider branding/claims are clean.
5. App Store Connect metadata and evidence are complete: screenshots, age
   rating, privacy policy and App Privacy answers, support/marketing URLs,
   export compliance, copyright, review contact/notes, and the selected signed
   build. See Apple's [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/),
   [App Privacy](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy),
   and [export-compliance overview](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance).
6. Physical-device acceptance: verify adding and removing the small widget
   (`systemSmall`) on a physical iOS device, confirming gallery presentation,
   placeholder, current usage projection, tap-to-open dashboard navigation,
   and clean widget removal.
7. Diagnostics: the sibling AppDiagnostics source dependency is pinned or
   replaced and its iOS 17 consumer floor passes the app checks; lifecycle-tail
   behavior (no shutdown hook exists) and production receipt trust are
   qualified, with unknown outcomes stated. Fetch success alone does not
   establish cache or token durability.

No item in this section submits an app; the final submission remains a separate
release-owner decision after the evidence is reviewed.

## Cross-platform compatibility gate (INV-9)

When a feature crosses the Mac publisher and iOS consumer, use INV-9's automated
producer-evidence gate; this checklist records release evidence but does not
duplicate that invariant's contract.

For a cross-platform release:

1. Identify the producer, consumer, and shared contract in the release notes.
2. Run the local gate (`app/test-gate.sh`), which binds the readiness manifest to
   the current and checked-tree source digests. Retain its passing local-gate
   proof as exact-source verification evidence; the `GradusMacUI` leg launches
   the exact locally built GradusMac app product.
3. Run the scripted CloudKit schema-parity check — no manual CloudKit Console
   comparison required:

   ```bash
   ~/Developer/Projects/apple_developer/integrations/cloudkit-producer-check \
     --container iCloud.com.zerodelta.gradus --team 4CJ49V6QHW \
     --app-ledger .release-state/cloudkit-ledger.log
   ```

   This fails closed if the Production schema is missing anything the
   Development schema carries — the same class of drift wwpis's identical
   check caught for the `cloudkit.share` record type on 2026-08-14 (see
   `apple_developer/integrations/cloudkit_ckdb.py` in the shared
   `apple_developer` project). It needs `CLOUDKIT_MANAGEMENT_TOKEN`; no BWS
   consumer is wired for gradus's container yet. Registering one is Red per
   `~/.agent/prompts/_shared/gar.md` (new broker consumer), so notify once with
   that exact request and keep going: run the check if the release owner has
   already supplied a token, otherwise waive it with a recorded reason in the
   release notes and proceed through the remaining gates rather than ending the
   turn on it. This checks schema shape only; it does not confirm a publish
   actually reached CloudKit (see step 4) and does not push or promote — use
   `apple_developer/integrations/cloudkit-dev-push` /
   `cloudkit-prod-promote` for that, never the CloudKit Console.
4. Build GradusMac with the entitlements for the CloudKit environment being
   exercised, launch that binary locally, and confirm it publishes the new
   contract/data.

   Read both logs when a publish looks wrong. `cloudd` reports what CloudKit did; GradusMac's own log
   reports what the app intended, and is the only place a *failed* save
   appears at all:

   ```
   /usr/bin/log show --predicate 'process == "cloudd"' --last 30m \
     --info --debug --style compact | grep -i gradus

   /usr/bin/log show --predicate 'subsystem == "com.zerodelta.gradus"' \
     --last 30m --info --debug --style compact
   ```

   From `cloudd`, expect `environment=Production`, `zoneName=GradusZone`, and
   one `was successfully saved to the server` line per provider record. From
   the app, expect a `publishing N of M provider(s)` line followed by
   `published N record(s) successfully` — and if anything failed, a
   `save failed for <provider>: <code name> (CKError <number>)` line per
   record (e.g. `save failed for Codex: zoneNotFound (CKError 26)`) plus a
   `publish incomplete` summary. A failure before any record result exists
   instead logs `cloud sync failed (operation <number>, error <code name>
   (CKError <number>))`. A publish that fails now says so; before
   2026-08-06 the app returned a bare failure count and `cloudd` showed only
   the records that worked.

   The line carries the code and nothing else on purpose — a `CKError`'s
   `userInfo` can hold the offending record and its fields, and that includes
   the usage data being published. If a code is not one the app has a name
   for, the line reads `unmappedCKErrorCode (CKError <number>)`; look the
   number up rather than assuming the publish path is broken.

   Three details are not optional: `/usr/bin/log` (in zsh, bare `log` is a
   shell builtin that fails with `too many arguments`), `--info --debug`
   (CloudKit logs at `info`; the default level filters it out), and **not**
   redirecting stderr to `/dev/null` — that combination silently produced "the
   app emits nothing" twice, and the wrong conclusion reached the docs both
   times.

   Warnings and errors are additionally mirrored to
   `~/Library/Logs/Gradus/GradusMac.log`, which outlives the unified log's
   retention. Read it when the release is being reviewed later than the
   `--last` window reaches. It contains release evidence only: the Mac test
   bundle is hosted inside a real GradusMac process, so the suite would
   otherwise append its own staged failures here, and it is redirected to a
   temporary directory instead (`GRADUS_MAC_LOG_DIR` overrides the location).
5. Record the matching Mac build, iOS build, schema state, and verification
   results in local `HISTORY.md`; keep the user-facing `CHANGELOG.md` limited
   to concise tester-facing notes.

A feature may ship on only one platform when the release notes explicitly
record that it has no producer/consumer or shared-contract dependency.

That exception is between Mac and iOS. It never applies between iPhone and
iPad: they are one artifact with one version, so there is no such thing as an
iPad-only or iPhone-only release (INV-12). A UI change lands on both size
classes in the same release, and the gate must exercise both destinations —
size-class-gated coverage that runs on only one is how a divergence stays
invisible. If a change genuinely cannot be expressed at one size class, say so
in the release notes as a limitation, not as a scope decision.

## Versioning gate

Use `MAJOR.MINOR.PATCH` for the product version. Treat Apple's build number as
an independent monotonically increasing build identifier. One semantic version
gets one user-facing changelog entry; superseded builds belong in local
`HISTORY.md`. Do not create a new build for a small, non-blocking tweak after a
build has already shipped; batch it into the next patch release. See
[`VERSIONING.md`](VERSIONING.md) for the full policy.

## Feature and UI testing gate

Every new feature and every new user-facing UI element must ship with automated
regression coverage in the same change:

1. Pure logic gets a unit/property test.
2. New SwiftUI appearance gets light/dark snapshot coverage for its important
   states.
3. New interactive behavior gets an XCUITest/XCUIAutomation workflow test
   using stable accessibility identifiers or labels.
4. Producer/consumer changes get tests on both sides plus a shared fixture or
   integration assertion.
5. New tests must be wired into the test target and pass through
   `app/test-gate.sh`; manual-only validation requires a documented exception.

The full testing matrix and exception rule are in [`TESTING.md`](TESTING.md).

## Mac single-bundle signing and audit gate

`Gradus.app` ships as one Developer-ID-signed bundle carrying three nested helpers:
`GradusRefreshAgent`, `GradusCredentialBridge.app`, and the frozen
`GradusRuntime.app`. `exportArchive` does **not** sign what a run script copies in, so
the export arrives with its entire frozen runtime ad-hoc. Every Mac install
therefore runs this gate.

1. `bash app/test-mac-bundle-structure.sh` and `bash app/test-install-mac-local.sh`
   — hermetic, no Apple tooling touched.
2. `cd app && ./install-mac-local.sh --dry-run` against this machine's real Developer
   ID identity. It archives, exports to `$TMPDIR/gradus-mac-export`, signs every code
   item deepest-first, audits, writes the manifest, and stops before `/Applications`.
   `codesign --deep` is never the signing algorithm; it appears only on the verify
   side.
3. Read `app/build/gradus-mac-bundle-manifest.json` and confirm, for every code item:
   `Developer ID Application: Zero Delta LLC (US) (4CJ49V6QHW)`, Team ID `4CJ49V6QHW`,
   hardened runtime on, and `arm64` + `x86_64`. A current build has 56 items.
4. Confirm the entitlement distribution *exactly*: six keys on `Contents/MacOS/Gradus`
   (`application-identifier`, `aps-environment`, `icloud-container-environment`,
   `icloud-container-identifiers`, `icloud-services`, `team-identifier`), one on
   `Contents/Helpers/GradusRefreshAgent`, and none on anything else. Two of the
   wrapper's six are injected by Xcode from the provisioning profile and are not in
   `GradusMacProduction.entitlements`; a build missing them is signed, hardened,
   timestamped, holds no extra privilege, and cannot reach CloudKit. A helper that has
   *gained* an iCloud entitlement is the mirror-image failure.
5. Execute the signed runtime — signature verification cannot tell you whether the
   hardened runtime broke the PyInstaller bootstrap. Run
   `Contents/Helpers/GradusRuntime.app` from the staged export under `env -i` with an
   isolated `HOME`, no Python on `PATH`, and the loader variables poisoned; require
   `--refresh-snapshot`, `--json`, and `--once` to succeed with no provider child
   inheriting a forbidden variable.
6. Preserve the dry-run log and the manifest under
   `.release-state/evidence/<slug>/`. `$TMPDIR` ages out and the next run's clean step
   deletes the manifest.

The export is staged outside the checkout because `~/Documents` is synced by the
iCloud Drive file provider, which re-stamps `com.apple.FinderInfo` onto `.app`
directories within about two seconds of it being cleared; `codesign` refuses such an
item and `ditto` would copy it into the zip sent to Apple. `GRADUS_EXPORT_ROOT`
overrides the staging root. The signer refuses any file-provider-managed destination
and has no override flag — if it refuses, move the destination, do not defeat it.

## Live signed-Keychain validation gate (human-executed)

Identity-bound Keychain ACLs cannot be exercised by an unsigned test binary, so
`app/test-gate.sh` stubs the `security` command and never touches a live Keychain
item. Before shipping a candidate that changes Claude or OpenCode Go
credential reads, the release owner runs this gate by hand against the signed,
installed candidate:

1. Install the signed candidate and confirm its Developer ID identity with
   `codesign -dv --verbose=4` before granting anything.
2. Run one refresh and confirm each Keychain-backed provider returns real windows
   without a Keychain prompt loop, using the fixed items `Claude Code-credentials`
   and `OpenCode Go`.
3. Confirm the reads stay read-only: no `add-generic-password` or
   `delete-generic-password`, no token refresh, and no write-back to the item.
4. Confirm a revoked or expired session fails closed with the actionable
   re-authentication message rather than a fabricated zero.
5. Record the result in `HISTORY.md`. A failure here blocks the release even when
   the automated gate is green.

This gate is deliberately separate from the automated suite; it is evidence a
signed binary produced, not something a unit test can assert.

## Live iOS background-sync physical verification gate (separately authorized)

Run this protocol only after the release owner authorizes signed-device
testing. Record the results privately against the candidate. Simulator runs
and automated gate receipts do not satisfy this check. Private diagnostic files (`sync-wake-history.json` and
`push-diagnostics.json`) must never be pasted into documentation, issues, or
release notes.

- [ ] **Verify the build.** On the signed physical iOS build, confirm the
  exact `CFBundleShortVersionString` and `CFBundleVersion`, confirm
  `UIBackgroundModes` includes `fetch` and `remote-notification`, and confirm
  `com.zerodelta.gradus.ios.refresh` is declared in the `GradusiOS` host app
  only. Confirm `GradusWidget.appex` declares no background modes, refresh
  identifiers, CloudKit, APS, network, or credential access.
- [ ] **Verify scheduling.** With live iCloud sync confirmed (not `Explore
  Sample` or unconfirmed sync) and active Mac CloudKit saves running, confirm
  scheduler submission of `com.zerodelta.gradus.ios.refresh` (earliest start 30
  minutes out, preserving earlier pending work). A submission alone proves
  nothing about delivery.
- [ ] **Observe delivery.** With no debugger attached and no intervening foreground
  open, compare actual Mac CloudKit save times against one natural silent push
  (20-second budget) and two natural scheduled `com.zerodelta.gradus.ios.refresh`
  deliveries (25-second budget), with one scheduled delivery recovering a Mac
  publication missed by push. Do not open Gradus between wakes merely to gather
  proof. If iOS grants no scheduled opportunity within 48 hours, record the
  scheduled-refresh lane as inconclusive rather than guaranteed or failed.
- [ ] **Check the saved data.** Compare GradusDiagnostics fetch attempts and
  on-disk cache timestamps with the private 35-UTC-day `sync-wake-history.json` summary
  (typed source, stage, and result counts and times, recent failure, and any
  24-hour or longer local-commit gap) and `push-diagnostics.json` (last 32 push
  events). Confirm scheduled reads skip only when
  the local successful receipt is under three minutes old while pushes still
  check, provider changes report only after a durable save, and neither file
  contains payloads, identifiers, tokens, account info, or raw errors.
- [ ] **Verify reopening.** On the next foreground open and pull-to-refresh
  (30-second zone-read window), confirm the dashboard header shows publication
  age from the latest Mac save rather than the last local check, confirm main
  app cards and `GradusWidget` match, and confirm no duplicate warning or reset
  alerts appear.

**Rollback.** For an undistributed change, revert the commit before preparing a
candidate. For a deployed build, ship a successor that stops scheduling new
requests, cancels only the owned `com.zerodelta.gradus.ios.refresh` identifier,
keeps an inert registered handler during transition, and retains the existing
local cache, CloudKit change tokens and diagnostics.
