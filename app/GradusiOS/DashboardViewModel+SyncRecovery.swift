import Foundation
import GradusKit

struct IncrementalSyncAttempt {
    let deadline: Date
    let generation: UInt64
    let requestSequence: UInt64
    let lifecycleEpoch: LiveLifecycleGate.Epoch?
    let source: SyncWakeSource
    let operation: GradusDiagnosticsOperation
    var replacesProviderSet = false
}

struct FullSyncAttempt {
    let generation: UInt64
    let requestSequence: UInt64
    let lifecycleEpoch: LiveLifecycleGate.Epoch?
    let source: SyncWakeSource
    let operation: GradusDiagnosticsOperation
}

/// Account or consent changes invalidate every older request. A concurrent
/// read can supersede an earlier one only after its own result is durable.
struct DashboardSyncRequestState {
    var generation: UInt64 = 0
    var requestSequence: UInt64 = 0
    var lastCommittedSequence: UInt64 = 0
    var fullID: UUID?
    var fullTask: Task<Bool, Never>?
}

extension DashboardViewModel {
    func initializeCachedDashboardState() {
        allProviders = cache.loadCachedStatuses().uniquedByProviderName()
        evaluateResetStatuses(allProviders, schedule: false)
        providers = Self.presentedProviders(
            allProviders,
            localThreshold: localWarningThresholdPercent,
            sortOption: providerSortOption,
            showExhausted: showExhausted
        )
        lastSyncedAt = cache.lastSyncedAt()
        updateConnectedSource()
        synchronizeWidgetSnapshot()
    }

    func performIncrementalSync(
        using fetcher: ZoneChangesFetcher,
        token: Data?,
        allowRetryOnExpiredToken: Bool,
        attempt: IncrementalSyncAttempt
    ) async -> BackgroundRefreshReadOutcome {
        await performIncrementalSyncBody(
            using: fetcher, token: token,
            allowRetryOnExpiredToken: allowRetryOnExpiredToken, attempt: attempt
        )
    }

    private func performIncrementalSyncBody(
        using fetcher: ZoneChangesFetcher,
        token: Data?,
        allowRetryOnExpiredToken: Bool,
        attempt: IncrementalSyncAttempt
    ) async -> BackgroundRefreshReadOutcome {
        guard canApplySyncResult(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        ) else {
            attempt.operation.finish(.cancelled)
            return .cancelled
        }
        attempt.operation.attempt()
        let remaining = attempt.deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            markSyncFailure(
                attempt.generation, requestSequence: attempt.requestSequence,
                lifecycleEpoch: attempt.lifecycleEpoch
            )
            syncWakeRecording.record(source: attempt.source, stage: .timeout, outcome: .timedOut)
            attempt.operation.finish(.failure)
            return .timedOut
        }

        let result: ZoneChangesOutcome
        do {
            result = try await SyncDeadline.withTimeout(seconds: remaining) {
                await fetcher.fetchZoneChanges(sinceToken: token)
            }
        } catch {
            return finishIncrementalReadFailure(error, attempt: attempt)
        }
        guard canApplySyncResult(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        ) else {
            attempt.operation.finish(.cancelled)
            return .cancelled
        }
        return await applyIncrementalResult(
            result, using: fetcher, allowRetryOnExpiredToken: allowRetryOnExpiredToken,
            attempt: attempt
        )
    }

    private func finishIncrementalReadFailure(
        _ error: Error,
        attempt: IncrementalSyncAttempt
    ) -> BackgroundRefreshReadOutcome {
        guard !Task.isCancelled,
              canApplySyncResult(
                  attempt.generation, requestSequence: attempt.requestSequence,
                  lifecycleEpoch: attempt.lifecycleEpoch
              )
        else {
            attempt.operation.finish(.cancelled)
            return .cancelled
        }
        if error is CancellationError {
            attempt.operation.finish(.cancelled)
            return .cancelled
        }
        let timedOut = error is SyncDeadlineError
        if timedOut {
            syncWakeRecording.record(source: attempt.source, stage: .timeout, outcome: .timedOut)
        }
        markSyncFailure(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        )
        attempt.operation.finish(.failure, error: error)
        return timedOut ? .timedOut : .failed
    }

    private func applyIncrementalResult(
        _ result: ZoneChangesOutcome,
        using fetcher: ZoneChangesFetcher,
        allowRetryOnExpiredToken: Bool,
        attempt: IncrementalSyncAttempt
    ) async -> BackgroundRefreshReadOutcome {
        switch result {
        case let .success(changed, deleted, newToken),
             let .successWithPresence(changed, deleted, _, _, newToken):
            return commitIncremental(
                changed: changed, deletedProviderNames: deleted,
                newToken: newToken, attempt: attempt
            )
        case .changeTokenExpired:
            return await retryExpiredToken(
                using: fetcher, allowRetry: allowRetryOnExpiredToken, attempt: attempt
            )
        case .zoneNotFound, .zoneDeleted:
            return clearMissingZone(for: attempt)
        case .failure:
            markSyncFailure(
                attempt.generation, requestSequence: attempt.requestSequence,
                lifecycleEpoch: attempt.lifecycleEpoch
            )
            attempt.operation.finish(.failure)
            return .failed
        }
    }

    private func retryExpiredToken(
        using fetcher: ZoneChangesFetcher,
        allowRetry: Bool,
        attempt: IncrementalSyncAttempt
    ) async -> BackgroundRefreshReadOutcome {
        guard allowRetry else {
            markSyncFailure(
                attempt.generation, requestSequence: attempt.requestSequence,
                lifecycleEpoch: attempt.lifecycleEpoch
            )
            attempt.operation.finish(.failure)
            return .failed
        }
        var retryAttempt = attempt
        retryAttempt.replacesProviderSet = true
        return await performIncrementalSyncBody(
            using: fetcher, token: nil, allowRetryOnExpiredToken: false, attempt: retryAttempt
        )
    }

    private func clearMissingZone(for attempt: IncrementalSyncAttempt) -> BackgroundRefreshReadOutcome {
        guard canApplySyncResult(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        ) else {
            attempt.operation.finish(.cancelled)
            return .cancelled
        }
        do {
            try cache.clear()
        } catch {
            markSyncFailure(
                attempt.generation, requestSequence: attempt.requestSequence,
                lifecycleEpoch: attempt.lifecycleEpoch
            )
            syncWakeRecording.record(
                source: attempt.source, stage: .diskCommit, outcome: .storageFailure
            )
            attempt.operation.finish(.failure, error: error)
            return .storageFailure
        }
        syncWakeRecording.record(source: attempt.source, stage: .diskCommit, outcome: .success)
        syncRequestState.lastCommittedSequence = attempt.requestSequence
        let removedProviderRows = !allProviders.isEmpty
        allProviders = []
        providers = []
        evaluateResetStatuses([])
        connectedSource = nil
        connectedSourcePublishedAt = nil
        connectedSourceSnapshotUpdatedAt = nil
        lastSyncedAt = nil
        lastSyncFailed = false
        clearWidgetSnapshot()
        attempt.operation.finish(.unknown)
        return removedProviderRows ? .changed : .unchanged
    }

    private func commitIncremental(
        changed: [ProviderStatus],
        deletedProviderNames: [String],
        newToken: Data?,
        attempt: IncrementalSyncAttempt
    ) -> BackgroundRefreshReadOutcome {
        guard canApplySyncResult(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        ) else {
            attempt.operation.finish(.cancelled)
            return .cancelled
        }
        let previous = allProviders.uniquedByProviderName().sorted { $0.providerName < $1.providerName }
        let current = mergedProviders(
            changed: changed, deletedProviderNames: deletedProviderNames,
            replacing: attempt.replacesProviderSet
        )
        let syncedAt = Date()
        do {
            try persistIncrementalSnapshot(current, token: newToken, syncedAt: syncedAt)
        } catch {
            markSyncFailure(
                attempt.generation, requestSequence: attempt.requestSequence,
                lifecycleEpoch: attempt.lifecycleEpoch
            )
            syncWakeRecording.record(
                source: attempt.source, stage: .diskCommit, outcome: .storageFailure
            )
            attempt.operation.finish(.failure, error: error)
            return .storageFailure
        }
        syncWakeRecording.record(source: attempt.source, stage: .diskCommit, outcome: .success)
        syncRequestState.lastCommittedSequence = attempt.requestSequence

        let providerDataChanged = current != previous
        allProviders = current
        evaluateResetStatuses(current)
        applyPresentationPreferences()
        if providerDataChanged {
            notifyForWarningTransitions(from: previous, to: current)
        }
        lastSyncedAt = syncedAt
        lastSyncFailed = false
        synchronizeWidgetSnapshot()
        attempt.operation.finish(.success, count: changed.count)
        return providerDataChanged ? .changed : .unchanged
    }

    private func mergedProviders(
        changed: [ProviderStatus], deletedProviderNames: [String], replacing: Bool
    ) -> [ProviderStatus] {
        var byName = Dictionary(
            (replacing ? [] : allProviders).map { ($0.providerName, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        for status in changed {
            byName[status.providerName] = status
        }
        for name in deletedProviderNames {
            byName.removeValue(forKey: name)
        }
        return Array(byName.values).sorted { $0.providerName < $1.providerName }
    }

    private func persistIncrementalSnapshot(
        _ statuses: [ProviderStatus], token: Data?, syncedAt: Date
    ) throws {
        let oldStatuses = cache.loadCachedStatuses()
        let oldSyncedAt = cache.lastSyncedAt()
        let oldToken = cache.loadChangeToken()
        try cache.saveCachedStatuses(statuses, syncedAt: syncedAt)
        do {
            try cache.saveChangeToken(token)
        } catch {
            // Keep the previous snapshot if the cursor cannot be advanced;
            // retrying from the old token must not skip alerts on relaunch.
            do {
                if let oldSyncedAt {
                    try cache.saveCachedStatuses(oldStatuses, syncedAt: oldSyncedAt)
                } else {
                    try cache.clear()
                }
            } catch {
                Self.syncLogger.error("Could not restore the previous dashboard after a failed sync")
            }
            if oldSyncedAt == nil, let oldToken {
                do {
                    try cache.saveChangeToken(oldToken)
                } catch {
                    Self.syncLogger.error("Could not restore the previous sync cursor")
                }
            }
            throw error
        }
    }

    func canApplySyncResult(
        _ generation: UInt64,
        requestSequence: UInt64,
        lifecycleEpoch: LiveLifecycleGate.Epoch?
    ) -> Bool {
        guard !Task.isCancelled,
              generation == syncRequestState.generation,
              requestSequence > syncRequestState.lastCommittedSequence,
              syncEnabled,
              accountStatus == .available
        else { return false }
        guard let lifecycleEpoch else { return true }
        return liveLifecycleGate?.isCurrent(lifecycleEpoch) == true
    }

    func markSyncFailure(
        _ generation: UInt64,
        requestSequence: UInt64,
        lifecycleEpoch: LiveLifecycleGate.Epoch?
    ) {
        guard canApplySyncResult(
            generation, requestSequence: requestSequence, lifecycleEpoch: lifecycleEpoch
        ) else { return }
        Self.syncLogger.error("CloudKit sync failed")
        lastSyncFailed = true
    }

    func notifyForWarningTransitions(from previous: [ProviderStatus], to current: [ProviderStatus]) {
        guard notificationsEnabled else { return }
        var previousByName = Dictionary(
            previous.map { ($0.providerName, $0) }, uniquingKeysWith: { _, latest in latest }
        )
        for status in current {
            let nowWarns = status.ok
                && Self.windowsNeedPhoneWarning(status, threshold: localWarningThresholdPercent)
            // Judged on the windows alone: a failed reading carries the last
            // good ones, and recovering from it is not a new warning.
            let previouslyWarned = previousByName[status.providerName].map {
                Self.windowsNeedPhoneWarning($0, threshold: localWarningThresholdPercent)
            } ?? false
            if nowWarns, !previouslyWarned {
                warningNotificationScheduler?.scheduleWarningNotification(
                    for: status, thresholdPercent: localWarningThresholdPercent
                )
            }
            previousByName[status.providerName] = status
        }
    }

    /// Phone-side warning rule: the configured pace threshold decides windows
    /// that have pace, while windows without pace keep the shared ramp's
    /// below-40%-remaining fallback. The Mac's stored `isWarning` is ignored,
    /// and so is `rankingNeedsAttention` (which ORs that flag in).
    static func windowsNeedPhoneWarning(
        _ provider: ProviderStatus,
        threshold: Double
    ) -> Bool {
        provider.windows.contains { window in
            guard percentIsValid(window.percentLeft) else { return false }
            if let paceDelta = window.paceDelta, paceDelta.isFinite {
                return localIsUrgent(window, threshold: threshold)
            }
            return windowWarns(window)
        }
    }
}
