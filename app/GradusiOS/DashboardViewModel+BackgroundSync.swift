import CloudKit
import Foundation
import GradusKit

enum BackgroundRefreshReadOutcome: Equatable, Sendable {
    case changed
    case unchanged
    case skipped
    case cancelled
    case unavailable
    case failed
    case storageFailure
    case timedOut

    var publicOutcome: BackgroundSyncOutcome {
        switch self {
        case .changed: .changed
        case .unchanged, .skipped, .cancelled, .unavailable: .unchanged
        case .failed, .storageFailure, .timedOut: .failed
        }
    }

    var taskSucceeded: Bool {
        switch self {
        case .changed, .unchanged, .skipped: true
        case .cancelled, .unavailable, .failed, .storageFailure, .timedOut: false
        }
    }

    var wakeOutcome: SyncWakeOutcome {
        switch self {
        case .changed: .changed
        case .unchanged: .unchanged
        case .skipped: .skipped
        case .cancelled: .cancelled
        case .unavailable: .unavailable
        case .failed: .failure
        case .storageFailure: .storageFailure
        case .timedOut: .timedOut
        }
    }
}

enum ScheduledPreflightOutcome: Equatable, Sendable {
    case ready
    case unavailable
    case cancelled
    case failed
    case timedOut
}

private enum ScheduledProbe<Value: Sendable>: Sendable {
    case value(Value)
    case failed
    case cancelled
    case timedOut
}

private struct BackgroundDeltaReadRequest {
    let fetcher: ZoneChangesFetcher
    let generation: UInt64
    let lifecycleEpoch: LiveLifecycleGate.Epoch?
    let deadline: Date
    let source: SyncWakeSource
    let diagnostics: GradusDiagnostics
}

extension DashboardViewModel {
    func handleScheduledBackgroundRefresh(
        diagnostics: GradusDiagnostics = .shared,
        budgetSeconds: TimeInterval = SyncDeadline.scheduledRefreshSeconds
    ) async -> BackgroundRefreshReadOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard mayStartBackgroundRead else {
            syncWakeRecording.record(source: .scheduled, stage: .skip, outcome: .skipped)
            return .skipped
        }

        let deadline = Date().addingTimeInterval(budgetSeconds)
        let generation = syncRequestState.generation
        let mode = requiredICloudMode
        let preflight = await scheduledPreflight(generation: generation, mode: mode)
        guard preflight == .ready else {
            let wakeOutcome: SyncWakeOutcome = switch preflight {
            case .ready: .success
            case .unavailable: .unavailable
            case .cancelled: .cancelled
            case .failed: .failure
            case .timedOut: .timedOut
            }
            syncWakeRecording.record(source: .scheduled, stage: .preflight, outcome: wakeOutcome)
            if preflight == .timedOut {
                syncWakeRecording.record(source: .scheduled, stage: .timeout, outcome: .timedOut)
            }
            return preflight.readOutcome
        }
        syncWakeRecording.record(source: .scheduled, stage: .preflight, outcome: .success)
        return await performSharedDeltaRead(
            source: .scheduled, deadline: deadline, skipRecentReceipt: true, diagnostics: diagnostics
        )
    }

    var mayStartBackgroundRead: Bool {
        requiredICloudMode.allowsLiveWork && syncEnabled && liveLifecycleGate?.isLive != false
    }

    func scheduledPreflight(
        generation: UInt64,
        mode: RequiredICloudMode,
        refreshAvailableAccount: Bool = true,
        statusTimeoutSeconds: TimeInterval = SyncDeadline.accountStatusSeconds
    ) async -> ScheduledPreflightOutcome {
        let lifecycleEpoch: LiveLifecycleGate.Epoch?
        var holdsLease = false
        defer { if holdsLease { liveLifecycleGate?.finish() } }
        if let liveLifecycleGate {
            guard let epoch = liveLifecycleGate.begin() else { return .cancelled }
            lifecycleEpoch = epoch
            holdsLease = true
        } else {
            lifecycleEpoch = nil
        }
        async let accountProbe = readScheduledAccountStatus(
            refreshAvailableAccount: refreshAvailableAccount,
            timeoutSeconds: statusTimeoutSeconds
        )
        async let authorizationProbe = readScheduledAuthorization(timeoutSeconds: statusTimeoutSeconds)
        let (accountResult, authorizationResult) = await (accountProbe, authorizationProbe)
        return applyScheduledPreflight(
            account: accountResult, authorization: authorizationResult,
            generation: generation, mode: mode, lifecycleEpoch: lifecycleEpoch
        )
    }

    private func applyScheduledPreflight(
        account: ScheduledProbe<CKAccountStatus>,
        authorization: ScheduledProbe<NotificationAuthorization>,
        generation: UInt64,
        mode: RequiredICloudMode,
        lifecycleEpoch: LiveLifecycleGate.Epoch?
    ) -> ScheduledPreflightOutcome {
        guard !Task.isCancelled,
              generation == syncRequestState.generation,
              mode == requiredICloudMode, mayStartBackgroundRead,
              lifecycleEpoch.map({ liveLifecycleGate?.isCurrent($0) == true }) ?? true
        else { return .cancelled }

        let accountStatusValue: CKAccountStatus
        switch account {
        case let .value(value): accountStatusValue = value
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        case .failed: return .failed
        }
        let authorizationValue: NotificationAuthorization
        switch authorization {
        case let .value(value): authorizationValue = value
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        case .failed: return .failed
        }

        updateAccountStatus(accountStatusValue)
        systemNotificationAuthorization = authorizationValue
        resetAlertAuthorizationRequestInProgress = false
        return accountStatusValue == .available ? .ready : .unavailable
    }

    private func readScheduledAccountStatus(
        refreshAvailableAccount: Bool,
        timeoutSeconds: TimeInterval
    ) async -> ScheduledProbe<CKAccountStatus> {
        if !refreshAvailableAccount, accountStatus == .available { return .value(.available) }
        guard let accountSource else {
            switch accountStatus {
            case .available, .noAccount, .restricted: return .value(accountStatus)
            case .couldNotDetermine, .temporarilyUnavailable: return .failed
            @unknown default: return .failed
            }
        }
        do {
            return try await .value(SyncDeadline.withTimeout(seconds: timeoutSeconds) {
                try await accountSource.currentAccountStatus()
            })
        } catch is SyncDeadlineError {
            return .timedOut
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }

    private func readScheduledAuthorization(
        timeoutSeconds: TimeInterval
    ) async -> ScheduledProbe<NotificationAuthorization> {
        guard let notificationAuthorizationSource else { return .value(systemNotificationAuthorization) }
        do {
            return try await .value(SyncDeadline.withTimeout(seconds: timeoutSeconds) {
                await notificationAuthorizationSource.currentAuthorization()
            })
        } catch is SyncDeadlineError {
            return .timedOut
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }

    func performSharedDeltaRead(
        source: SyncWakeSource,
        deadline: Date,
        skipRecentReceipt: Bool,
        diagnostics: GradusDiagnostics
    ) async -> BackgroundRefreshReadOutcome {
        guard mayStartBackgroundRead else { return .skipped }
        guard accountStatus == .available, let zoneChangesFetcher else { return .unavailable }
        guard !hasRecentScheduledReceipt(skipRecentReceipt) else {
            syncWakeRecording.record(source: source, stage: .skip, outcome: .skipped)
            return .skipped
        }
        guard deadline.timeIntervalSinceNow > 0 else {
            syncWakeRecording.record(source: source, stage: .timeout, outcome: .timedOut)
            return .timedOut
        }

        let lifecycleEpoch = captureLifecycleEpoch()
        if liveLifecycleGate != nil, lifecycleEpoch == nil {
            syncWakeRecording.record(source: source, stage: .skip, outcome: .skipped)
            return .skipped
        }
        let generation = syncRequestState.generation
        let key = SharedDeltaReadKey(accountGeneration: generation, lifecycleEpoch: lifecycleEpoch)
        let request = BackgroundDeltaReadRequest(
            fetcher: zoneChangesFetcher, generation: generation,
            lifecycleEpoch: lifecycleEpoch,
            deadline: Date().addingTimeInterval(syncFetchTimeoutSeconds),
            source: source, diagnostics: diagnostics
        )
        syncWakeRecording.record(source: source, stage: .readAdmission, outcome: .success)
        return await awaitSharedDeltaRead(key: key, waiterDeadline: deadline, request: request)
    }

    private func hasRecentScheduledReceipt(_ skipRecentReceipt: Bool) -> Bool {
        guard skipRecentReceipt, let lastSyncedAt else { return false }
        let age = Date().timeIntervalSince(lastSyncedAt)
        return age >= 0 && age < SyncDeadline.scheduledRecentReceiptSeconds
    }

    private func captureLifecycleEpoch() -> LiveLifecycleGate.Epoch? {
        guard let liveLifecycleGate, let epoch = liveLifecycleGate.begin() else { return nil }
        liveLifecycleGate.finish()
        return epoch
    }

    private func awaitSharedDeltaRead(
        key: SharedDeltaReadKey,
        waiterDeadline: Date,
        request: BackgroundDeltaReadRequest
    ) async -> BackgroundRefreshReadOutcome {
        let remaining = waiterDeadline.timeIntervalSinceNow
        do {
            return try await SyncDeadline.withTimeout(seconds: remaining) { [weak self] in
                guard let self else { return .cancelled }
                return await sharedDeltaRead.value(for: key) { @MainActor [weak self] in
                    guard let self else { return .cancelled }
                    return await runIncrementalRead(request: request)
                }
            }
        } catch is SyncDeadlineError {
            syncWakeRecording.record(source: request.source, stage: .timeout, outcome: .timedOut)
            return .timedOut
        } catch {
            return .cancelled
        }
    }

    private func runIncrementalRead(request: BackgroundDeltaReadRequest) async -> BackgroundRefreshReadOutcome {
        let operationEpoch: LiveLifecycleGate.Epoch?
        var holdsLifecycleLease = false
        defer { if holdsLifecycleLease { liveLifecycleGate?.finish() } }
        if let liveLifecycleGate {
            guard let epoch = liveLifecycleGate.begin() else { return .cancelled }
            operationEpoch = epoch
            holdsLifecycleLease = true
            guard epoch == request.lifecycleEpoch else { return .cancelled }
        } else {
            operationEpoch = nil
        }
        guard !Task.isCancelled, requiredICloudMode.allowsLiveWork, syncEnabled,
              liveLifecycleGate?.isLive != false,
              syncRequestState.generation == request.generation
        else { return .cancelled }
        guard accountStatus == .available else { return .unavailable }
        guard request.deadline.timeIntervalSinceNow > 0 else {
            syncWakeRecording.record(source: request.source, stage: .timeout, outcome: .timedOut)
            return .timedOut
        }

        syncRequestState.requestSequence &+= 1
        let sequence = syncRequestState.requestSequence
        let operation = await request.diagnostics.operation(.fetch)
        guard canApplySyncResult(
            request.generation, requestSequence: sequence, lifecycleEpoch: operationEpoch
        ) else {
            operation.finish(.cancelled)
            return .cancelled
        }
        let attempt = IncrementalSyncAttempt(
            deadline: request.deadline, generation: request.generation, requestSequence: sequence,
            lifecycleEpoch: operationEpoch, source: request.source, operation: operation
        )
        return await performIncrementalSync(
            using: request.fetcher, token: cache.loadChangeToken(),
            allowRetryOnExpiredToken: true, attempt: attempt
        )
    }
}

private extension ScheduledPreflightOutcome {
    var readOutcome: BackgroundRefreshReadOutcome {
        switch self {
        case .ready: .unchanged
        case .unavailable: .unavailable
        case .cancelled: .cancelled
        case .failed: .failed
        case .timedOut: .timedOut
        }
    }
}
