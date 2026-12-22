import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import SwiftUI
import Testing
import UIKit

@MainActor
private final class SuspendingRefreshFetcher: CloudFetcher {
    private(set) var fetchCount = 0
    private var fetchStartedContinuation: CheckedContinuation<Void, Never>?
    private var fetchReleaseContinuation: CheckedContinuation<[ProviderStatus], Error>?
    private let result: [ProviderStatus]

    init(result: [ProviderStatus]) {
        self.result = result
    }

    func fetchAll() async throws -> [ProviderStatus] {
        fetchCount += 1
        fetchStartedContinuation?.resume()
        fetchStartedContinuation = nil
        return try await withCheckedThrowingContinuation { continuation in
            fetchReleaseContinuation = continuation
        }
    }

    func waitUntilFetchStarted() async {
        guard fetchCount == 0 else { return }
        await withCheckedContinuation { continuation in
            fetchStartedContinuation = continuation
        }
    }

    func completeFetch() {
        fetchReleaseContinuation?.resume(returning: result)
        fetchReleaseContinuation = nil
    }
}

private struct MotifRGB {
    let red: Double
    let green: Double
    let blue: Double
}

private func motifRGB(_ color: Color) -> MotifRGB {
    let uiColor = UIColor(color)
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var alpha: CGFloat = 0
    uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    return MotifRGB(red: Double(red), green: Double(green), blue: Double(blue))
}

private func expectMotifColor(
    _ actual: Color,
    equals expected: Color,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let lhs = motifRGB(actual)
    let rhs = motifRGB(expected)
    #expect(abs(lhs.red - rhs.red) < 0.001, sourceLocation: sourceLocation)
    #expect(abs(lhs.green - rhs.green) < 0.001, sourceLocation: sourceLocation)
    #expect(abs(lhs.blue - rhs.blue) < 0.001, sourceLocation: sourceLocation)
}

@Suite("Gradus motif tests")
struct MotifTests {
    @Test func waitingDotRailsMotionMathsMatchApprovedSpec() {
        let origin = Date(timeIntervalSince1970: 0)
        #expect(WaitingDotRailsView.FrameState.settled == WaitingDotRailsView.frameState(at: origin, origin: origin))

        let at0 = WaitingDotRailsView.frameState(atElapsedSeconds: 0)
        #expect(at0.railIndex == 0)
        #expect(abs(at0.dotCenter.x - 10) < 0.0001)
        #expect(abs(at0.dotCenter.y - 17) < 0.0001)

        let at900 = WaitingDotRailsView.frameState(atElapsedSeconds: 0.9)
        #expect(at900.railIndex == 0)
        #expect(abs(at900.dotCenter.x - 32) < 0.0001)
        #expect(abs(at900.dotCenter.y - 17) < 0.0001)

        let at1799 = WaitingDotRailsView.frameState(atElapsedSeconds: 1.799)
        #expect(at1799.railIndex == 0)
        #expect(abs(at1799.dotCenter.x - (10 + 44 * (1799.0 / 1800.0))) < 0.0001)
        #expect(abs(at1799.dotCenter.y - 17) < 0.0001)

        // Instant jump to middle rail at 1800 ms.
        let at1800 = WaitingDotRailsView.frameState(atElapsedSeconds: 1.8)
        #expect(at1800.railIndex == 1)
        #expect(abs(at1800.dotCenter.x - 10) < 0.0001)
        #expect(abs(at1800.dotCenter.y - 32) < 0.0001)

        let at2700 = WaitingDotRailsView.frameState(atElapsedSeconds: 2.7)
        #expect(at2700.railIndex == 1)
        #expect(abs(at2700.dotCenter.x - 32) < 0.0001)
        #expect(abs(at2700.dotCenter.y - 32) < 0.0001)

        // Instant jump to bottom rail at 3600 ms.
        let at3600 = WaitingDotRailsView.frameState(atElapsedSeconds: 3.6)
        #expect(at3600.railIndex == 2)
        #expect(abs(at3600.dotCenter.x - 10) < 0.0001)
        #expect(abs(at3600.dotCenter.y - 47) < 0.0001)

        let at4500 = WaitingDotRailsView.frameState(atElapsedSeconds: 4.5)
        #expect(at4500.railIndex == 2)
        #expect(abs(at4500.dotCenter.x - 32) < 0.0001)
        #expect(abs(at4500.dotCenter.y - 47) < 0.0001)

        // Loop wraps cleanly at 5400 ms and for negative offsets.
        let at5400 = WaitingDotRailsView.frameState(atElapsedSeconds: 5.4)
        #expect(at5400.railIndex == 0)
        #expect(abs(at5400.dotCenter.x - 10) < 0.0001)
        #expect(abs(at5400.dotCenter.y - 17) < 0.0001)

        let atNegative = WaitingDotRailsView.frameState(atElapsedSeconds: -1.8)
        #expect(atNegative.railIndex == 2)
        #expect(abs(atNegative.dotCenter.x - 10) < 0.0001)
        #expect(abs(atNegative.dotCenter.y - 47) < 0.0001)
    }

    @Test func loadingThreeRailsMotionMathsMatchApprovedSpec() {
        // Fixed rail fractions never change across the cycle.
        #expect(LoadingThreeRailsView.railFractions.count == 3)
        #expect(abs(LoadingThreeRailsView.railFractions[0] - 1.0) < 0.0001)
        #expect(abs(LoadingThreeRailsView.railFractions[1] - (2.0 / 3.0)) < 0.0001)
        #expect(abs(LoadingThreeRailsView.railFractions[2] - (1.0 / 3.0)) < 0.0001)

        let at0 = LoadingThreeRailsView.frameState(atElapsedSeconds: 0)
        #expect(at0 == .settled)
        #expect(abs(at0.dashOffset - 0) < 0.0001)
        #expect(abs(at0.dashPhase - 0) < 0.0001)
        #expect(abs(at0.opacity - 0.56) < 0.0001)

        let at400 = LoadingThreeRailsView.frameState(atElapsedSeconds: 0.4)
        #expect(abs(at400.dashOffset - -13) < 0.0001)
        #expect(abs(at400.dashPhase - 39) < 0.0001)
        #expect(abs(at400.opacity - 0.52) < 0.0001)

        let at900 = LoadingThreeRailsView.frameState(atElapsedSeconds: 0.9)
        #expect(abs(at900.dashOffset - -29.25) < 0.0001)
        #expect(abs(at900.dashPhase - 22.75) < 0.0001)
        #expect(abs(at900.opacity - 0.47) < 0.0001)

        // Loop wraps cleanly at 1600 ms and for negative offsets.
        let at1600 = LoadingThreeRailsView.frameState(atElapsedSeconds: 1.6)
        #expect(abs(at1600.dashOffset - 0) < 0.0001)
        #expect(abs(at1600.dashPhase - 0) < 0.0001)
        #expect(abs(at1600.opacity - 0.56) < 0.0001)

        let atNegative = LoadingThreeRailsView.frameState(atElapsedSeconds: -0.4)
        #expect(abs(atNegative.dashOffset - -39) < 0.0001)
        #expect(abs(atNegative.dashPhase - 13) < 0.0001)
        #expect(abs(atNegative.opacity - 0.44) < 0.0001)
    }

    @Test func timelineModeSettlesUnderReduceMotionOrInactiveScene() {
        let injected = Date(timeIntervalSince1970: 1.8)

        // Reduce Motion always draws the settled frame with no timeline.
        #expect(MotifTimelineMode.resolve(reduceMotion: true, scenePhase: .active, fixedDate: nil) == .settled)
        #expect(MotifTimelineMode.resolve(reduceMotion: true, scenePhase: .active, fixedDate: injected) == .settled)
        #expect(MotifTimelineMode.resolve(reduceMotion: true, scenePhase: .background, fixedDate: nil) == .settled)

        // Outside an active scene, live views settle with no timeline.
        #expect(MotifTimelineMode.resolve(reduceMotion: false, scenePhase: .inactive, fixedDate: nil) == .settled)
        #expect(MotifTimelineMode.resolve(reduceMotion: false, scenePhase: .background, fixedDate: nil) == .settled)

        // Active scene without Reduce Motion animates live.
        #expect(MotifTimelineMode.resolve(reduceMotion: false, scenePhase: .active, fixedDate: nil) == .live)

        // Explicit injected date drives deterministic frame checks without Reduce Motion.
        #expect(
            MotifTimelineMode.resolve(reduceMotion: false, scenePhase: .background, fixedDate: injected)
                == .fixed(injected)
        )
    }

    @MainActor
    @Test func motifColorsMatchApprovedDarkAndLightPalettes() {
        expectMotifColor(WaitingDotRailsView.trackColor(for: .dark), equals: Color(hex: 0x808080))
        expectMotifColor(WaitingDotRailsView.trackColor(for: .light), equals: Color(hex: 0xB7BDC2))
        expectMotifColor(WaitingDotRailsView.dotColor(for: .dark), equals: SignalColor.forLevel(.green))
        expectMotifColor(WaitingDotRailsView.dotColor(for: .light), equals: Color(hex: 0x0F7B3F))

        expectMotifColor(LoadingThreeRailsView.trackColor(for: .dark), equals: Color(hex: 0x4E4E4E))
        expectMotifColor(LoadingThreeRailsView.trackColor(for: .light), equals: Color(hex: 0xDFE3E6))
        expectMotifColor(LoadingThreeRailsView.baseColor(for: .dark), equals: SignalColor.forLevel(.green))
        expectMotifColor(LoadingThreeRailsView.baseColor(for: .light), equals: Color(hex: 0x0F7B3F))
        expectMotifColor(LoadingThreeRailsView.sheenColor(for: .dark), equals: Color(hex: 0xE4E4E4))
        expectMotifColor(LoadingThreeRailsView.sheenColor(for: .light), equals: Color(hex: 0x141419))
    }

    @MainActor
    @Test func spokenLabelsPreserveIdentifiersAndNeverAnnouncePercentages() {
        #expect(EmptyStateView.checkingICloudAccessibilityIdentifier == "icloud-account-discovery-status")
        #expect(EmptyStateView.checkingICloudAccessibilityLabel == "Checking iCloud")
        #expect(DashboardContent.refreshButtonAccessibilityIdentifier == "refresh-button")
        #expect(DashboardContent.refreshButtonAccessibilityLabel == "Refresh")

        // Default embedded placements are decorative (hidden from accessibility).
        #expect(LoadingThreeRailsView().accessibilityLabelText == nil)
        #expect(WaitingDotRailsView().accessibilityLabelText == nil)

        // No motif spoken label announces a percentage.
        for label in [
            EmptyStateView.checkingICloudAccessibilityLabel,
            LoadingThreeRailsView.standaloneAccessibilityLabel,
            WaitingDotRailsView.standaloneAccessibilityLabel,
            DashboardContent.refreshButtonAccessibilityLabel
        ] {
            #expect(!label.contains("%"))
            #expect(!label.localizedCaseInsensitiveContains("percent"))
        }
    }

    @MainActor
    @Test func refreshTemplateAssetLoadsAndKeeps44ptTapTargetInIconButton() throws {
        let image = try #require(
            UIImage(named: Icon.refreshAssetName, in: Bundle(for: AppDelegate.self), compatibleWith: nil),
            "Missing refresh template asset in GradusiOS asset catalog"
        )
        #expect(image.renderingMode == .alwaysTemplate)

        let button = IconButton(Icon.refresh, glyphSize: DashboardContent.refreshGlyphSize) {}
        let controller = UIHostingController(rootView: button)
        let size = controller.sizeThatFits(in: CGSize(width: 1000, height: 1000))
        #expect(size.width >= 44)
        #expect(size.height >= 44)
    }

    @MainActor
    @Test func refreshButtonIsHiddenOnEveryEmptyStateAndInSampleMode() {
        let populated = makeViewModel(providers: dashboardSampleProviders())
        let liveDashboard = DashboardContent(
            viewModel: populated,
            now: dashboardSnapshotFixedNow,
            layout: .denseSingleColumn
        )
        #expect(populated.emptyState == nil)
        #expect(liveDashboard.showsRefreshButton)

        let sampleDashboard = DashboardContent(
            viewModel: populated,
            now: dashboardSnapshotFixedNow,
            layout: .denseSingleColumn,
            isSampleMode: true
        )
        #expect(!sampleDashboard.showsRefreshButton)

        let emptyViewModel = makeViewModel(providers: [], test: "\(#function).empty")

        // `.checkingICloud`
        emptyViewModel.iCloudAvailability = .checkingICloud
        #expect(emptyViewModel.emptyState == .checkingICloud)
        #expect(!DashboardContent(viewModel: emptyViewModel, now: dashboardSnapshotFixedNow).showsRefreshButton)

        // `.tryAgain`
        emptyViewModel.iCloudAvailability = .tryAgain
        #expect(emptyViewModel.emptyState == .tryAgain)
        #expect(!DashboardContent(viewModel: emptyViewModel, now: dashboardSnapshotFixedNow).showsRefreshButton)

        // `.notSignedIn`
        emptyViewModel.iCloudAvailability = .noAccount
        #expect(emptyViewModel.emptyState == .notSignedIn)
        #expect(!DashboardContent(viewModel: emptyViewModel, now: dashboardSnapshotFixedNow).showsRefreshButton)

        // `.restricted`
        emptyViewModel.iCloudAvailability = .restricted
        #expect(emptyViewModel.emptyState == .restricted)
        #expect(!DashboardContent(viewModel: emptyViewModel, now: dashboardSnapshotFixedNow).showsRefreshButton)

        // `.waitingForFirstPublish`
        emptyViewModel.iCloudAvailability = .available
        emptyViewModel.syncEnabled = true
        #expect(emptyViewModel.emptyState == .waitingForFirstPublish)
        #expect(!DashboardContent(viewModel: emptyViewModel, now: dashboardSnapshotFixedNow).showsRefreshButton)

        // `.awaitingConfirmation`
        emptyViewModel.syncEnabled = false
        #expect(emptyViewModel.emptyState == .awaitingConfirmation)
        #expect(!DashboardContent(viewModel: emptyViewModel, now: dashboardSnapshotFixedNow).showsRefreshButton)
    }

    @MainActor
    @Test func refreshButtonIsDisabledWhileRefreshingAndPreventsStackedTaps() async throws {
        let providers = dashboardSampleProviders()
        let fetcher = SuspendingRefreshFetcher(result: providers)
        let cache = syncTempCache()
        try? cache.saveCachedStatuses(providers, syncedAt: dashboardSnapshotFixedNow)
        let defaults = try #require(scratchDefaults("motif-refresh", #function))
        let viewModel = DashboardViewModel(
            cache: cache,
            fetcher: fetcher,
            initialAccountStatus: .available,
            userDefaults: defaults
        )
        let dashboard = DashboardContent(
            viewModel: viewModel,
            now: dashboardSnapshotFixedNow,
            layout: .denseSingleColumn
        )

        #expect(dashboard.showsRefreshButton)
        #expect(!dashboard.isRefreshButtonDisabled)

        let firstTask = viewModel.startDashboardRefresh()
        #expect(firstTask != nil)
        // Disabled immediately on tap so rapid taps cannot stack.
        #expect(viewModel.isRefreshDisabled)
        #expect(dashboard.isRefreshButtonDisabled)
        #expect(viewModel.startDashboardRefresh() == nil)

        await fetcher.waitUntilFetchStarted()
        #expect(fetcher.fetchCount == 1)
        #expect(viewModel.isSyncing)
        #expect(dashboard.isRefreshButtonDisabled)
        #expect(viewModel.startDashboardRefresh() == nil)

        fetcher.completeFetch()
        let succeeded = await firstTask?.value
        #expect(succeeded == true)
        #expect(fetcher.fetchCount == 1)
        #expect(!viewModel.isRefreshDisabled)
        #expect(!dashboard.isRefreshButtonDisabled)

        // Also disabled whenever another sync path sets `isSyncing`.
        viewModel.isSyncing = true
        #expect(dashboard.isRefreshButtonDisabled)
        viewModel.isSyncing = false
        #expect(!dashboard.isRefreshButtonDisabled)
    }
}
