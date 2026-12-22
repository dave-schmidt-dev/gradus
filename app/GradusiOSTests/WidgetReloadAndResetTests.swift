import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

@MainActor
@Test func coldLaunchWithUndeterminedAccountStatusKeepsExistingWidgetFile() {
    let existing = WidgetSnapshot(
        phoneSyncDate: Date(timeIntervalSince1970: 1_787_483_600),
        providerName: "existing", providerDisplayName: "Existing", status: .ok
    )
    let store = RecordingWidgetStore()
    store.snapshot = existing
    let reloader = RecordingTimelineReloader()
    let cache = PublisherCacheStore(
        statuses: [publisherStatus("cached", percentLeft: 45)],
        syncedAt: Date(timeIntervalSince1970: 1_787_483_600)
    )
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let viewModel = DashboardViewModel(
        cache: cache, liveLifecycleGate: nil,
        widgetSnapshotPublisher: WidgetSnapshotPublisher(store: store, timelineReloader: reloader),
        initialAccountStatus: .couldNotDetermine, userDefaults: defaults
    )
    #expect(viewModel.accountStatus == .couldNotDetermine)
    #expect(store.snapshot == existing && reloader.reloadCount == 0)

    viewModel.updateAccountStatus(.noAccount)
    #expect(store.snapshot == nil && reloader.reloadCount == 1)
}

@MainActor
@Test func signedOutColdLaunchClearsExistingWidgetFile() {
    let store = RecordingWidgetStore()
    store.snapshot = WidgetSnapshot(
        phoneSyncDate: Date(timeIntervalSince1970: 1_787_483_600),
        providerName: "existing", providerDisplayName: "Existing", status: .ok
    )
    let reloader = RecordingTimelineReloader()
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let viewModel = DashboardViewModel(
        cache: PublisherCacheStore(), liveLifecycleGate: nil,
        widgetSnapshotPublisher: WidgetSnapshotPublisher(store: store, timelineReloader: reloader),
        initialAccountStatus: .noAccount, userDefaults: defaults
    )
    #expect(viewModel.accountStatus == .noAccount)
    #expect(store.snapshot == nil && reloader.reloadCount == 1)
}

@MainActor
@Test func widgetPublisherReloadsOnVisibleChangeOrAfterFifteenMinutes() {
    let store = RecordingWidgetStore()
    let reloader = RecordingTimelineReloader()
    let publisher = WidgetSnapshotPublisher(store: store, timelineReloader: reloader)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let provider = publisherStatus("alpha", percentLeft: 45)

    publisher.synchronize(providers: [provider], phoneSyncDate: start, localWarningThreshold: 20)
    #expect(reloader.reloadCount == 1 && store.snapshot?.phoneSyncDate == start)

    publisher.synchronize(
        providers: [provider], phoneSyncDate: start.addingTimeInterval(60),
        localWarningThreshold: 20
    )
    #expect(reloader.reloadCount == 1)
    #expect(store.snapshot?.phoneSyncDate == start.addingTimeInterval(60))

    publisher.synchronize(
        providers: [provider], phoneSyncDate: start.addingTimeInterval(15 * 60),
        localWarningThreshold: 20
    )
    #expect(reloader.reloadCount == 2)
    #expect(store.snapshot?.phoneSyncDate == start.addingTimeInterval(15 * 60))

    publisher.synchronize(
        providers: [publisherStatus("alpha", percentLeft: 30)],
        phoneSyncDate: start.addingTimeInterval(16 * 60), localWarningThreshold: 20
    )
    #expect(reloader.reloadCount == 3)
}

@MainActor
@Test func newObservationTimeAloneIsSavedWithoutReloadingTheWidget() {
    func status(observedAt: String) -> ProviderStatus {
        ProviderStatus(
            providerName: "codex", providerDisplayName: "Codex", ok: true, errorMessage: nil,
            windows: [
                ProviderWindow(id: "weekly", percentLeft: 55, resetISO: nil, windowHours: 168, paceDelta: 0)
            ],
            data: [:], observedAt: observedAt, snapshotUpdatedAt: observedAt,
            publishedAt: Date(timeIntervalSince1970: 1_787_483_600)
        )
    }
    let store = RecordingWidgetStore()
    let reloader = RecordingTimelineReloader()
    let publisher = WidgetSnapshotPublisher(store: store, timelineReloader: reloader)
    let start = Date(timeIntervalSince1970: 1_787_483_600)
    publisher.synchronize(
        providers: [status(observedAt: "2026-08-23T12:00:00Z")],
        phoneSyncDate: start, localWarningThreshold: 20
    )
    publisher.synchronize(
        providers: [status(observedAt: "2026-08-23T12:02:00Z")],
        phoneSyncDate: start.addingTimeInterval(120), localWarningThreshold: 20
    )
    #expect(reloader.reloadCount == 1)
    #expect(
        store.snapshot?.providers.first?.observationDate
            == ResetAlertDetector.parseInstant("2026-08-23T12:02:00Z")
    )
}

@MainActor
@Test func widgetPublisherCarriesProviderObservationDate() {
    let store = RecordingWidgetStore()
    let publisher = WidgetSnapshotPublisher(
        store: store, timelineReloader: RecordingTimelineReloader()
    )
    let observedAt = "2026-08-23T12:00:00.500Z"
    let provider = ProviderStatus(
        providerName: "codex", providerDisplayName: "Codex", ok: true, errorMessage: nil,
        windows: [
            ProviderWindow(id: "weekly", percentLeft: 55, resetISO: nil, windowHours: 168, paceDelta: 0)
        ],
        data: [:], observedAt: observedAt, snapshotUpdatedAt: "2026-08-23T12:00:00Z",
        publishedAt: Date(timeIntervalSince1970: 1_787_483_600)
    )
    publisher.synchronize(
        providers: [provider],
        phoneSyncDate: Date(timeIntervalSince1970: 1_787_483_600),
        localWarningThreshold: 20
    )
    #expect(
        store.snapshot?.providers.first?.observationDate
            == ResetAlertDetector.parseInstant(observedAt)
    )
}

@MainActor
@Test func connectedSourceHeaderUsesMacSnapshotTimeNotPublishedAt() throws {
    let snapshotText = "2026-08-12T12:00:00Z"
    let snapshotDate = try #require(ResetAlertDetector.parseInstant(snapshotText))
    let published = Date(timeIntervalSince1970: 1_800_000_000)
    let source = SyncSource(computerName: "test-mac", userName: "test")
    let provider = ProviderStatus(
        providerName: "codex", providerDisplayName: "Codex", ok: true, errorMessage: nil,
        windows: [], data: [:], observedAt: nil, snapshotUpdatedAt: snapshotText,
        publishedAt: published, syncSource: source
    )
    let cache = syncTempCache()
    try? cache.saveCachedStatuses([provider], syncedAt: published)
    let viewModel = DashboardViewModel(
        cache: cache, userDefaults: syncIsolatedDefaults()
    )
    #expect(viewModel.connectedSource == source)
    #expect(viewModel.connectedSourcePublishedAt == published)
    #expect(viewModel.connectedSourceSnapshotUpdatedAt == snapshotDate)
    let line = SyncStatusLine(
        source: viewModel.connectedSource,
        publishedAt: viewModel.connectedSourcePublishedAt,
        snapshotUpdatedAt: viewModel.connectedSourceSnapshotUpdatedAt,
        now: snapshotDate.addingTimeInterval(120)
    )
    #expect(line.renderedText == "synced 2m ago · test-mac")
}

@Test func passedResetHidesOldPercentageInPhoneRow() {
    let reset = Date(timeIntervalSince1970: 1_800_000_000)
    let window = ProviderWindow(
        id: "weekly", percentLeft: 47,
        resetISO: ISO8601DateFormatter().string(from: reset),
        windowHours: 168, paceDelta: -0.06
    )
    let before = WindowRow(window: window, now: reset.addingTimeInterval(-1))
    let after = WindowRow(window: window, now: reset.addingTimeInterval(1))
    #expect(!before.resetPassed && before.spokenLabel.contains("47 percent remaining"))
    #expect(before.spokenLabel.contains("resets"))
    #expect(after.resetPassed && after.resetText == resetPassedMessage)
    #expect(after.spokenLabel.contains(resetPassedMessage))
    #expect(!after.spokenLabel.contains("47 percent remaining"))
    #expect(!after.spokenLabel.contains("resets"))
}

@MainActor
@Test func handleRemoteNotificationNoOpsWhenSyncDisabled() async {
    let cache = syncTempCache()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [makeStatus("codex")], deletedProviderNames: [], newToken: nil)
    ])
    let defaults = syncIsolatedDefaults()
    defaults.set(false, forKey: DashboardViewModel.syncEnabledKey)
    let viewModel = DashboardViewModel(cache: cache, zoneChangesFetcher: fetcher, userDefaults: defaults)
    viewModel.updateAccountStatus(.available)
    // Legacy false requires confirmation and must not start live work.
    await viewModel.handleRemoteNotification()

    #expect(viewModel.providers.isEmpty)
    #expect(fetcher.tokensRequested.isEmpty)
}
