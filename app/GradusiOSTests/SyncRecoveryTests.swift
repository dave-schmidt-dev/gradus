import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing
import UIKit

private enum RecoveryCacheError: Error {
    case rejected
}

private struct FailingRecoveryAccountSource: AccountStatusSource {
    func currentAccountStatus() async throws -> CKAccountStatus {
        throw RecoveryCacheError.rejected
    }
}

private final class RecoveryCache: LocalCacheStore, @unchecked Sendable {
    let backing = syncTempCache()
    var rejectStatusWrites = false
    var rejectedStatusWrite: Int?
    var rejectedToken: Data?
    private(set) var statusWriteCount = 0

    func loadCachedStatuses() -> [ProviderStatus] { backing.loadCachedStatuses() }
    func lastSyncedAt() -> Date? { backing.lastSyncedAt() }

    func saveCachedStatuses(_ statuses: [ProviderStatus], syncedAt: Date) throws {
        statusWriteCount += 1
        guard !rejectStatusWrites, statusWriteCount != rejectedStatusWrite else { throw RecoveryCacheError.rejected }
        try backing.saveCachedStatuses(statuses, syncedAt: syncedAt)
    }

    func loadChangeToken() -> Data? { backing.loadChangeToken() }

    func saveChangeToken(_ token: Data?) throws {
        if let rejectedToken, token == rejectedToken { throw RecoveryCacheError.rejected }
        try backing.saveChangeToken(token)
    }

    func clear() throws { try backing.clear() }
}

private actor FirstCallSuspendsCloudFetcher: CloudFetcher {
    private let recovered: [ProviderStatus]
    private var callCount = 0
    private var firstContinuation: CheckedContinuation<[ProviderStatus], Never>?
    private var firstCallStarted = false

    init(recovered: [ProviderStatus]) {
        self.recovered = recovered
    }

    func fetchAll() async throws -> [ProviderStatus] {
        callCount += 1
        guard callCount == 1 else { return recovered }
        firstCallStarted = true
        return await withCheckedContinuation { firstContinuation = $0 }
    }

    func waitForFirstCall() async {
        while !firstCallStarted { await Task.yield() }
    }

    func releaseFirst(with statuses: [ProviderStatus]) {
        firstContinuation?.resume(returning: statuses)
        firstContinuation = nil
    }
}

private actor PendingNotificationAuthorizationSource: NotificationAuthorizationSource {
    private var continuation: CheckedContinuation<NotificationAuthorization, Never>?
    private(set) var started = false

    func currentAuthorization() async -> NotificationAuthorization {
        started = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        while !started { await Task.yield() }
    }

    func release() {
        continuation?.resume(returning: .authorized)
        continuation = nil
    }
}

private struct ImmediateZoneFetcher: ZoneChangesFetcher {
    let outcome: ZoneChangesOutcome
    func fetchZoneChanges(sinceToken _: Data?) async -> ZoneChangesOutcome { outcome }
}

@MainActor
private final class RecoveryWarningScheduler: WarningNotificationScheduling {
    private(set) var count = 0
    func scheduleWarningNotification(for _: ProviderStatus, thresholdPercent _: Double) { count += 1 }
}

@MainActor
private func recoveryModel(
    cache: LocalCacheStore,
    full: CloudFetcher? = nil,
    accountSource: AccountStatusSource? = nil,
    delta: ZoneChangesFetcher? = nil,
    warnings: WarningNotificationScheduling? = nil,
    widget: WidgetSnapshotPublisher? = nil,
    recording: any SyncWakeRecording = NoopSyncWakeRecording(),
    timeout: TimeInterval = SyncDeadline.foregroundFetchSeconds,
    initialAccountStatus: CKAccountStatus = .available,
    test: String = #function
) -> DashboardViewModel {
    let defaults = syncIsolatedDefaults(test)
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    defaults.set(true, forKey: DashboardViewModel.notificationsEnabledKey)
    let model = DashboardViewModel(
        cache: cache, fetcher: full, accountSource: accountSource, zoneChangesFetcher: delta,
        warningNotificationScheduler: warnings,
        liveLifecycleGate: nil, widgetSnapshotPublisher: widget, syncWakeRecording: recording,
        initialAccountStatus: initialAccountStatus,
        userDefaults: defaults,
        syncFetchTimeoutSeconds: timeout
    )
    model.syncEnabled = true
    return model
}

@MainActor
@Test func coldPushReportsAccountProbeFailure() async {
    let model = recoveryModel(
        cache: RecoveryCache(), accountSource: FailingRecoveryAccountSource(),
        initialAccountStatus: .couldNotDetermine
    )

    #expect(await model.handleBackgroundRemoteNotification() == .failed)
    #expect(model.liveLifecycleNeedsRetry)
}

@MainActor
@Test func coldPushAuthorizationTimeoutDoesNotConsumeDeltaOrResetCursor() async {
    let cache = RecoveryCache()
    let cached = makeStatus("cached")
    try? cache.saveCachedStatuses([cached], syncedAt: Date())
    let oldToken = Data([12])
    try? cache.saveChangeToken(oldToken)
    let source = PendingNotificationAuthorizationSource()
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: cache,
        zoneChangesFetcher: ImmediateZoneFetcher(outcome: .success(
            changed: [makeStatus("late-push")], deletedProviderNames: [], newToken: Data([13])
        )),
        notificationAuthorizationSource: source,
        liveLifecycleGate: nil,
        initialAccountStatus: .available,
        userDefaults: defaults,
        syncFetchTimeoutSeconds: 0.01
    )
    model.syncEnabled = true
    let previousResetCursor = defaults.data(forKey: DashboardViewModel.resetAlertStateKey)

    let outcome = await model.handleBackgroundRemoteNotification()
    await source.waitUntilStarted()
    await source.release()

    #expect(outcome == .failed)
    #expect(model.providers.map(\.providerName) == ["cached"])
    #expect(cache.backing.loadCachedStatuses().map(\.providerName) == ["cached"])
    #expect(cache.backing.loadChangeToken() == oldToken)
    #expect(defaults.data(forKey: DashboardViewModel.resetAlertStateKey) == previousResetCursor)
}

@MainActor
@Test func pullRefreshTimesOutThenRecoversAndRejectsTheLateRead() async {
    let cache = RecoveryCache()
    try? cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
    let olderToken = Data([1])
    try? cache.saveChangeToken(olderToken)
    let recovered = makeStatus("recovered")
    let fetcher = FirstCallSuspendsCloudFetcher(recovered: [recovered])
    let model = recoveryModel(cache: cache, full: fetcher, timeout: 0.02)

    let firstRefresh = Task { await model.refreshDashboard() }
    await fetcher.waitForFirstCall()
    #expect(await !firstRefresh.value)
    #expect(model.lastSyncFailed)

    #expect(await model.refreshDashboard())
    await fetcher.releaseFirst(with: [makeStatus("late-old-read")])
    await Task.yield()

    #expect(model.providers.map(\.providerName) == ["recovered"])
    #expect(cache.backing.loadCachedStatuses().map(\.providerName) == ["recovered"])
    #expect(cache.backing.loadChangeToken() == olderToken)
    #expect(model.lastSyncedAt == cache.backing.lastSyncedAt())
}

@MainActor
@Test func lateFullReadCannotReplaceACommittedDelta() async {
    let cache = RecoveryCache()
    try? cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
    let oldToken = Data([2])
    try? cache.saveChangeToken(oldToken)
    let full = DelayedCloudFetcher(result: [makeStatus("stale-full")])
    let model = recoveryModel(
        cache: cache, full: full,
        delta: ImmediateZoneFetcher(outcome: .success(
            changed: [makeStatus("new-delta")], deletedProviderNames: [], newToken: Data([3])
        ))
    )

    let fullTask = Task { await model.sync() }
    await full.waitUntilFetchStarts()
    #expect(await model.handleRemoteNotification() == .changed)
    await full.releaseHealthyResult()
    #expect(await !fullTask.value)

    #expect(model.providers.map(\.providerName) == ["cached", "new-delta"])
    #expect(cache.backing.loadCachedStatuses().map(\.providerName).sorted() == ["cached", "new-delta"])
    #expect(cache.backing.loadChangeToken() == Data([3]))
}

@MainActor
@Test func cancelledPullLeavesForegroundReadAndWidgetIntact() async throws {
    let cached = publisherStatus("cached", percentLeft: 70)
    let cache = PublisherCacheStore(statuses: [cached], syncedAt: Date(timeIntervalSince1970: 1_780_000_000))
    let store = RecordingWidgetStore()
    let reloader = RecordingTimelineReloader()
    let fetcher = DelayedCloudFetcher(result: [publisherStatus("fresh", percentLeft: 90)])
    let model = makePublisherViewModel(
        cache: cache, publisher: WidgetSnapshotPublisher(store: store, timelineReloader: reloader),
        fetcher: fetcher
    )
    let previous = try #require(store.snapshot)
    let read = Task { await model.sync() }
    await fetcher.waitUntilFetchStarts()
    let pull = Task { await model.refreshDashboard() }
    await Task.yield()
    pull.cancel()
    #expect(store.snapshot == previous)
    #expect(model.isSyncing)
    await fetcher.releaseHealthyResult()
    #expect(await read.value)
    _ = await pull.value
    #expect(!model.isSyncing)
    #expect(cache.statuses.map(\.providerName) == ["fresh"])
    #expect(store.snapshot?.providerName == "fresh")
    #expect(reloader.reloadCount == 2)
}

@MainActor
@Test func lateDeltaCannotReplaceACommittedFullReadOrAdoptItsToken() async {
    let cache = RecoveryCache()
    try? cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
    let oldToken = Data([4])
    try? cache.saveChangeToken(oldToken)
    let delta = DelayedZoneChangesFetcher()
    let store = RecordingWidgetStore()
    let reloader = RecordingTimelineReloader()
    let model = recoveryModel(
        cache: cache, full: StaticPublisherFetcher(result: .success([makeStatus("new-full")])), delta: delta,
        widget: WidgetSnapshotPublisher(store: store, timelineReloader: reloader)
    )

    let deltaTask = Task { await model.handleRemoteNotification() }
    await delta.waitUntilRequestStarts()
    #expect(await model.sync())
    let committed = store.snapshot
    let committedReloads = reloader.reloadCount
    #expect(committed?.providerName == "new-full")
    await delta.release(.success(
        changed: [makeStatus("stale-delta")], deletedProviderNames: [], newToken: Data([5])
    ))
    #expect(await deltaTask.value == .unchanged)

    #expect(model.providers.map(\.providerName) == ["new-full"])
    #expect(cache.backing.loadCachedStatuses().map(\.providerName) == ["new-full"])
    #expect(cache.backing.loadChangeToken() == oldToken)
    #expect(store.snapshot == committed)
    #expect(reloader.reloadCount == committedReloads)
}

@MainActor
@Test func failedDeltaCacheWriteKeepsDurableSnapshotTokenAndAlertCursor() async {
    let cache = RecoveryCache()
    let cached = makeStatus("cached")
    try? cache.saveCachedStatuses([cached], syncedAt: Date())
    let writesBeforeSync = cache.statusWriteCount
    let oldToken = Data([6])
    try? cache.saveChangeToken(oldToken)
    cache.rejectStatusWrites = true
    let warningScheduler = RecoveryWarningScheduler()
    let store = RecordingWidgetStore()
    let reloader = RecordingTimelineReloader()
    let wakeRecorder = BackgroundSyncWakeRecorder()
    let model = recoveryModel(
        cache: cache,
        delta: ImmediateZoneFetcher(outcome: .success(
            changed: [makeStatus("new-warning", isWarning: true)],
            deletedProviderNames: [], newToken: Data([7])
        )),
        warnings: warningScheduler,
        widget: WidgetSnapshotPublisher(store: store, timelineReloader: reloader),
        recording: wakeRecorder
    )

    let cachedWidget = store.snapshot
    let cachedReloads = reloader.reloadCount
    #expect(await model.handleRemoteNotification() == .failed)
    #expect(cachedWidget?.providerName == "cached")
    #expect(store.snapshot == cachedWidget)
    #expect(reloader.reloadCount == cachedReloads)
    #expect(model.providers.map(\.providerName) == ["cached"])
    #expect(model.providers.map(\.providerName) == cache.backing.loadCachedStatuses().map(\.providerName))
    #expect(cache.backing.loadChangeToken() == oldToken)
    #expect(cache.statusWriteCount == writesBeforeSync + 1 && model.lastSyncFailed)
    #expect(warningScheduler.count == 0)
    let diskCommits = wakeRecorder.events.filter { $0.stage == .diskCommit }
    #expect(diskCommits.map(\.outcome) == [.storageFailure])
}

@MainActor
@Test func failedTokenAndRollbackKeepTheLastGoodReceiptUntilRetry() async throws {
    let cache = RecoveryCache()
    let oldReceipt = Date(timeIntervalSinceReferenceDate: 100)
    try cache.saveCachedStatuses([makeStatus("cached")], syncedAt: oldReceipt)
    try cache.saveChangeToken(Data([8]))
    cache.rejectedToken = Data([9])
    cache.rejectedStatusWrite = cache.statusWriteCount + 2
    let model = recoveryModel(
        cache: cache,
        delta: ImmediateZoneFetcher(outcome: .success(
            changed: [makeStatus("new")], deletedProviderNames: ["cached"], newToken: Data([9])
        ))
    )

    #expect(await model.handleRemoteNotification() == .failed)
    #expect(model.lastSyncFailed)
    #expect(model.lastSyncedAt == oldReceipt)
    #expect(model.providers.map(\.providerName) == ["cached"])
    #expect(cache.statusWriteCount == 3)
    #expect(cache.loadChangeToken() == Data([8]))

    cache.rejectedToken = nil
    #expect(await model.handleRemoteNotification() == .changed)
    #expect(!model.lastSyncFailed)
    #expect(model.lastSyncedAt == cache.lastSyncedAt())
    #expect(cache.loadCachedStatuses().map(\.providerName) == ["new"])
    #expect(cache.loadChangeToken() == Data([9]))
}

@MainActor
@Test func tokenWriteFailureRollsBackAnInitiallyEmptyCacheAndKeepsItsOldCursor() async {
    let cache = RecoveryCache()
    let oldToken = Data([20])
    try? cache.saveChangeToken(oldToken)
    cache.rejectedToken = Data([21])
    let model = recoveryModel(
        cache: cache,
        delta: ImmediateZoneFetcher(outcome: .success(
            changed: [makeStatus("new")], deletedProviderNames: [], newToken: Data([21])
        ))
    )

    #expect(await model.handleRemoteNotification() == .failed)

    #expect(model.providers.isEmpty)
    #expect(cache.backing.loadCachedStatuses().isEmpty)
    #expect(cache.backing.lastSyncedAt() == nil)
    #expect(cache.backing.loadChangeToken() == oldToken)
    #expect(cache.statusWriteCount == 1)
}

@MainActor
@Test func pushDeadlineCancelsTheRealDeltaPathAndFencesLateCompletion() async {
    let cache = RecoveryCache()
    try? cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
    let oldToken = Data([8])
    try? cache.saveChangeToken(oldToken)
    let delta = DelayedZoneChangesFetcher()
    let model = recoveryModel(cache: cache, delta: delta, timeout: 1)
    let delegate = AppDelegate(clearBadge: {}, pushWorkBudgetSeconds: 0.05)
    delegate.onRemoteNotification = { await model.handleBackgroundRemoteNotification() }
    let push = Task {
        await delegate.application(UIApplication.shared, didReceiveRemoteNotification: [:])
    }

    await delta.waitUntilRequestStarts()
    #expect(await push.value == .failed)
    await delta.release(.success(
        changed: [makeStatus("late-push")], deletedProviderNames: [], newToken: Data([9])
    ))
    await Task.yield()

    #expect(model.providers.map(\.providerName) == ["cached"])
    #expect(cache.backing.loadCachedStatuses().map(\.providerName) == ["cached"])
    #expect(cache.backing.loadChangeToken() == oldToken)
}
