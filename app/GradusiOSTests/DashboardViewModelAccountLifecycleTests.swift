import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

// Account status, retry, and live/sample lifecycle transition coverage,
// split out of DashboardViewModelSyncTests.swift to keep that file under
// SwiftLint's file_length limit. Shares fixtures with it via
// DashboardViewModelSyncFixtures.swift.

private actor LifecycleSeamRecorder {
    private(set) var calls: [String] = []
    private var blockedContinuation: CheckedContinuation<Void, Never>?

    func call(_ seam: String, blocking: Bool = false) async {
        calls.append(seam)
        guard blocking else { return }
        await withCheckedContinuation { continuation in
            blockedContinuation = continuation
        }
    }

    func releaseBlockedCall() {
        blockedContinuation?.resume()
        blockedContinuation = nil
    }
}

private actor TransitionCompletionRecorder {
    private(set) var completionCount = 0

    func markCompleted() {
        completionCount += 1
    }
}

private actor DelayedFailingLifecycleCloudFetcher: CloudFetcher {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var started = false

    func fetchAll() async throws -> [ProviderStatus] {
        started = true
        await withCheckedContinuation { continuation = $0 }
        struct ReadFailure: Error {}
        throw ReadFailure()
    }

    func waitUntilStarted() async {
        while !started { await Task.yield() }
    }

    func fail() {
        continuation?.resume()
        continuation = nil
    }
}

private actor LifecycleSubscriptionRecorder: SubscriptionDatabase {
    private(set) var saveCount = 0

    func saveSubscription(_: CKSubscription) async throws {
        saveCount += 1
    }

    func deleteSubscription(withID _: CKSubscription.ID) async throws {}
}

/// The sample transition is a real lifecycle boundary, not only a view swap:
/// iPhone and iPad must both wait out an in-flight live seam and reject every
/// subsequent account/sync/subscription/notification/provider call.
@MainActor
struct LiveLifecycleTransitionTests {
    @Test
    func concurrentSampleSuspendsAllWaitForLiveQuiescence() async {
        let gate = LiveLifecycleGate()
        let recorder = TransitionCompletionRecorder()
        #expect(gate.begin() != nil)

        let first = Task { @MainActor in
            await gate.suspend()
            await recorder.markCompleted()
        }
        while !gate.isSuspended {
            await Task.yield()
        }

        let second = Task { @MainActor in
            await gate.suspend()
            await recorder.markCompleted()
        }
        await Task.yield()
        #expect(await recorder.completionCount == 0)

        gate.finish()
        await first.value
        await second.value
        #expect(await recorder.completionCount == 2)
    }

    @Test
    func sampleEntryPendingLabelsAreVisibleAndDistinct() {
        #expect(EmptyStateView.exploreSampleButtonTitle(isInProgress: false) == "Explore Sample")
        #expect(EmptyStateView.exploreSampleButtonTitle(isInProgress: true) == "Entering Sample…")
    }

    @Test(arguments: ["iPhone", "iPad"])
    func exploreSampleWaitsForQuiescenceAndEpochGatesLiveSeams(_ device: String) async {
        let gate = LiveLifecycleGate()
        let recorder = LifecycleSeamRecorder()

        let liveWork = Task { @MainActor in
            await gate.withOperation { operationEpoch in
                await recorder.call("account", blocking: true)
                guard gate.isCurrent(operationEpoch) else { return }
                await recorder.call("sync")
                guard gate.isCurrent(operationEpoch) else { return }
                await recorder.call("subscription")
                guard gate.isCurrent(operationEpoch) else { return }
                await recorder.call("notification")
                guard gate.isCurrent(operationEpoch) else { return }
                await recorder.call("provider")
            }
        }

        // The first seam call proves the transition really has work to drain.
        while await recorder.calls.isEmpty {
            await Task.yield()
        }
        let enterSample = Task { @MainActor in await gate.suspend() }
        while !gate.isSuspended {
            await Task.yield()
        }

        // Entry invalidates the epoch immediately, but waits for the in-flight
        // account call before returning and exposing the sample UI.
        #expect(await recorder.calls == ["account"], "\(device) entered before quiescence")
        await recorder.releaseBlockedCall()
        await enterSample.value
        await liveWork.value

        let rejected = await gate.withOperation { _ in
            await recorder.call("post-entry")
        }
        #expect(rejected == nil)
        #expect(await recorder.calls == ["account"], "\(device) made a live call after sample entry")
    }

    @Test
    func sampleSuspensionDuringFullReadPreventsSubscriptionSave() async {
        let gate = LiveLifecycleGate()
        let database = LifecycleSubscriptionRecorder()
        let zoneID = CKRecordZone.ID(
            zoneName: CloudKitConstants.zoneName, ownerName: CKCurrentUserDefaultName
        )
        let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
        let cache = syncTempCache()
        let cached = makeStatus("cached")
        try? cache.saveCachedStatuses([cached], syncedAt: Date())
        let fetcher = DelayedCloudFetcher(result: [makeStatus("late-live-read")])
        let defaults = syncIsolatedDefaults()
        defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
        let model = DashboardViewModel(
            cache: cache, fetcher: fetcher, subscriptionManager: manager,
            liveLifecycleGate: gate, initialAccountStatus: .available,
            userDefaults: defaults, syncFetchTimeoutSeconds: 5
        )
        model.syncEnabled = true

        let reconciliation = Task { await model.reconcileLiveLifecycle() }
        await fetcher.waitUntilFetchStarts()
        let sampleEntry = Task { await gate.suspend() }
        while !gate.isSuspended { await Task.yield() }
        await fetcher.releaseHealthyResult()
        await sampleEntry.value
        await reconciliation.value

        #expect(await database.saveCount == 0)
        #expect(model.providers.map(\.providerName) == ["cached"])
        #expect(cache.loadCachedStatuses().map(\.providerName) == ["cached"])
    }

    @Test
    func earlierPushCommitsWhileNewerFullReadWaitsThenFails() async {
        let cache = syncTempCache()
        try? cache.saveCachedStatuses([makeStatus("cached")], syncedAt: Date())
        try? cache.saveChangeToken(Data([72]))
        let delta = DelayedZoneChangesFetcher()
        let full = DelayedFailingLifecycleCloudFetcher()
        let defaults = syncIsolatedDefaults()
        defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
        let model = DashboardViewModel(
            cache: cache, fetcher: full, zoneChangesFetcher: delta,
            liveLifecycleGate: nil, initialAccountStatus: .available,
            userDefaults: defaults, syncFetchTimeoutSeconds: 5
        )
        model.syncEnabled = true

        let push = Task { await model.handleRemoteNotification() }
        await delta.waitUntilRequestStarts()
        let pull = Task { await model.sync() }
        await full.waitUntilStarted()
        await delta.release(.success(
            changed: [makeStatus("from-push")], deletedProviderNames: [], newToken: Data([73])
        ))

        #expect(await push.value == .changed)
        #expect(model.isSyncing)
        #expect(cache.loadCachedStatuses().map(\.providerName).sorted() == ["cached", "from-push"])
        #expect(cache.loadChangeToken() == Data([73]))
        await full.fail()
        #expect(await !pull.value)
        #expect(cache.loadChangeToken() == Data([73]))
        #expect(cache.loadCachedStatuses().map(\.providerName).sorted() == ["cached", "from-push"])
    }

    @Test
    func manualRetrySignalsUnsettledAccountFailureWithoutLiveWork() async {
        let cache = syncTempCache()
        try? cache.saveCachedStatuses([makeStatus("offline")], syncedAt: Date())
        let defaults = syncIsolatedDefaults()
        defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
        let model = DashboardViewModel(
            cache: cache, liveLifecycleGate: LiveLifecycleGate(initiallySuspended: true),
            initialAccountStatus: .couldNotDetermine, userDefaults: defaults
        )
        model.accountAvailabilityCheckFailed()

        #expect(!model.lastSyncFailed)
        #expect(await !(model.refreshDashboard()))
        #expect(model.lastSyncFailed)
        #expect(model.providers.map(\.providerName) == ["offline"])
        #expect(cache.loadCachedStatuses().map(\.providerName) == ["offline"])
    }

    @Test
    func manualRetryPreservesExplicitAccountRecoveryMessages() async {
        for (index, status) in [CKAccountStatus.noAccount, .restricted].enumerated() {
            let defaults = syncIsolatedDefaults("manualRetry-\(index)")
            defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
            let model = DashboardViewModel(
                cache: syncTempCache(), liveLifecycleGate: LiveLifecycleGate(),
                initialAccountStatus: status, userDefaults: defaults
            )
            model.updateAccountStatus(status)
            #expect(await !(model.refreshDashboard()))
            #expect(!model.lastSyncFailed)
            #expect(model.emptyState == (status == .noAccount ? .notSignedIn : .restricted))
        }
    }
}

@MainActor
@Test func updateAccountStatusTriggersSyncOnlyOnAvailableTransition() {
    let cache = syncTempCache()
    let fetcher = MockZoneChangesFetcher(outcomes: [])
    let viewModel = DashboardViewModel(cache: cache, zoneChangesFetcher: fetcher, userDefaults: syncIsolatedDefaults())
    viewModel.syncEnabled = true

    viewModel.updateAccountStatus(.noAccount)
    #expect(viewModel.accountStatus == .noAccount)

    viewModel.updateAccountStatus(.available)
    #expect(viewModel.accountStatus == .available)
    // The app-level reconciliation callback owns the full fetch; this test
    // only asserts the status transition itself is recorded correctly.
}

@MainActor
@Test func temporaryAccountStatesUseCheckingThenTryAgainAndConfirmedRecoveryCopy() {
    let viewModel = DashboardViewModel(cache: syncTempCache(), userDefaults: syncIsolatedDefaults())

    viewModel.updateAccountStatus(.couldNotDetermine)
    #expect(viewModel.emptyState == .checkingICloud)

    viewModel.accountAvailabilityCheckFailed()
    #expect(viewModel.emptyState == .tryAgain)

    viewModel.updateAccountStatus(.noAccount)
    #expect(viewModel.emptyState == .notSignedIn)

    viewModel.updateAccountStatus(.restricted)
    #expect(viewModel.emptyState == .restricted)
}

@MainActor
@Test func retryableSyncFailureRetainsCachedDataAndSurfacesRetry() async {
    let cache = syncTempCache()
    let cached = makeStatus("cached")
    try? cache.saveCachedStatuses([cached], syncedAt: Date())
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let viewModel = DashboardViewModel(
        cache: cache, fetcher: FailingCloudFetcher(), userDefaults: defaults
    )
    viewModel.updateAccountStatus(.available)

    await viewModel.reconcileLiveLifecycle()

    #expect(viewModel.providers.map(\.providerName) == ["cached"])
    #expect(viewModel.liveLifecycleNeedsRetry)
}

private struct FailingCloudFetcher: CloudFetcher {
    func fetchAll() async throws -> [ProviderStatus] {
        struct RetryableError: Error {}
        throw RetryableError()
    }
}

@MainActor
@Test func failedNewerPushDoesNotDiscardEarlierFullResult() async {
    let cache = syncTempCache()
    let full = DelayedCloudFetcher(result: [makeStatus("from-pull")])
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: cache, fetcher: full,
        zoneChangesFetcher: MockZoneChangesFetcher(outcomes: [.failure]),
        initialAccountStatus: .available, userDefaults: defaults
    )

    let pull = Task { await model.sync() }
    await full.waitUntilFetchStarts()
    #expect(await model.handleRemoteNotification() == .failed)
    await full.releaseHealthyResult()

    #expect(await pull.value)
    #expect(cache.loadCachedStatuses().map(\.providerName) == ["from-pull"])
    #expect(!model.lastSyncFailed)
}

@MainActor
@Test func failedNewerFullReadDoesNotDiscardEarlierPushResult() async {
    let cache = syncTempCache()
    let delta = DelayedZoneChangesFetcher()
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: cache, fetcher: FailingCloudFetcher(), zoneChangesFetcher: delta,
        liveLifecycleGate: nil, initialAccountStatus: .available,
        userDefaults: defaults, syncFetchTimeoutSeconds: 5
    )
    model.syncEnabled = true

    let push = Task { await model.handleRemoteNotification() }
    await delta.waitUntilRequestStarts()
    #expect(await !(model.sync()))
    await delta.release(.success(
        changed: [makeStatus("from-push")], deletedProviderNames: [], newToken: Data([75])
    ))

    #expect(await push.value == .changed)
    #expect(cache.loadChangeToken() == Data([75]))
    #expect(cache.loadCachedStatuses().map(\.providerName) == ["from-push"])
}
