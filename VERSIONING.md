# Gradus app versioning

This is the normative versioning policy for Gradus. It separates the product
version a user sees from the build identifier Apple requires for app bundles.

## The two Apple identifiers

| Setting | Meaning | Example | Rule |
| --- | --- | --- | --- |
| `MARKETING_VERSION` / `CFBundleShortVersionString` | Product release version | `1.4.1` | Semantic version; changes only when the product release changes |
| `CURRENT_PROJECT_VERSION` / `CFBundleVersion` | Apple build identifier | `10` | Monotonically increasing integer; every new build/install needs a new value |

A build is read as `1.4.1 (10)`: product version `1.4.1`, build `10`. The
build number is not the patch component and must never be rendered as
`1.4.10`.

The `1.4` builds, including builds 8-10, are historical records. Do not rewrite
already-installed versions. Product-version bumps use three components, such as
`1.4.1`.

## Semantic version rules

- **Patch** (`1.4.1`): bug fixes, small UI corrections, accessibility fixes,
  and behavior-preserving polish.
- **Minor** (`1.5.0`): a new user-facing feature, workflow, screen, or
  coordinated Mac/iOS feature group that remains compatible with existing
  data and users.
- **Major** (`2.0.0`): a breaking snapshot/CloudKit contract, migration,
  incompatible user workflow, or other change requiring an upgrade boundary.

Snapshot and CloudKit schema versions remain separate technical contract
versions. A schema change does not automatically determine the marketing
version; classify the user-visible impact using the rules above and coordinate
the producer/consumer release under `RELEASE_CHECKLIST.md`.

## Release-train and log rules

1. Choose the semantic product version before the local gate starts.
2. Create one user-facing `CHANGELOG.md` entry per semantic product version.
3. Record individual build attempts, superseded builds, and the reason for any
   reinstall in local `HISTORY.md`, not as duplicate semantic releases in
   `CHANGELOG.md`.
4. A second build with the same marketing version is allowed only for a
   release-blocking correction or a failed/superseded build. It remains the
   same release train and is labeled by build number only.
5. Small non-blocking changes wait for the next patch release instead of
   creating another immediate build. "Small non-blocking" means
   cosmetic/non-functional -- it does not mean iOS-visible changes go
   unshipped. A change that alters what the iOS app shows or does (a bug fix,
   a UI correction, a new feature) is not done until it has a semantic
   version bump (patch at minimum, per the rules above) and a new build. This
   rule governs batching *trivial* tweaks into that release; it is not a
   default to skip releasing shipped code altogether. If the change is coupled
   (see "Coupled platform releases" below), bump both targets.
6. A build is not prepared or installed until its code, documentation, review,
   and required producer/consumer verification are complete.
7. Gradus ships by local installation. There is no upload or store-submission
   pipeline; the checked-in build number is bumped by hand together with the
   product version and is never reused.

## Coupled platform releases

When an iOS feature consumes a Mac-published field, record, or behavior, the
Mac producer and iOS consumer share one semantic release train. Build and test
both, verify the Mac publish in the matching CloudKit environment, and build and
install the iOS artifact only after that evidence exists.

**GradusMac, GradusiOS, and GradusWidget carry the same `MARKETING_VERSION`.**
Sharing a release train means sharing its number: when a train ships coupled
behavior or widget updates, bump all three targets in `app/project.yml` to the
same semantic version in the same change.

**GradusWidget keeps `CURRENT_PROJECT_VERSION` build-number parity with
GradusiOS.** While Mac build numbers are independent, an embedded app extension
must carry the same `CFBundleVersion` as its containing app. Keep the
`GradusiOS` and `GradusWidget` build numbers equal in `app/project.yml`;
`app/test-gate-selfcheck.sh` enforces this parity with mutation tests.

The Mac is not exempt because it is installed locally. It sat at `0.1.0` through
the `1.5.0` train while containing that train's pace-ramp behavior, which made
its version string useless for the one question it exists to answer: whether an
installed copy has the coupled change. A producer whose version cannot be
compared to the consumer's defeats the point of a coupled release train.

Because the Mac is installed by local republish rather than by Apple, a bump
only reaches the running app when the bundle is rebuilt and swapped into
`/Applications`. Bump and rebuild together, or the repo and the menu bar
disagree.

The Mac version covers more than the menu bar. `Gradus.app` carries the
background agent, the credential bridge, and the frozen Python producer as nested
helpers, all sharing the wrapper's `CFBundleShortVersionString`/`CFBundleVersion`, so a
Mac bump is a statement about the whole refresh pipeline rather than the UI alone.
`app/install-mac-local.sh` prints the installed and incoming versions before it
swaps, and `app/build/gradus-mac-bundle-manifest.json` records them beside every
code item's identity -- that manifest, not the menu bar's About string, is what a
release record should cite.
