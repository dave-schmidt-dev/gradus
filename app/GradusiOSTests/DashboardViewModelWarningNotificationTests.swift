import Foundation
@testable import GradusiOS
import GradusKit
import Testing

// Warning-notification content and scheduling coverage, split out of
// DashboardViewModelSyncTests.swift to keep that file under SwiftLint's
// file_length limit. Shares fixtures with it via
// DashboardViewModelSyncFixtures.swift.

@MainActor
private final class RecordingWarningNotificationScheduler: WarningNotificationScheduling {
    private(set) var scheduledProviders: [String] = []

    func scheduleWarningNotification(for provider: ProviderStatus, thresholdPercent _: Double) {
        scheduledProviders.append(provider.providerName)
    }
}

private func phoneWarningStatus(
    _ name: String,
    percentLeft: Double = 50,
    paceDelta: Double? = -0.20,
    isWarning: Bool = false,
    ok: Bool = true
) -> ProviderStatus {
    ProviderStatus(
        providerName: name, providerDisplayName: name, ok: ok, errorMessage: nil,
        windows: [
            ProviderWindow(
                id: "weekly", percentLeft: percentLeft, resetISO: nil,
                windowHours: 168, paceDelta: paceDelta
            )
        ],
        data: [:], observedAt: nil, snapshotUpdatedAt: "2026-08-11T12:00:00Z",
        publishedAt: Date(timeIntervalSince1970: 1_786_000_000), isWarning: isWarning
    )
}

@Test func warningNotificationNamesProviderWindowAndPace() {
    let provider = ProviderStatus(
        providerName: "opencode-go", providerDisplayName: "OpenCode Go", ok: true,
        errorMessage: nil,
        windows: [
            ProviderWindow(id: "five_hour", percentLeft: 20, resetISO: nil, windowHours: 5, paceDelta: -0.30),
            ProviderWindow(id: "weekly", percentLeft: 80, resetISO: nil, windowHours: 168, paceDelta: 0.10)
        ], data: [:], observedAt: nil, snapshotUpdatedAt: "2026-08-11T12:00:00Z",
        publishedAt: Date(timeIntervalSince1970: 1_786_000_000), isWarning: true
    )

    let content = WarningNotificationContent.make(for: provider, thresholdPercent: 10)

    #expect(content?.title == "OpenCode Go 5 Hour warning")
    #expect(content?.body == "30% behind, 20% remaining.")
}

@Test func providerWarningWithNoWarningWindowGetsTheGenericBody() {
    let provider = ProviderStatus(
        providerName: "opencode-go", providerDisplayName: "OpenCode Go", ok: true,
        errorMessage: nil,
        windows: [
            ProviderWindow(id: "five_hour", percentLeft: 62, resetISO: nil, windowHours: 5, paceDelta: 0.05)
        ], data: [:], observedAt: nil, snapshotUpdatedAt: "2026-08-11T12:00:00Z",
        publishedAt: Date(timeIntervalSince1970: 1_786_000_000), isWarning: true
    )

    let content = WarningNotificationContent.make(for: provider, thresholdPercent: 25)

    #expect(content?.title == "OpenCode Go warning")
    #expect(content?.body == "A provider warning was reported. Open Gradus for details.")
}

@MainActor
@Test func nonWarningUpdateDoesNotScheduleNotification() async {
    let cache = syncTempCache()
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [makeStatus("opencode-go")], deletedProviderNames: [], newToken: nil)
    ])
    let viewModel = makeViewModel(cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler)

    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders.isEmpty)
}

@MainActor
@Test func firstWarningSchedulesOneLocalNotification() async {
    let cache = syncTempCache()
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [phoneWarningStatus("codex")], deletedProviderNames: [], newToken: nil)
    ])
    let viewModel = makeViewModel(cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler)

    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders == ["codex"])
}

@MainActor
@Test func phoneThresholdAloneDecidesWarningTransition() async {
    let cache = syncTempCache()
    let scheduler = RecordingWarningNotificationScheduler()
    let defaults = syncIsolatedDefaults()
    defaults.set(5.0, forKey: DashboardViewModel.localWarningThresholdPercentKey)
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(
            changed: [phoneWarningStatus("codex", paceDelta: -0.06, isWarning: false)],
            deletedProviderNames: [], newToken: nil
        )
    ])
    let viewModel = makeViewModel(
        cache: cache, fetcher: fetcher,
        warningNotificationScheduler: scheduler, userDefaults: defaults
    )

    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders == ["codex"])
}

@MainActor
@Test func macFlaggedProviderAbovePhoneThresholdSendsNoWarning() async {
    let cache = syncTempCache()
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(
            changed: [phoneWarningStatus("codex", paceDelta: -0.05, isWarning: true)],
            deletedProviderNames: [], newToken: nil
        )
    ])
    let viewModel = makeViewModel(cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler)

    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders.isEmpty)
}

@MainActor
@Test func windowWithoutPaceKeepsSharedBelowFortyFallback() async {
    let cache = syncTempCache()
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(
            changed: [phoneWarningStatus("codex", percentLeft: 39, paceDelta: nil)],
            deletedProviderNames: [], newToken: nil
        )
    ])
    let viewModel = makeViewModel(cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler)

    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders == ["codex"])
}

@MainActor
@Test func movingTheThresholdSliderSendsNoWarningBurst() {
    let cache = syncTempCache()
    try? cache.saveCachedStatuses([phoneWarningStatus("codex", paceDelta: -0.02)], syncedAt: Date())
    let scheduler = RecordingWarningNotificationScheduler()
    let viewModel = makeViewModel(
        cache: cache, fetcher: MockZoneChangesFetcher(outcomes: []),
        warningNotificationScheduler: scheduler
    )

    viewModel.localWarningThresholdPercent = 5
    viewModel.localWarningThresholdPercent = 4
    viewModel.localWarningThresholdPercent = 3
    viewModel.localWarningThresholdPercent = 2
    viewModel.commitWarningThreshold()

    #expect(scheduler.scheduledProviders.isEmpty)
}

@MainActor
@Test func repeatedWarningUpdateDoesNotScheduleAnotherLocalNotification() async {
    let cache = syncTempCache()
    try? cache.saveCachedStatuses(
        [phoneWarningStatus("codex", paceDelta: 0.10)], syncedAt: Date()
    )
    let scheduler = RecordingWarningNotificationScheduler()
    let warning = phoneWarningStatus("codex")
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [warning], deletedProviderNames: [], newToken: nil),
        .success(changed: [warning], deletedProviderNames: [], newToken: nil)
    ])
    let viewModel = makeViewModel(cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler)

    await viewModel.handleRemoteNotification()
    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders == ["codex"])
}

@MainActor
@Test func clearThenWarningSchedulesANewLocalNotification() async {
    let cache = syncTempCache()
    try? cache.saveCachedStatuses(
        [phoneWarningStatus("codex", paceDelta: 0.10)], syncedAt: Date()
    )
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [phoneWarningStatus("codex")], deletedProviderNames: [], newToken: nil),
        .success(changed: [phoneWarningStatus("codex", paceDelta: 0.10)], deletedProviderNames: [], newToken: nil),
        .success(changed: [phoneWarningStatus("codex")], deletedProviderNames: [], newToken: nil)
    ])
    let viewModel = makeViewModel(cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler)

    await viewModel.handleRemoteNotification()
    await viewModel.handleRemoteNotification()
    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders == ["codex", "codex"])
}

@MainActor
@Test func warningNotificationIsGatedByNotificationsPreference() async {
    let defaults = syncIsolatedDefaults()
    defaults.set(false, forKey: DashboardViewModel.notificationsEnabledKey)
    let cache = syncTempCache()
    try? cache.saveCachedStatuses([phoneWarningStatus("codex", paceDelta: 0.10)], syncedAt: Date())
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [phoneWarningStatus("codex")], deletedProviderNames: [], newToken: nil)
    ])
    let viewModel = makeViewModel(
        cache: cache, fetcher: fetcher, warningNotificationScheduler: scheduler, userDefaults: defaults
    )

    await viewModel.handleRemoteNotification()

    #expect(scheduler.scheduledProviders.isEmpty)
}

@MainActor
@Test func recoveringFromAFailedReadingIsNotANewWarning() async {
    let scheduler = RecordingWarningNotificationScheduler()
    let fetcher = MockZoneChangesFetcher(outcomes: [
        .success(changed: [phoneWarningStatus("codex")], deletedProviderNames: [], newToken: nil),
        .success(changed: [phoneWarningStatus("codex", ok: false)], deletedProviderNames: [], newToken: nil),
        .success(changed: [phoneWarningStatus("codex")], deletedProviderNames: [], newToken: nil)
    ])
    let viewModel = makeViewModel(
        cache: syncTempCache(), fetcher: fetcher, warningNotificationScheduler: scheduler
    )
    for _ in 0 ..< 3 {
        await viewModel.handleRemoteNotification()
    }
    #expect(scheduler.scheduledProviders == ["codex"])
}
