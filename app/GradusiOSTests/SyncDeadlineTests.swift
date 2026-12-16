import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

private actor PendingValue {
    private var continuation: CheckedContinuation<Int, Never>?

    func wait() async -> Int {
        await withCheckedContinuation { continuation = $0 }
    }

    func release(_ value: Int) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

private actor PendingAccountStatusSource: AccountStatusSource {
    private var continuation: CheckedContinuation<CKAccountStatus, Never>?

    func currentAccountStatus() async throws -> CKAccountStatus {
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume(returning: .available)
        continuation = nil
    }
}

private actor SuspendedDeltaFetcher: ZoneChangesFetcher {
    private let firstOutcome: ZoneChangesOutcome
    private var continuation: CheckedContinuation<ZoneChangesOutcome, Never>?
    private(set) var callCount = 0
    private(set) var firstReadStarted = false

    init(firstOutcome: ZoneChangesOutcome) {
        self.firstOutcome = firstOutcome
    }

    func fetchZoneChanges(sinceToken _: Data?) async -> ZoneChangesOutcome {
        callCount += 1
        guard callCount == 1 else { return firstOutcome }
        firstReadStarted = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitForFirstRead() async {
        while !firstReadStarted { await Task.yield() }
    }

    func releaseFirstRead() {
        continuation?.resume(returning: firstOutcome)
        continuation = nil
    }
}

private actor PushPreflightProbe: AccountStatusSource, NotificationAuthorizationSource {
    private let returnedAccountStatus: CKAccountStatus
    private(set) var accountReadCount = 0
    private(set) var authorizationReadCount = 0

    init(returnedAccountStatus: CKAccountStatus = .available) {
        self.returnedAccountStatus = returnedAccountStatus
    }

    func currentAccountStatus() async throws -> CKAccountStatus {
        accountReadCount += 1
        return returnedAccountStatus
    }

    func currentAuthorization() async -> NotificationAuthorization {
        authorizationReadCount += 1
        return .authorized
    }
}

private final class SubmittedZoneOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var submittedOperation: CKFetchRecordZoneChangesOperation?

    func store(_ operation: CKFetchRecordZoneChangesOperation) {
        lock.lock()
        submittedOperation = operation
        lock.unlock()
    }

    func wait() async -> CKFetchRecordZoneChangesOperation {
        while true {
            let current = lock.withLock { submittedOperation }
            if let current { return current }
            await Task.yield()
        }
    }
}

@Test func deadlineReturnsWithoutJoiningAnUncooperativeRead() async throws {
    let pending = PendingValue()
    do {
        _ = try await SyncDeadline.withTimeout(seconds: 0.01) {
            await pending.wait()
        }
        Issue.record("A suspended read unexpectedly completed before the deadline.")
    } catch is SyncDeadlineError {
        await pending.release(7)
    }
}

@Test func callerCancellationReturnsBeforeTheTransportResumes() async throws {
    let pending = PendingValue()
    let read = Task {
        try await SyncDeadline.withTimeout(seconds: 5) {
            await pending.wait()
        }
    }
    read.cancel()

    do {
        _ = try await read.value
        Issue.record("A cancelled read unexpectedly returned a value.")
    } catch is CancellationError {
        await pending.release(8)
    }
}

@Test func startupAccountProbeHasAnIndependentDeadline() async throws {
    let source = PendingAccountStatusSource()
    let bounded = BoundedAccountStatusSource(source: source, timeoutSeconds: 0.01)

    do {
        _ = try await bounded.currentAccountStatus()
        Issue.record("A suspended account probe unexpectedly completed.")
    } catch is SyncDeadlineError {
        await source.release()
    }
}

@Test func zoneBridgeFailsWhenOverallSuccessHasNoZoneResult() async {
    let zoneID = CKRecordZone.ID(zoneName: "GradusZone", ownerName: CKCurrentUserDefaultName)
    let submitted = SubmittedZoneOperation()
    let fetcher = CKZoneChangesFetcher(zoneID: zoneID) { submitted.store($0) }
    let read = Task { await fetcher.fetchZoneChanges(sinceToken: nil) }
    let operation = await submitted.wait()

    operation.fetchRecordZoneChangesResultBlock?(.success(()))

    guard case .failure = await read.value else {
        Issue.record("An overall success without a zone callback must fail.")
        return
    }
}

@Test func zoneBridgeKeepsSpecificTokenExpiryOverGenericOperationFailure() async {
    let zoneID = CKRecordZone.ID(zoneName: "GradusZone", ownerName: CKCurrentUserDefaultName)
    let submitted = SubmittedZoneOperation()
    let fetcher = CKZoneChangesFetcher(zoneID: zoneID) { submitted.store($0) }
    let read = Task { await fetcher.fetchZoneChanges(sinceToken: nil) }
    let operation = await submitted.wait()

    operation.recordZoneFetchResultBlock?(zoneID, .failure(CKError(.changeTokenExpired)))
    operation.fetchRecordZoneChangesResultBlock?(.failure(CKError(.partialFailure)))

    guard case .changeTokenExpired = await read.value else {
        Issue.record("The zone-specific token expiry must be preserved.")
        return
    }
}

@Test func successfulZoneResultWinsOverLateOverallFailure() async {
    let completion = CKZoneFetchCompletion()
    let operation = CKFetchRecordZoneChangesOperation(recordZoneIDs: [])
    let outcome: ZoneChangesOutcome = await withCheckedContinuation { continuation in
        _ = completion.install(continuation, operation: operation)
        completion.setNewToken(Data([55]))
        completion.finish(with: .failure)
    }

    guard case let .successWithPresence(_, _, _, _, token) = outcome else {
        Issue.record("A successful zone result must win over a late overall error.")
        return
    }
    #expect(token == Data([55]))
}

@Test func cancelledZoneBridgeRejectsLateCallbacks() async {
    let zoneID = CKRecordZone.ID(zoneName: "GradusZone", ownerName: CKCurrentUserDefaultName)
    let submitted = SubmittedZoneOperation()
    let fetcher = CKZoneChangesFetcher(zoneID: zoneID, cancellationEnabled: true) { submitted.store($0) }
    let read = Task { await fetcher.fetchZoneChanges(sinceToken: nil) }
    let operation = await submitted.wait()
    read.cancel()

    let cancelledOutcome = await read.value
    #expect(operation.isCancelled)
    operation.recordZoneFetchResultBlock?(zoneID, .failure(CKError(.changeTokenExpired)))
    operation.fetchRecordZoneChangesResultBlock?(.failure(CKError(.partialFailure)))

    guard case .failure = cancelledOutcome else {
        Issue.record("Cancellation must finish the bridge before late CloudKit callbacks.")
        return
    }
}

@Test func defaultMacBridgeDoesNotCancelTransportWithItsWaiter() async {
    let zoneID = CKRecordZone.ID(zoneName: "GradusZone", ownerName: CKCurrentUserDefaultName)
    let submitted = SubmittedZoneOperation()
    let fetcher = CKZoneChangesFetcher(zoneID: zoneID, cancellationEnabled: false) {
        submitted.store($0)
    }
    let read = Task { await fetcher.fetchZoneChanges(sinceToken: nil) }
    let operation = await submitted.wait()
    read.cancel()
    await Task.yield()

    #expect(!operation.isCancelled)
    operation.recordZoneFetchResultBlock?(zoneID, .failure(CKError(.zoneNotFound)))
    operation.fetchRecordZoneChangesResultBlock?(.failure(CKError(.partialFailure)))

    guard case .zoneNotFound = await read.value else {
        Issue.record("Default Mac behavior must accept the zone result after waiter cancellation.")
        return
    }
}

@MainActor
@Test func cancellingCoalescedDeltaWaiterDoesNotCancelTheOwner() async {
    let cache = syncTempCache()
    let cached = makeStatus("cached")
    try? cache.saveCachedStatuses([cached], syncedAt: Date())
    let previousToken = Data([31])
    try? cache.saveChangeToken(previousToken)
    let nextToken = Data([32])
    let delta = SuspendedDeltaFetcher(firstOutcome: .success(
        changed: [makeStatus("new")], deletedProviderNames: [], newToken: nextToken
    ))
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: cache, zoneChangesFetcher: delta, liveLifecycleGate: nil,
        initialAccountStatus: .available,
        userDefaults: defaults, syncFetchTimeoutSeconds: 5
    )
    model.syncEnabled = true

    let owner = Task { await model.handleRemoteNotification() }
    await delta.waitForFirstRead()
    let waiter = Task { await model.handleRemoteNotification() }
    let admissionLimit = Date().addingTimeInterval(2)
    while model.sharedDeltaRead.activeWaiterCount < 2, Date() < admissionLimit { await Task.yield() }
    #expect(model.sharedDeltaRead.activeWaiterCount == 2)
    waiter.cancel()
    // The caller must detach before the shared transport returns. Only the
    // remaining caller can report a change after the new token is saved.
    let detached = try? await SyncDeadline.withTimeout(seconds: 1) { await waiter.value }
    #expect(detached == .unchanged)
    #expect(model.sharedDeltaRead.activeWaiterCount == 1)
    #expect(cache.loadChangeToken() == previousToken)
    await delta.releaseFirstRead()

    #expect(await owner.value == .changed)
    #expect(await waiter.value == .unchanged)
    #expect(await delta.callCount == 1)
    #expect(model.providers.map(\.providerName) == ["cached", "new"])
    #expect(cache.loadCachedStatuses().map(\.providerName).sorted() == ["cached", "new"])
    #expect(cache.loadChangeToken() == nextToken)
    #expect(previousToken != nextToken)
}

@MainActor
@Test func accountTurnoverFencesSuspendedDeltaBeforeItCanCommit() async {
    let cache = syncTempCache()
    let cached = makeStatus("cached")
    let previousSyncDate = Date(timeIntervalSince1970: 1_780_000_000)
    try? cache.saveCachedStatuses([cached], syncedAt: previousSyncDate)
    let previousToken = Data([41])
    try? cache.saveChangeToken(previousToken)
    let delta = SuspendedDeltaFetcher(firstOutcome: .success(
        changed: [makeStatus("old-account")], deletedProviderNames: [], newToken: Data([42])
    ))
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: cache, zoneChangesFetcher: delta, liveLifecycleGate: nil,
        initialAccountStatus: .available,
        userDefaults: defaults, syncFetchTimeoutSeconds: 5
    )
    model.syncEnabled = true

    let read = Task { await model.handleRemoteNotification() }
    await delta.waitForFirstRead()
    model.updateAccountStatus(.noAccount)
    model.updateAccountStatus(.available)
    await delta.releaseFirstRead()

    #expect(await read.value == .unchanged)
    #expect(model.providers.map(\.providerName) == ["cached"])
    #expect(cache.loadCachedStatuses().map(\.providerName) == ["cached"])
    #expect(cache.lastSyncedAt() == previousSyncDate)
    #expect(cache.loadChangeToken() == previousToken)
}

@MainActor
@Test func coldPushDoesNotProbeBeforeRequiredICloudConfirmation() async {
    let probe = PushPreflightProbe()
    let defaults = syncIsolatedDefaults()
    defaults.set(false, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: syncTempCache(), accountSource: probe,
        notificationAuthorizationSource: probe, initialAccountStatus: .couldNotDetermine,
        userDefaults: defaults
    )

    #expect(model.requiredICloudMode == .awaitingConfirmation)
    #expect(await model.handleBackgroundRemoteNotification() == .unchanged)
    #expect(await probe.accountReadCount == 0)
    #expect(await probe.authorizationReadCount == 0)
}

@MainActor
@Test func coldPushDoesNotProbeWhileLiveLifecycleIsSuspended() async {
    let probe = PushPreflightProbe()
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let gate = LiveLifecycleGate(initiallySuspended: true)
    let model = DashboardViewModel(
        cache: syncTempCache(), accountSource: probe,
        notificationAuthorizationSource: probe, liveLifecycleGate: gate,
        initialAccountStatus: .couldNotDetermine, userDefaults: defaults
    )

    #expect(await model.handleBackgroundRemoteNotification() == .unchanged)
    #expect(await probe.accountReadCount == 0)
    #expect(await probe.authorizationReadCount == 0)
}

@MainActor
@Test func coldPushRechecksPreviouslySignedOutAccount() async {
    let cache = syncTempCache()
    let probe = PushPreflightProbe()
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: cache, accountSource: probe,
        zoneChangesFetcher: MockZoneChangesFetcher(outcomes: [.success(
            changed: [makeStatus("restored")], deletedProviderNames: [], newToken: Data([74])
        )]),
        initialAccountStatus: .noAccount, userDefaults: defaults
    )

    #expect(await model.handleBackgroundRemoteNotification() == .changed)
    #expect(await probe.accountReadCount == 1)
    #expect(cache.loadChangeToken() == Data([74]))
}

@MainActor
@Test func coldPushRejectsReturnedTransientAccountStatusWithoutConsumingDelta() async {
    let cache = syncTempCache()
    let oldToken = Data([76])
    try? cache.saveChangeToken(oldToken)
    let probe = PushPreflightProbe(returnedAccountStatus: .temporarilyUnavailable)
    let defaults = syncIsolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let delta = MockZoneChangesFetcher(outcomes: [.success(
        changed: [makeStatus("must-not-commit")], deletedProviderNames: [], newToken: Data([77])
    )])
    let model = DashboardViewModel(
        cache: cache, accountSource: probe, zoneChangesFetcher: delta,
        initialAccountStatus: .noAccount, userDefaults: defaults
    )

    #expect(await model.handleBackgroundRemoteNotification() == .failed)
    #expect(await probe.accountReadCount == 1)
    #expect(delta.tokensRequested.isEmpty)
    #expect(cache.loadChangeToken() == oldToken)
    #expect(cache.loadCachedStatuses().isEmpty)
    #expect(model.iCloudAvailability == .tryAgain)
}
