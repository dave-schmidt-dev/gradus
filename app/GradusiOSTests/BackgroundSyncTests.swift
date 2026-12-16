import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

@MainActor
struct BackgroundSyncTests {
    @Test func scheduledColdRefreshPreflightsAndCommitsWithoutPush() async {
        let cache = syncTempCache()
        let status = makeStatus("scheduled")
        let probe = BackgroundSyncPreflightProbe(account: .available)
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [status], deletedProviderNames: [], newToken: Data([41])
        ))
        let recording = BackgroundSyncWakeRecorder()
        let model = makeBackgroundSyncModel(
            cache: cache, probe: probe, fetcher: fetcher, recording: recording,
            initialAccountStatus: .couldNotDetermine
        )

        #expect(await model.handleScheduledBackgroundRefresh() == .changed)
        #expect(await probe.accountReadCount == 1)
        #expect(await probe.authorizationReadCount == 1)
        #expect(await fetcher.callCount == 1)
        #expect(cache.loadCachedStatuses().map(\.providerName) == ["scheduled"])
        #expect(cache.loadChangeToken() == Data([41]))
        #expect(recording.events.filter { $0.stage == .diskCommit && $0.outcome == .success }.count == 1)
    }

    @Test func recentScheduledReceiptSkipsButPushStillReads() async {
        let cache = syncTempCache()
        try? cache.saveCachedStatuses([makeStatus("recent")], syncedAt: Date())
        let probe = BackgroundSyncPreflightProbe(account: .available)
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [], deletedProviderNames: [], newToken: Data([42])
        ))
        let model = makeBackgroundSyncModel(cache: cache, probe: probe, fetcher: fetcher)

        #expect(await model.handleScheduledBackgroundRefresh() == .skipped)
        #expect(await fetcher.callCount == 0)
        #expect(await model.handleRemoteNotification() == .unchanged)
        #expect(await fetcher.callCount == 1)
    }

    @Test func unavailableAccountSkipsCloudReadWithTypedReason() async {
        let probe = BackgroundSyncPreflightProbe(account: .noAccount)
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [makeStatus("should-not-write")], deletedProviderNames: [], newToken: Data([43])
        ))
        let model = makeBackgroundSyncModel(cache: syncTempCache(), probe: probe, fetcher: fetcher)

        #expect(await model.handleScheduledBackgroundRefresh() == .unavailable)
        #expect(await fetcher.callCount == 0)
    }

    @Test func scheduledPreflightWaitsForBothStatusChecksBeforeDeltaRead() async {
        let probe = SuspendedBackgroundSyncPreflightProbe()
        let fetcher = SuspendedBackgroundDeltaFetcher()
        let model = makeBackgroundSyncModel(cache: syncTempCache(), probe: probe, fetcher: fetcher)
        let refresh = Task { await model.handleScheduledBackgroundRefresh() }

        await probe.waitForBothChecks()
        #expect(await fetcher.callCount == 0)
        await probe.release(account: .available, authorization: .authorized)
        await fetcher.waitForCallCount(1)
        #expect(await fetcher.callCount == 1)
        await fetcher.release(0, with: .success(
            changed: [makeStatus("after-preflight")], deletedProviderNames: [], newToken: Data([46])
        ))

        #expect(await refresh.value == .changed)
        #expect(model.providers.map(\.providerName) == ["after-preflight"])
    }

    @Test func scheduledColdRefreshRunsScaledPreflightAndDeltaWithinOneBudget() async {
        let cache = syncTempCache()
        let probe = ScaledBackgroundSyncPreflightProbe(delayNanoseconds: 40_000_000)
        let fetcher = ScaledBackgroundDeltaFetcher(
            delayNanoseconds: 185_000_000,
            outcome: .success(
                changed: [makeStatus("scaled-scheduled")],
                deletedProviderNames: [], newToken: Data([53])
            )
        )
        let model = makeBackgroundSyncModel(
            cache: cache, probe: probe, fetcher: fetcher,
            initialAccountStatus: .couldNotDetermine, syncFetchTimeoutSeconds: 0.3
        )

        #expect(await model.handleScheduledBackgroundRefresh(budgetSeconds: 0.35) == .changed)
        #expect(await probe.accountReadCount == 1)
        #expect(await probe.authorizationReadCount == 1)
        #expect(await fetcher.callCount == 1)
        #expect(cache.loadCachedStatuses().map(\.providerName) == ["scaled-scheduled"])
        #expect(cache.loadChangeToken() == Data([53]))
    }

    @Test func lateAccountProbeCannotOverwriteNewerAccountDecision() async {
        let probe = SuspendedBackgroundSyncPreflightProbe()
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [makeStatus("stale-account")], deletedProviderNames: [], newToken: Data([47])
        ))
        let model = makeBackgroundSyncModel(
            cache: syncTempCache(), probe: probe, fetcher: fetcher,
            initialAccountStatus: .available
        )
        let refresh = Task { await model.handleScheduledBackgroundRefresh() }
        await probe.waitForBothChecks()
        model.updateAccountStatus(.noAccount)
        await probe.release(account: .available, authorization: .authorized)

        #expect(await refresh.value == .cancelled)
        #expect(model.accountStatus == .noAccount)
        #expect(await fetcher.callCount == 0)
    }

    @Test func lateStatusProbeCannotUndoConsentRevocation() async {
        let probe = SuspendedBackgroundSyncPreflightProbe()
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [makeStatus("stale-consent")], deletedProviderNames: [], newToken: Data([48])
        ))
        let model = makeBackgroundSyncModel(cache: syncTempCache(), probe: probe, fetcher: fetcher)
        let refresh = Task { await model.handleScheduledBackgroundRefresh() }
        await probe.waitForBothChecks()
        model.syncEnabled = false
        await probe.release(account: .available, authorization: .authorized)

        #expect(await refresh.value == .cancelled)
        #expect(model.requiredICloudMode == .awaitingConfirmation)
        #expect(await fetcher.callCount == 0)
    }

    private func expectBothWaiters(_ model: DashboardViewModel) async {
        let deadline = Date().addingTimeInterval(2)
        while model.sharedDeltaRead.activeWaiterCount < 2, Date() < deadline { await Task.yield() }
        #expect(model.sharedDeltaRead.activeWaiterCount == 2)
    }

    @Test func pushOwnerAndScheduledWaiterShareOneRead() async {
        let probe = BackgroundSyncPreflightProbe(account: .available)
        let fetcher = SuspendedBackgroundDeltaFetcher()
        let recording = BackgroundSyncWakeRecorder()
        let model = makeBackgroundSyncModel(
            cache: syncTempCache(), probe: probe, fetcher: fetcher, recording: recording
        )
        let push = Task { await model.handleRemoteNotification() }
        await fetcher.waitForCallCount(1)
        let scheduled = Task { await model.handleScheduledBackgroundRefresh() }
        await expectBothWaiters(model)
        await fetcher.release(0, with: .success(
            changed: [makeStatus("both-wakes")], deletedProviderNames: [], newToken: Data([49])
        ))

        #expect(await push.value == .changed)
        #expect(await scheduled.value == .changed)
        #expect(await fetcher.callCount == 1)
        #expect(recording.events.filter { $0.stage == .diskCommit && $0.outcome == .success }.count == 1)
    }

    @Test func scheduledOwnerAndPushWaiterShareOneRead() async {
        let probe = BackgroundSyncPreflightProbe(account: .available)
        let fetcher = SuspendedBackgroundDeltaFetcher()
        let recording = BackgroundSyncWakeRecorder()
        let model = makeBackgroundSyncModel(
            cache: syncTempCache(), probe: probe, fetcher: fetcher, recording: recording
        )
        let scheduled = Task { await model.handleScheduledBackgroundRefresh() }
        await fetcher.waitForCallCount(1)
        let push = Task { await model.handleRemoteNotification() }
        await expectBothWaiters(model)
        await fetcher.release(0, with: .success(
            changed: [makeStatus("both-wakes")], deletedProviderNames: [], newToken: Data([50])
        ))

        #expect(await scheduled.value == .changed)
        #expect(await push.value == .changed)
        #expect(await fetcher.callCount == 1)
        #expect(recording.events.filter { $0.stage == .diskCommit && $0.outcome == .success }.count == 1)
    }

    @Test func olderAccountAndEpochWaitersCannotCancelCurrentRead() async {
        await assertStaleKeyCannotSupersedeCurrentRead(
            staleKey: SharedDeltaReadKey(accountGeneration: 1, lifecycleEpoch: 2)
        )
        await assertStaleKeyCannotSupersedeCurrentRead(
            staleKey: SharedDeltaReadKey(accountGeneration: 2, lifecycleEpoch: 1)
        )
    }

    @Test func timedOutZoneSetupIsRecordedOnceAfterItsLateReturn() async {
        let database = HeldSubscriptionDatabase()
        let zone = CKRecordZone.ID(zoneName: CloudKitConstants.zoneName, ownerName: CKCurrentUserDefaultName)
        let manager = CKSubscriptionManager(database: database, zoneID: zone)
        let recording = BackgroundSyncWakeRecorder()
        let defaults = syncIsolatedDefaults()
        defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
        defaults.set(false, forKey: DashboardViewModel.notificationsEnabledKey)
        let model = DashboardViewModel(
            cache: syncTempCache(), subscriptionManager: manager,
            liveLifecycleGate: nil, syncWakeRecording: recording,
            initialAccountStatus: .available, userDefaults: defaults,
            syncFetchTimeoutSeconds: 0.02
        )
        model.syncEnabled = true
        let reconciliation = Task { await model.reconcileLiveLifecycle() }

        await database.waitForFirstSave()
        await reconciliation.value
        let zoneEvents = recording.events.filter { $0.stage == .subscription }
        #expect(zoneEvents.map(\.outcome) == [.timedOut])

        await database.releaseFirstSave()
        await database.waitForFirstReturn()
        #expect(recording.events.filter { $0.stage == .subscription }.map(\.outcome) == [.timedOut])
    }

    private func assertStaleKeyCannotSupersedeCurrentRead(staleKey: SharedDeltaReadKey) async {
        let shared = SharedDeltaRead()
        let operation = SuspendedSharedReadOperation()
        let current = Task {
            await shared.value(for: SharedDeltaReadKey(accountGeneration: 2, lifecycleEpoch: 2)) {
                await operation.read()
            }
        }
        await operation.waitForStart()
        let stale = Task {
            await shared.value(for: staleKey) { await operation.read() }
        }

        #expect(await stale.value == .cancelled)
        #expect(shared.activeWaiterCount == 1)
        #expect(await operation.callCount == 1)
        await operation.release()
        #expect(await current.value == .changed)
    }

    @Test func cancellingOneSharedCallerLeavesTheReadForItsPeer() async {
        let fetcher = SuspendedBackgroundDeltaFetcher()
        let model = makeBackgroundSyncModel(cache: syncTempCache(), probe: nil, fetcher: fetcher)
        let owner = Task { await model.handleRemoteNotification() }
        await fetcher.waitForCallCount(1)
        let waiter = Task { await model.handleRemoteNotification() }
        await expectBothWaiters(model)

        owner.cancel()
        #expect(await owner.value == .unchanged)
        #expect(model.sharedDeltaRead.activeWaiterCount == 1)
        await fetcher.release(0, with: .success(
            changed: [makeStatus("shared")], deletedProviderNames: [], newToken: Data([44])
        ))

        #expect(await waiter.value == .changed)
        #expect(await fetcher.callCount == 1)
        #expect(model.providers.map(\.providerName) == ["shared"])
    }

    @Test func cancelledOwnerCanBeReplacedAndLateReplyCannotCommit() async {
        let fetcher = SuspendedBackgroundDeltaFetcher()
        let cache = syncTempCache()
        let previous = Data([50])
        try? cache.saveChangeToken(previous)
        let model = makeBackgroundSyncModel(cache: cache, probe: nil, fetcher: fetcher)
        let owner = Task { await model.handleRemoteNotification() }
        await fetcher.waitForCallCount(1)
        owner.cancel()
        #expect(await owner.value == .unchanged)

        let replacement = Task { await model.handleRemoteNotification() }
        await fetcher.waitForCallCount(2)
        await fetcher.release(1, with: .success(
            changed: [makeStatus("current")], deletedProviderNames: [], newToken: Data([51])
        ))
        #expect(await replacement.value == .changed)
        await fetcher.release(0, with: .success(
            changed: [makeStatus("late")], deletedProviderNames: [], newToken: Data([52])
        ))
        await fetcher.waitForReturnCount(2)

        #expect(model.providers.map(\.providerName) == ["current"])
        #expect(cache.loadCachedStatuses().map(\.providerName) == ["current"])
        #expect(cache.loadChangeToken() == Data([51]))
    }
}

extension BackgroundSyncTests {
    @Test func scheduledReadInvalidatedByAccountTurnoverDoesNotCommit() async {
        let cache = syncTempCache()
        let cached = makeStatus("before-turnover")
        let priorToken = Data([61])
        try? cache.saveCachedStatuses([cached], syncedAt: Date().addingTimeInterval(-600))
        try? cache.saveChangeToken(priorToken)
        let fetcher = SuspendedBackgroundDeltaFetcher()
        let model = makeBackgroundSyncModel(
            cache: cache, probe: BackgroundSyncPreflightProbe(account: .available), fetcher: fetcher
        )
        let refresh = Task { await model.handleScheduledBackgroundRefresh() }
        await fetcher.waitForCallCount(1)

        model.updateAccountStatus(.noAccount)
        await fetcher.release(0, with: .success(
            changed: [makeStatus("stale-after-turnover")], deletedProviderNames: [], newToken: Data([62])
        ))

        #expect(await refresh.value == .cancelled)
        #expect(model.accountStatus == .noAccount)
        #expect(model.providers.map(\.providerName) == ["before-turnover"])
        #expect(cache.loadCachedStatuses().map(\.providerName) == ["before-turnover"])
        #expect(cache.loadChangeToken() == priorToken)
    }

    @Test func latePushPreflightCannotRestorePreviousAccountStatus() async {
        let probe = SuspendedBackgroundSyncPreflightProbe()
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [makeStatus("stale-push")], deletedProviderNames: [], newToken: Data([63])
        ))
        let model = makeBackgroundSyncModel(
            cache: syncTempCache(), probe: probe, fetcher: fetcher,
            initialAccountStatus: .noAccount
        )
        let push = Task { await model.handleBackgroundRemoteNotification() }
        await probe.waitForBothChecks()

        model.updateAccountStatus(.restricted)
        await probe.release(account: .available, authorization: .authorized)

        #expect(await push.value == .unchanged)
        #expect(model.accountStatus == .restricted)
        #expect(await fetcher.callCount == 0)
    }

    @Test func backgroundPushKeepsKnownAvailableAccountFastPath() async {
        let probe = BackgroundSyncPreflightProbe(account: .available)
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [], deletedProviderNames: [], newToken: Data([64])
        ))
        let model = makeBackgroundSyncModel(
            cache: syncTempCache(), probe: probe, fetcher: fetcher
        )

        #expect(await model.handleBackgroundRemoteNotification() == .unchanged)
        #expect(await probe.accountReadCount == 0)
        #expect(await probe.authorizationReadCount == 1)
        #expect(await fetcher.callCount == 1)
    }

    @Test func coldPushPreflightUsesTheInjectedProbeTimeout() async {
        let probe = SuspendedBackgroundSyncPreflightProbe()
        let fetcher = ImmediateBackgroundDeltaFetcher(.success(
            changed: [makeStatus("must-not-write")], deletedProviderNames: [], newToken: Data([65])
        ))
        let model = makeBackgroundSyncModel(
            cache: syncTempCache(), probe: probe, fetcher: fetcher,
            initialAccountStatus: .noAccount, syncFetchTimeoutSeconds: 0.01
        )
        let push = Task { await model.handleBackgroundRemoteNotification() }
        await probe.waitForBothChecks()

        #expect(await push.value == .failed)
        await probe.release(account: .available, authorization: .authorized)
        #expect(model.accountStatus == .noAccount)
        #expect(await fetcher.callCount == 0)
    }
}
