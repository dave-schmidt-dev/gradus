import GradusKit
import XCTest

/// The dense layout's interactive coverage, on **both** size classes: every
/// window renders without a drill-in, and tapping a card pushes Provider
/// Detail.
///
/// This complements `DensityLayoutSnapshotTests`, which renders
/// `DashboardContent` with a layout passed in explicitly. That proves the
/// *layout* draws correctly but says nothing about whether the real app ever
/// selects it — the size-class derivation, the `NavigationStack`, and the
/// tap-to-push wiring are all outside a snapshot's reach. Only a launched app
/// exercises those.
///
/// Deliberately **not** gated on `userInterfaceIdiom == .pad`. It was, while
/// the dense grid rendered only at regular width; now that both size classes
/// use it (INV-12), running unskipped on the iPhone destination is what proves
/// the compact path actually reaches the same layout rather than merely being
/// configured to. A skip here would let the two size classes drift back apart
/// while the suite stayed green — which is exactly how they drifted the first
/// time.
///
/// The iPad destination in `test-gate.sh` still earns its place: it is the only
/// one where the adaptive column count resolves to more than one, so it is the
/// only destination that can catch a regression in multi-column layout.
final class DensityLayoutXCUITests: XCTestCase {
    /// A provider with three windows. Both layouts must show all three at
    /// once — that is the parity claim INV-12 makes, and the claim the
    /// superseded `StatTile` list failed by hiding all but one behind badges.
    private func seedJSON(
        publishedAt: Date = Date(),
        source: SyncSource? = nil
    ) throws -> String {
        /// Relative dates: a fixed reset passes, and the row then says so
        /// instead of showing its percentage.
        func iso(_ date: Date) -> String {
            ISO8601DateFormatter().string(from: date)
        }
        let providers = [
            ProviderStatus(
                providerName: "opencode",
                providerDisplayName: "OpenCode Go",
                ok: true,
                errorMessage: nil,
                windows: [
                    ProviderWindow(
                        id: "five_hour", percentLeft: 100, resetISO: iso(Date().addingTimeInterval(2 * 3600)),
                        windowHours: 5, paceDelta: 0.30
                    ),
                    ProviderWindow(
                        id: "weekly", percentLeft: 61, resetISO: iso(Date().addingTimeInterval(5 * 86400)),
                        windowHours: 168, paceDelta: -0.12
                    ),
                    ProviderWindow(
                        id: "monthly", percentLeft: 7, resetISO: iso(Date().addingTimeInterval(20 * 86400)),
                        windowHours: 720, paceDelta: -0.42
                    )
                ],
                data: [:],
                observedAt: iso(publishedAt),
                snapshotUpdatedAt: iso(publishedAt),
                publishedAt: publishedAt,
                syncSource: source
            ),
            ProviderStatus(
                providerName: "codex",
                providerDisplayName: "Codex",
                ok: true,
                errorMessage: nil,
                windows: [
                    ProviderWindow(
                        id: "weekly", percentLeft: 76, resetISO: iso(Date().addingTimeInterval(5 * 86400)),
                        windowHours: 168, paceDelta: -0.05
                    )
                ],
                data: [:],
                observedAt: iso(publishedAt),
                snapshotUpdatedAt: iso(publishedAt),
                publishedAt: publishedAt,
                syncSource: source
            )
        ]
        return try String(data: JSONEncoder().encode(providers), encoding: .utf8)!
    }

    func testDenseCardShowsEveryWindowAndPushesProviderDetail() throws {
        let app = XCUIApplication()
        app.launchEnvironment["GRADUS_UITEST_SEED_JSON"] = try seedJSON()
        app.launch()

        // Same two system dialogs `DashboardXCUITests` documents: the
        // notification-authorization prompt and the simulator's self-resurfacing
        // Apple Account verification nag. Poll rather than dismiss once.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func dismissKnownSystemDialogs() {
            for label in ["Allow", "Not Now"] {
                let button = springboard.buttons[label]
                if button.exists {
                    button.tap()
                }
            }
        }

        let card = app.otherElements["provider-card-opencode"]
        let deadline = Date().addingTimeInterval(20)
        var foundCard = false
        repeat {
            dismissKnownSystemDialogs()
            foundCard = card.waitForExistence(timeout: 1)
        } while !foundCard && Date() < deadline
        dismissKnownSystemDialogs()

        // The card identifier only exists in `ProviderDensityCard`, so finding
        // it proves the app chose `.denseGrid` on its own from the size class --
        // no test override involved.
        XCTAssertTrue(foundCard, "Dense provider card did not render on iPad")

        // `WindowRow` is `.accessibilityElement(children: .ignore)`, so its four
        // Text views collapse into one element carrying `spokenLabel`
        // ("Weekly, 61 percent remaining, resets ..."). Querying
        // `staticTexts["Weekly"]` would find nothing even when the row renders
        // correctly, so match on the label prefix instead.
        func rowExists(labeled prefix: String) -> Bool {
            let predicate = NSPredicate(format: "label BEGINSWITH %@", prefix)
            return card.descendants(matching: .any).matching(predicate).firstMatch.exists
        }

        XCTAssertTrue(rowExists(labeled: "5 Hour, 100 percent"), "5 Hour row missing")
        XCTAssertTrue(rowExists(labeled: "Weekly, 61 percent"), "Weekly row missing")
        // "7.0", not "7": below ten the spoken label carries a decimal, because
        // whole-number truncation would speak a live sub-1% window as "0
        // percent remaining" (2026-08-06). Values at or above ten are unchanged,
        // which is why only this row gained a decimal.
        XCTAssertTrue(rowExists(labeled: "Monthly, 7.0 percent"), "Monthly row missing")

        // `descendants(matching: .any)` is a broad query, and the three
        // assertions above would pass just as happily against a predicate that
        // matched everything. These two prove it actually discriminates: a
        // window this provider does not have, and the right window at the wrong
        // value, must both be absent.
        XCTAssertFalse(rowExists(labeled: "Monthly, 100 percent"), "row query matches windows that aren't there")
        XCTAssertFalse(rowExists(labeled: "Weekly, 62 percent"), "row query ignores the percentage")

        // The second provider is a peer card, not a badge or a drill-in.
        XCTAssertTrue(app.otherElements["provider-card-codex"].exists)

        card.tap()
        XCTAssertTrue(
            app.staticTexts["OpenCode Go"].waitForExistence(timeout: 5),
            "Tapping a dense card did not push Provider Detail"
        )
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.exists)
        app.navigationBars.buttons.firstMatch.tap()

        XCTAssertTrue(app.staticTexts["Gradus"].waitForExistence(timeout: 5))
        XCTAssertTrue(card.waitForExistence(timeout: 5))
    }

    func testOfflineRefreshKeepsStalePublicationAndCachedCards() throws {
        let app = XCUIApplication()
        let source = SyncSource(computerName: "test-mac", userName: "test")
        app.launchEnvironment["GRADUS_UITEST_FIXTURE"] = "temporary-retry"
        app.launchEnvironment["GRADUS_UITEST_SEED_JSON"] = try seedJSON(
            publishedAt: Date().addingTimeInterval(-482 * 3600 - 15 * 60),
            source: source
        )
        app.launch()

        let status = app.staticTexts["sync-status-line"]
        XCTAssertTrue(status.waitForExistence(timeout: 10), "Publication status did not render")
        XCTAssertTrue(
            status.label.localizedCaseInsensitiveContains("stale"), "The old publication was not labeled stale"
        )
        XCTAssertTrue(status.label.contains("482h"), "The header hid the Mac publication age")
        XCTAssertTrue(status.label.contains("test-mac"), "VoiceOver lost the publication source")
        XCTAssertFalse(
            status.label.contains("Couldn't refresh."), "A failed refresh appeared before the offline gesture"
        )
        XCTAssertTrue(app.buttons["settings-button"].exists, "Publication status displaced Settings")

        let card = app.otherElements["provider-card-opencode"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), "The seeded cached provider did not render")
        let dashboardScrollView = app.scrollViews.firstMatch
        XCTAssertTrue(dashboardScrollView.waitForExistence(timeout: 5), "Dashboard scroll view did not render")
        // A plain swipeDown() can stop short of the distance that starts a refresh.
        let pullStart = dashboardScrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
        let pullEnd = dashboardScrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        pullStart.press(forDuration: 0.1, thenDragTo: pullEnd, withVelocity: .slow, thenHoldForDuration: 0.3)

        let failedStatus = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Couldn't refresh.")
        ).firstMatch
        XCTAssertTrue(failedStatus.waitForExistence(timeout: 10), "Failed refresh was not exposed to VoiceOver")
        XCTAssertTrue(failedStatus.label.hasPrefix("Couldn't refresh."))
        XCTAssertTrue(
            status.label.localizedCaseInsensitiveContains("stale"), "Offline refresh hid the stale state"
        )
        XCTAssertTrue(status.label.contains("482h"), "Offline refresh replaced the publication age")
        XCTAssertTrue(card.exists, "Offline refresh removed the cached provider")
    }
}
