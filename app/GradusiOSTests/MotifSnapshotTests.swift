@testable import GradusiOS
import SnapshotTesting
import SwiftUI
import Testing
import UIKit

/// Snapshot tests for the shared animated loading and waiting motif views at
/// 64 pt: settled frames (light and dark, under Reduce Motion) plus
/// deterministic frame checks through an injected date.
///
/// Baselines are recorded only via `-D DASHBOARD_SNAPSHOT_RECORD`.
@MainActor
@Suite("Motif snapshot tests")
struct MotifSnapshotTests {
    private static let origin = Date(timeIntervalSince1970: 0)

    private func assertMotifSnapshot(
        _ view: some View,
        style: UIUserInterfaceStyle,
        testName: String = #function
    ) {
        assertIOSSnapshot(
            of: view.frame(width: 64, height: 64),
            as: .image(
                layout: .fixed(width: 64, height: 64),
                traits: UITraitCollection(userInterfaceStyle: style)
            ),
            record: dashboardSnapshotRecording,
            testName: testName
        )
    }

    // MARK: - Settled (Reduce Motion)

    @Test func loadingThreeRailsSettledLight() {
        assertMotifSnapshot(
            LoadingThreeRailsView(reduceMotion: true),
            style: .light
        )
    }

    @Test func loadingThreeRailsSettledDark() {
        assertMotifSnapshot(
            LoadingThreeRailsView(reduceMotion: true),
            style: .dark
        )
    }

    @Test func waitingDotRailsSettledLight() {
        assertMotifSnapshot(
            WaitingDotRailsView(reduceMotion: true),
            style: .light
        )
    }

    @Test func waitingDotRailsSettledDark() {
        assertMotifSnapshot(
            WaitingDotRailsView(reduceMotion: true),
            style: .dark
        )
    }

    // MARK: - Waiting frame checks (0, 1800, 3600 ms)

    @Test func waitingDotRailsFrame0msLight() {
        assertMotifSnapshot(
            WaitingDotRailsView(date: Self.origin, origin: Self.origin),
            style: .light
        )
    }

    @Test func waitingDotRailsFrame0msDark() {
        assertMotifSnapshot(
            WaitingDotRailsView(date: Self.origin, origin: Self.origin),
            style: .dark
        )
    }

    @Test func waitingDotRailsFrame1800msLight() {
        assertMotifSnapshot(
            WaitingDotRailsView(date: Self.origin.addingTimeInterval(1.8), origin: Self.origin),
            style: .light
        )
    }

    @Test func waitingDotRailsFrame1800msDark() {
        assertMotifSnapshot(
            WaitingDotRailsView(date: Self.origin.addingTimeInterval(1.8), origin: Self.origin),
            style: .dark
        )
    }

    @Test func waitingDotRailsFrame3600msLight() {
        assertMotifSnapshot(
            WaitingDotRailsView(date: Self.origin.addingTimeInterval(3.6), origin: Self.origin),
            style: .light
        )
    }

    @Test func waitingDotRailsFrame3600msDark() {
        assertMotifSnapshot(
            WaitingDotRailsView(date: Self.origin.addingTimeInterval(3.6), origin: Self.origin),
            style: .dark
        )
    }

    // MARK: - Loading frame checks (0, 900 ms)

    @Test func loadingThreeRailsFrame0msLight() {
        assertMotifSnapshot(
            LoadingThreeRailsView(date: Self.origin, origin: Self.origin),
            style: .light
        )
    }

    @Test func loadingThreeRailsFrame0msDark() {
        assertMotifSnapshot(
            LoadingThreeRailsView(date: Self.origin, origin: Self.origin),
            style: .dark
        )
    }

    @Test func loadingThreeRailsFrame900msLight() {
        assertMotifSnapshot(
            LoadingThreeRailsView(date: Self.origin.addingTimeInterval(0.9), origin: Self.origin),
            style: .light
        )
    }

    @Test func loadingThreeRailsFrame900msDark() {
        assertMotifSnapshot(
            LoadingThreeRailsView(date: Self.origin.addingTimeInterval(0.9), origin: Self.origin),
            style: .dark
        )
    }
}
