import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

private enum SyncCrashTestError: Error {
    case readFailed
}

private struct StaticCrashSyncFetcher: CloudFetcher {
    let statuses: [ProviderStatus]

    func fetchAll() async throws -> [ProviderStatus] {
        statuses
    }
}

private struct FailingCrashSyncFetcher: CloudFetcher {
    func fetchAll() async throws -> [ProviderStatus] {
        throw SyncCrashTestError.readFailed
    }
}

private struct ImmediateCrashDeltaFetcher: ZoneChangesFetcher {
    let outcome: ZoneChangesOutcome

    func fetchZoneChanges(sinceToken _: Data?) async -> ZoneChangesOutcome {
        outcome
    }
}

private struct CrashGuardContext {
    let suite: String
    let defaults: UserDefaults
    let cache: FileLocalCacheStore
    let cacheDirectory: URL

    init(label: String, test: String = #function) {
        suite = scratchSuiteName("sync-crash-\(label)", test)
        defaults = scratchDefaults(named: suite)!
        cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gradus-sync-crash-\(UUID().uuidString)", isDirectory: true)
        cache = FileLocalCacheStore(directory: cacheDirectory)
    }

    func tearDown() {
        removeScratchDefaultsSuite(suite)
        try? FileManager.default.removeItem(at: cacheDirectory)
    }
}

/// Simulates `count` processes that began a sync and died before `end()`, then
/// returns the guard for the next process launch.
private func processAfterInterruptedLaunches(
    _ count: Int, defaults: UserDefaults
) -> SyncCrashGuard {
    for _ in 0 ..< count {
        let process = SyncCrashGuard(defaults: defaults)
        process.begin()
    }
    return SyncCrashGuard(defaults: defaults)
}

@MainActor
private func makeCrashGuardModel(
    context: CrashGuardContext,
    crashGuard: SyncCrashGuard,
    fullFetcher: CloudFetcher? = nil,
    deltaFetcher: ZoneChangesFetcher? = nil,
    timeout: TimeInterval = SyncDeadline.foregroundFetchSeconds
) -> DashboardViewModel {
    context.defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: context.cache, fetcher: fullFetcher, zoneChangesFetcher: deltaFetcher,
        liveLifecycleGate: nil, initialAccountStatus: .available,
        userDefaults: context.defaults, syncFetchTimeoutSeconds: timeout,
        syncCrashGuard: crashGuard
    )
    model.syncEnabled = true
    return model
}

@MainActor
@Test func twoInterruptedLaunchesKeepCacheAndThreeClearItOnce() throws {
    let context = CrashGuardContext(label: "threshold")
    defer { context.tearDown() }
    try context.cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
    try context.cache.saveChangeToken(Data([1, 2]))

    let afterTwo = processAfterInterruptedLaunches(2, defaults: context.defaults)
    #expect(afterTwo.interruptedCount == 2)
    #expect(!GradusiOSApp.recoverCacheFromSyncCrashLoopIfNeeded(
        syncCrashGuard: afterTwo, cache: context.cache, sampleMode: false, isUITesting: false
    ))
    #expect(context.cache.loadCachedStatuses().map(\.providerName) == ["cached"])
    #expect(context.cache.loadChangeToken() == Data([1, 2]))
    #expect(afterTwo.interruptedCount == 2)

    afterTwo.begin()
    let afterThree = SyncCrashGuard(defaults: context.defaults)
    #expect(afterThree.interruptedCount == 3)
    #expect(GradusiOSApp.recoverCacheFromSyncCrashLoopIfNeeded(
        syncCrashGuard: afterThree, cache: context.cache, sampleMode: false, isUITesting: false
    ))
    #expect(context.cache.loadCachedStatuses().isEmpty)
    #expect(context.cache.lastSyncedAt() == nil)
    #expect(context.cache.loadChangeToken() == nil)
    #expect(afterThree.interruptedCount == 0)
    #expect(!afterThree.hasSyncInProgress)

    try context.cache.saveCachedStatuses([makeStatus("fresh")], syncedAt: Date())
    try context.cache.saveChangeToken(Data([3]))
    #expect(!GradusiOSApp.recoverCacheFromSyncCrashLoopIfNeeded(
        syncCrashGuard: afterThree, cache: context.cache, sampleMode: false, isUITesting: false
    ))
    #expect(context.cache.loadCachedStatuses().map(\.providerName) == ["fresh"])
    #expect(context.cache.loadChangeToken() == Data([3]))
}

@MainActor
@Test func fullSyncNormalFailureAndTimeoutResetCount() async {
    do {
        let context = CrashGuardContext(label: "full-success")
        defer { context.tearDown() }
        let crashGuard = processAfterInterruptedLaunches(2, defaults: context.defaults)
        let model = makeCrashGuardModel(
            context: context, crashGuard: crashGuard,
            fullFetcher: StaticCrashSyncFetcher(statuses: [makeStatus("fresh")])
        )
        #expect(await model.sync())
        #expect(crashGuard.interruptedCount == 0)
        #expect(!crashGuard.hasSyncInProgress)
    }

    do {
        let context = CrashGuardContext(label: "full-failure")
        defer { context.tearDown() }
        let crashGuard = processAfterInterruptedLaunches(2, defaults: context.defaults)
        let model = makeCrashGuardModel(
            context: context, crashGuard: crashGuard, fullFetcher: FailingCrashSyncFetcher()
        )
        #expect(await !model.sync())
        #expect(crashGuard.interruptedCount == 0)
        #expect(!crashGuard.hasSyncInProgress)
    }

    do {
        let context = CrashGuardContext(label: "full-timeout")
        defer { context.tearDown() }
        let crashGuard = processAfterInterruptedLaunches(2, defaults: context.defaults)
        let fetcher = DelayedCloudFetcher(result: [makeStatus("late")])
        let model = makeCrashGuardModel(
            context: context, crashGuard: crashGuard, fullFetcher: fetcher, timeout: 0.01
        )
        #expect(await !model.sync())
        await fetcher.releaseHealthyResult()
        #expect(crashGuard.interruptedCount == 0)
        #expect(!crashGuard.hasSyncInProgress)
    }
}

@MainActor
@Test func incrementalSyncNormalAndFailureResetCount() async {
    do {
        let context = CrashGuardContext(label: "delta-success")
        defer { context.tearDown() }
        let crashGuard = processAfterInterruptedLaunches(2, defaults: context.defaults)
        let delta = ImmediateCrashDeltaFetcher(outcome: .success(
            changed: [makeStatus("delta")], deletedProviderNames: [], newToken: Data([4])
        ))
        let model = makeCrashGuardModel(
            context: context, crashGuard: crashGuard, deltaFetcher: delta
        )
        #expect(await model.handleRemoteNotification() == .changed)
        #expect(crashGuard.interruptedCount == 0)
        #expect(!crashGuard.hasSyncInProgress)
    }

    do {
        let context = CrashGuardContext(label: "delta-failure")
        defer { context.tearDown() }
        let crashGuard = processAfterInterruptedLaunches(2, defaults: context.defaults)
        let delta = ImmediateCrashDeltaFetcher(outcome: .failure)
        let model = makeCrashGuardModel(
            context: context, crashGuard: crashGuard, deltaFetcher: delta
        )
        #expect(await model.handleRemoteNotification() == .failed)
        #expect(crashGuard.interruptedCount == 0)
        #expect(!crashGuard.hasSyncInProgress)
    }
}

@MainActor
@Test func cancelledIncrementalSyncResetsCount() async {
    let context = CrashGuardContext(label: "delta-cancel")
    defer { context.tearDown() }
    let crashGuard = processAfterInterruptedLaunches(2, defaults: context.defaults)
    let delta = SuspendedBackgroundDeltaFetcher()
    let model = makeCrashGuardModel(context: context, crashGuard: crashGuard, deltaFetcher: delta)
    let owner = Task { await model.handleRemoteNotification() }
    await delta.waitForCallCount(1)
    #expect(crashGuard.hasSyncInProgress)

    owner.cancel()
    #expect(await owner.value == .unchanged)
    let deadline = Date().addingTimeInterval(2)
    while crashGuard.hasSyncInProgress, Date() < deadline {
        await Task.yield()
    }
    #expect(crashGuard.interruptedCount == 0)
    #expect(!crashGuard.hasSyncInProgress)
    await delta.release(0, with: .success(
        changed: [], deletedProviderNames: [], newToken: nil
    ))
}

@MainActor
@Test func overlappingSyncsClearMarkOnlyWhenLastSyncEnds() async {
    let context = CrashGuardContext(label: "overlap")
    defer { context.tearDown() }
    let crashGuard = processAfterInterruptedLaunches(1, defaults: context.defaults)
    let full = DelayedCloudFetcher(result: [makeStatus("full")])
    let delta = DelayedZoneChangesFetcher()
    let model = makeCrashGuardModel(
        context: context, crashGuard: crashGuard, fullFetcher: full, deltaFetcher: delta
    )

    let fullTask = Task { await model.sync() }
    await full.waitUntilFetchStarts()
    let deltaTask = Task { await model.handleRemoteNotification() }
    await delta.waitUntilRequestStarts()
    #expect(crashGuard.hasSyncInProgress)
    crashGuard.clearMarkIfNoSyncRunning()
    #expect(crashGuard.hasSyncInProgress)

    await delta.release(.success(
        changed: [makeStatus("delta")], deletedProviderNames: [], newToken: Data([5])
    ))
    #expect(await deltaTask.value == .changed)
    #expect(crashGuard.hasSyncInProgress)
    #expect(crashGuard.interruptedCount == 1)

    await full.releaseHealthyResult()
    // The newer delta already committed, so the older full read is dropped. It still ends the sync.
    #expect(await !fullTask.value)
    #expect(crashGuard.interruptedCount == 0)
    #expect(!crashGuard.hasSyncInProgress)
}

@MainActor
@Test func backgroundExpirationAndTransitionDoNotCountAsCrash() async {
    let context = CrashGuardContext(label: "background")
    defer { context.tearDown() }
    let crashGuard = SyncCrashGuard(defaults: context.defaults)
    let delta = SuspendedBackgroundDeltaFetcher()
    let model = makeCrashGuardModel(context: context, crashGuard: crashGuard, deltaFetcher: delta)
    let scheduler = TestBackgroundRefreshScheduler(suspended: true)
    let registrar = TestBackgroundRefreshRegistrar()
    let coordinator = BackgroundRefreshCoordinator(
        scheduler: scheduler, recording: TestSyncWakeRecorder(),
        isEligible: { true },
        read: { await model.handleScheduledBackgroundRefresh(budgetSeconds: 5) },
        register: registrar.register,
        rearmWaitSeconds: 0.01,
        onExpiration: { crashGuard.clearMarkForBackgroundExpiration() }
    )
    coordinator.registerOnce()
    let task = TestBackgroundRefreshTask()

    registrar.deliver(task)
    #expect(await scheduler.waitForCallCount(1))
    await delta.waitForCallCount(1)
    #expect(crashGuard.hasSyncInProgress)
    task.expire()
    #expect(!crashGuard.hasSyncInProgress)
    let relaunched = SyncCrashGuard(defaults: context.defaults)
    #expect(relaunched.interruptedCount == 0)

    #expect(await task.waitForCompletion() == false)
    await scheduler.releaseNext(.scheduled)
    await delta.release(0, with: .success(
        changed: [], deletedProviderNames: [], newToken: nil
    ))

    let idle = SyncCrashGuard(defaults: context.defaults)
    context.defaults.set(true, forKey: SyncCrashGuard.syncInProgressKey)
    idle.clearMarkIfNoSyncRunning()
    let afterBackground = SyncCrashGuard(defaults: context.defaults)
    #expect(afterBackground.interruptedCount == 0)
    #expect(!idle.hasSyncInProgress)
}

@MainActor
@Test func sampleModeAndUITestingNeverClearCache() throws {
    let context = CrashGuardContext(label: "modes")
    defer { context.tearDown() }
    try context.cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
    try context.cache.saveChangeToken(Data([6]))
    let crashGuard = processAfterInterruptedLaunches(3, defaults: context.defaults)
    #expect(crashGuard.interruptedCount == 3)

    #expect(!GradusiOSApp.recoverCacheFromSyncCrashLoopIfNeeded(
        syncCrashGuard: crashGuard, cache: context.cache, sampleMode: true, isUITesting: false
    ))
    #expect(context.cache.loadCachedStatuses().map(\.providerName) == ["cached"])
    #expect(context.cache.loadChangeToken() == Data([6]))
    #expect(crashGuard.interruptedCount == 3)

    #expect(!GradusiOSApp.recoverCacheFromSyncCrashLoopIfNeeded(
        syncCrashGuard: crashGuard, cache: context.cache, sampleMode: false, isUITesting: true
    ))
    #expect(context.cache.loadCachedStatuses().map(\.providerName) == ["cached"])
    #expect(context.cache.loadChangeToken() == Data([6]))
    #expect(crashGuard.interruptedCount == 3)
}
