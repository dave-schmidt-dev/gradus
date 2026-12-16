import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit

@MainActor
func makeBackgroundSyncModel(
    cache: LocalCacheStore,
    probe: (any AccountStatusSource & NotificationAuthorizationSource)?,
    fetcher: ZoneChangesFetcher,
    recording: any SyncWakeRecording = NoopSyncWakeRecording(),
    initialAccountStatus: CKAccountStatus = .available,
    syncFetchTimeoutSeconds: TimeInterval = SyncDeadline.foregroundFetchSeconds,
    test: String = #function
) -> DashboardViewModel {
    let defaults = syncIsolatedDefaults(test)
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    defaults.set(true, forKey: DashboardViewModel.notificationsEnabledKey)
    let model = DashboardViewModel(
        cache: cache,
        accountSource: probe,
        zoneChangesFetcher: fetcher,
        notificationAuthorizationSource: probe,
        liveLifecycleGate: nil,
        syncWakeRecording: recording,
        initialAccountStatus: initialAccountStatus,
        userDefaults: defaults,
        syncFetchTimeoutSeconds: syncFetchTimeoutSeconds
    )
    model.syncEnabled = true
    return model
}

actor SuspendedBackgroundSyncPreflightProbe: AccountStatusSource, NotificationAuthorizationSource {
    private var accountContinuation: CheckedContinuation<CKAccountStatus, Never>?
    private var authorizationContinuation: CheckedContinuation<NotificationAuthorization, Never>?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var accountStarted = false
    private var authorizationStarted = false

    func currentAccountStatus() async throws -> CKAccountStatus {
        accountStarted = true
        signalStarted()
        return await withCheckedContinuation { accountContinuation = $0 }
    }

    func currentAuthorization() async -> NotificationAuthorization {
        authorizationStarted = true
        signalStarted()
        return await withCheckedContinuation { authorizationContinuation = $0 }
    }

    func waitForBothChecks() async {
        if accountStarted, authorizationStarted { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release(account: CKAccountStatus, authorization: NotificationAuthorization) {
        accountContinuation?.resume(returning: account)
        authorizationContinuation?.resume(returning: authorization)
        accountContinuation = nil
        authorizationContinuation = nil
    }

    private func signalStarted() {
        guard accountStarted, authorizationStarted else { return }
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

actor SuspendedSharedReadOperation {
    private var continuation: CheckedContinuation<BackgroundRefreshReadOutcome, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var started = false
    private(set) var callCount = 0

    func read() async -> BackgroundRefreshReadOutcome {
        callCount += 1
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitForStart() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        continuation?.resume(returning: .changed)
        continuation = nil
    }
}

actor BackgroundSyncPreflightProbe: AccountStatusSource, NotificationAuthorizationSource {
    private let account: CKAccountStatus
    private(set) var accountReadCount = 0
    private(set) var authorizationReadCount = 0

    init(account: CKAccountStatus) {
        self.account = account
    }

    func currentAccountStatus() async throws -> CKAccountStatus {
        accountReadCount += 1
        return account
    }

    func currentAuthorization() async -> NotificationAuthorization {
        authorizationReadCount += 1
        return .authorized
    }
}

actor ScaledBackgroundSyncPreflightProbe: AccountStatusSource, NotificationAuthorizationSource {
    private let delayNanoseconds: UInt64
    private(set) var accountReadCount = 0
    private(set) var authorizationReadCount = 0

    init(delayNanoseconds: UInt64) {
        self.delayNanoseconds = delayNanoseconds
    }

    func currentAccountStatus() async throws -> CKAccountStatus {
        accountReadCount += 1
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        return .available
    }

    func currentAuthorization() async -> NotificationAuthorization {
        authorizationReadCount += 1
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        return .authorized
    }
}

actor ImmediateBackgroundDeltaFetcher: ZoneChangesFetcher {
    private let outcome: ZoneChangesOutcome
    private(set) var callCount = 0

    init(_ outcome: ZoneChangesOutcome) {
        self.outcome = outcome
    }

    func fetchZoneChanges(sinceToken _: Data?) async -> ZoneChangesOutcome {
        callCount += 1
        return outcome
    }
}

actor ScaledBackgroundDeltaFetcher: ZoneChangesFetcher {
    private let delayNanoseconds: UInt64
    private let outcome: ZoneChangesOutcome
    private(set) var callCount = 0

    init(delayNanoseconds: UInt64, outcome: ZoneChangesOutcome) {
        self.delayNanoseconds = delayNanoseconds
        self.outcome = outcome
    }

    func fetchZoneChanges(sinceToken _: Data?) async -> ZoneChangesOutcome {
        callCount += 1
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        return outcome
    }
}

actor SuspendedBackgroundDeltaFetcher: ZoneChangesFetcher {
    private var continuations: [Int: CheckedContinuation<ZoneChangesOutcome, Never>] = [:]
    private var returnWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var callCount = 0
    private var returnCount = 0
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func fetchZoneChanges(sinceToken _: Data?) async -> ZoneChangesOutcome {
        let call = callCount
        callCount += 1
        resumeReached(&callWaiters, count: callCount)
        let outcome = await withCheckedContinuation { continuations[call] = $0 }
        returnCount += 1
        resumeReached(&returnWaiters, count: returnCount)
        return outcome
    }

    func waitForCallCount(_ expected: Int) async {
        if callCount >= expected { return }
        await withCheckedContinuation { callWaiters.append((expected, $0)) }
    }

    func waitForReturnCount(_ expected: Int) async {
        if returnCount >= expected { return }
        await withCheckedContinuation { returnWaiters.append((expected, $0)) }
    }

    func release(_ call: Int, with outcome: ZoneChangesOutcome) {
        continuations.removeValue(forKey: call)?.resume(returning: outcome)
    }

    private func resumeReached(
        _ waiters: inout [(Int, CheckedContinuation<Void, Never>)], count: Int
    ) {
        let reached = waiters.filter { count >= $0.0 }
        waiters.removeAll { count >= $0.0 }
        reached.forEach { $0.1.resume() }
    }
}

final class BackgroundSyncWakeRecorder: SyncWakeRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [BackgroundSyncWakeEvent] = []

    var events: [BackgroundSyncWakeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }

    func record(source: SyncWakeSource, stage: SyncWakeStage, outcome: SyncWakeOutcome) {
        lock.lock()
        storedEvents.append(BackgroundSyncWakeEvent(source: source, stage: stage, outcome: outcome))
        lock.unlock()
    }
}

struct BackgroundSyncWakeEvent {
    let source: SyncWakeSource
    let stage: SyncWakeStage
    let outcome: SyncWakeOutcome
}

actor HeldSubscriptionDatabase: SubscriptionDatabase {
    private var firstSaveContinuation: CheckedContinuation<Void, Never>?
    private var firstSaveWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstReturnWaiters: [CheckedContinuation<Void, Never>] = []
    private var saveCount = 0
    private var returnCount = 0

    func saveSubscription(_: CKSubscription) async throws {
        saveCount += 1
        if saveCount == 1 {
            let waiters = firstSaveWaiters
            firstSaveWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { firstSaveContinuation = $0 }
        }
        returnCount += 1
        if returnCount == 1 {
            let waiters = firstReturnWaiters
            firstReturnWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func deleteSubscription(withID _: CKSubscription.ID) async throws {}

    func waitForFirstSave() async {
        if saveCount > 0 { return }
        await withCheckedContinuation { firstSaveWaiters.append($0) }
    }

    func waitForFirstReturn() async {
        if returnCount > 0 { return }
        await withCheckedContinuation { firstReturnWaiters.append($0) }
    }

    func releaseFirstSave() {
        firstSaveContinuation?.resume()
        firstSaveContinuation = nil
    }
}
