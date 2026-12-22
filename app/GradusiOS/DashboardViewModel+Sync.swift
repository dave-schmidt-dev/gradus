import Foundation
import GradusKit
import os

/// The CloudKit sync/reconciliation paths: push-driven delta sync, full
/// fetch, and the single idempotent live-lifecycle reconciliation that both
/// bootstrap and foreground recovery call through.
extension DashboardViewModel {
    /// Entry point for a push-driven delta sync (T4.1): fetches only what
    /// changed in `GradusZone` since the persisted token and reconciles it
    /// into `providers`, rather than re-fetching everything (`sync()`'s
    /// full-fetch path, used on launch/pull-to-refresh).
    @discardableResult
    public func handleRemoteNotification(diagnostics: GradusDiagnostics = .shared) async -> BackgroundSyncOutcome {
        guard syncEnabled, requiredICloudMode.allowsLiveWork,
              accountStatus == .available, zoneChangesFetcher != nil
        else { return .unchanged }
        let outcome = await performSharedDeltaRead(
            source: .push,
            deadline: Date().addingTimeInterval(SyncDeadline.backgroundPushSeconds),
            skipRecentReceipt: false,
            diagnostics: diagnostics
        )
        return outcome.publicOutcome
    }

    /// Fetches the current CloudKit state and refreshes the offline cache.
    /// No-ops (leaving the last-known/cached state on screen) when sync is
    /// off or the account isn't ready -- CV-6's "distinct state, not silent
    /// failure" applies to the empty-state copy, not to spamming a fetch
    /// that would just fail.
    public func sync(
        source: SyncWakeSource = .manual,
        diagnostics: GradusDiagnostics = .shared
    ) async -> Bool {
        guard syncEnabled, accountStatus == .available, let fetcher else { return false }
        if let activeFullSyncTask = syncRequestState.fullTask { return await activeFullSyncTask.value }

        let run: @MainActor (LiveLifecycleGate.Epoch?) async -> Bool = { [weak self] epoch in
            guard let self, syncEnabled, accountStatus == .available else { return false }
            if let activeFullSyncTask = syncRequestState.fullTask { return await activeFullSyncTask.value }

            guard !Task.isCancelled else { return false }
            syncRequestState.requestSequence &+= 1
            let sequence = syncRequestState.requestSequence
            let generation = syncRequestState.generation
            let taskID = UUID()
            syncWakeRecording.record(source: source, stage: .readAdmission, outcome: .success)
            let task = Task { @MainActor [weak self] in
                let operation = await diagnostics.operation(.fetch)
                guard let self,
                      canApplySyncResult(
                          generation, requestSequence: sequence, lifecycleEpoch: epoch
                      )
                else {
                    operation.finish(.cancelled)
                    return false
                }
                let attempt = FullSyncAttempt(
                    generation: generation, requestSequence: sequence,
                    lifecycleEpoch: epoch, source: source, operation: operation
                )
                return await performSync(using: fetcher, attempt: attempt)
            }
            syncRequestState.fullID = taskID
            syncRequestState.fullTask = task
            let succeeded = await task.value
            if syncRequestState.fullID == taskID {
                syncRequestState.fullID = nil
                syncRequestState.fullTask = nil
            }
            return succeeded
        }

        if let liveLifecycleGate {
            return await liveLifecycleGate.withOperation { epoch in await run(epoch) } ?? false
        }
        return await run(nil)
    }

    var isRefreshDisabled: Bool {
        isSyncing || isDashboardRefreshing
    }

    @discardableResult
    func startDashboardRefresh() -> Task<Bool, Never>? {
        guard !isRefreshDisabled else { return nil }
        activeDashboardRefreshCount += 1
        isDashboardRefreshing = true
        return Task { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                activeDashboardRefreshCount = max(0, activeDashboardRefreshCount - 1)
                isDashboardRefreshing = activeDashboardRefreshCount > 0
            }
            return await refreshDashboard()
        }
    }

    func refreshDashboard() async -> Bool {
        activeDashboardRefreshCount += 1
        isDashboardRefreshing = true
        defer {
            activeDashboardRefreshCount = max(0, activeDashboardRefreshCount - 1)
            isDashboardRefreshing = activeDashboardRefreshCount > 0
        }
        guard !Task.isCancelled, syncEnabled, requiredICloudMode.allowsLiveWork else { return false }
        if accountStatus != .available, liveLifecycleGate?.isLive != false {
            _ = await refreshAccountStatusResult()
            guard !Task.isCancelled, syncEnabled, requiredICloudMode.allowsLiveWork,
                  liveLifecycleGate?.isLive != false
            else { return false }
        }
        guard accountStatus == .available else {
            // Keep the sign-in and restriction instructions if the account
            // requires user action. A temporary outage can be retried.
            if accountStatus == .couldNotDetermine || accountStatus == .temporarilyUnavailable {
                lastSyncFailed = true
            }
            return false
        }
        guard liveLifecycleGate?.isLive != false else { return false }
        return await sync(source: .manual)
    }

    static let syncLogger = Logger(subsystem: "com.zerodelta.gradus", category: "sync")

    private func performSync(using fetcher: CloudFetcher, attempt: FullSyncAttempt) async -> Bool {
        isSyncing = true
        defer { isSyncing = false }
        do {
            attempt.operation.attempt()
            let fetched = try await SyncDeadline.withTimeout(seconds: syncFetchTimeoutSeconds) {
                try await fetcher.fetchAll()
            }
            return applyFullSyncResult(fetched, attempt: attempt)
        } catch {
            return finishFailedFullSync(attempt, error: error)
        }
    }

    private func finishFailedFullSync(_ attempt: FullSyncAttempt, error: Error) -> Bool {
        guard canApplySyncResult(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        ) else {
            attempt.operation.finish(.cancelled)
            return false
        }
        let outcome: SyncWakeOutcome = error is SyncDeadlineError ? .timedOut : .failure
        if error is SyncDeadlineError {
            syncWakeRecording.record(source: attempt.source, stage: .timeout, outcome: outcome)
        }
        syncWakeRecording.record(source: attempt.source, stage: .completion, outcome: outcome)
        attempt.operation.finish(.failure, error: error)
        markSyncFailure(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        )
        return false
    }

    private func applyFullSyncResult(_ fetched: [ProviderStatus], attempt: FullSyncAttempt) -> Bool {
        guard canApplySyncResult(
            attempt.generation, requestSequence: attempt.requestSequence,
            lifecycleEpoch: attempt.lifecycleEpoch
        ) else {
            syncWakeRecording.record(source: attempt.source, stage: .cancellation, outcome: .cancelled)
            attempt.operation.finish(.cancelled)
            return false
        }
        // Compare the complete cached set, not the filtered presentation set,
        // so hiding exhausted providers cannot turn an unchanged warning into
        // a fresh notification on the next full sync.
        let current = fetched.uniquedByProviderName()
        let previous = allProviders
        let syncedAt = Date()
        do {
            try cache.saveCachedStatuses(current, syncedAt: syncedAt)
        } catch {
            markSyncFailure(
                attempt.generation, requestSequence: attempt.requestSequence,
                lifecycleEpoch: attempt.lifecycleEpoch
            )
            syncWakeRecording.record(source: attempt.source, stage: .diskCommit, outcome: .storageFailure)
            syncWakeRecording.record(source: attempt.source, stage: .completion, outcome: .storageFailure)
            attempt.operation.finish(.failure, error: error)
            return false
        }
        syncWakeRecording.record(source: attempt.source, stage: .diskCommit, outcome: .success)
        syncRequestState.lastCommittedSequence = attempt.requestSequence
        allProviders = current
        evaluateResetStatuses(current)
        applyPresentationPreferences()
        if current != previous { notifyForWarningTransitions(from: previous, to: current) }
        lastSyncedAt = syncedAt
        lastSyncFailed = false
        synchronizeWidgetSnapshot()
        syncWakeRecording.record(
            source: attempt.source, stage: .completion,
            outcome: current == previous ? .unchanged : .changed
        )
        attempt.operation.finish(.success, count: fetched.count)
        return true
    }

    /// The single idempotent live-data reconciliation path. Account changes,
    /// bootstrap, and foreground recovery all call this method so fixed
    /// subscription IDs and the cached data converge together.
    public func reconcileLiveLifecycle() async {
        guard requiredICloudMode.allowsLiveWork, syncEnabled, accountStatus == .available,
              !isReconcilingLiveLifecycle
        else { return }
        isReconcilingLiveLifecycle = true
        defer { isReconcilingLiveLifecycle = false }

        let failed: Bool
        if let liveLifecycleGate {
            guard let result = await liveLifecycleGate.withOperation({ epoch in
                await reconcileLiveLifecycle(epoch: epoch)
            }) else {
                liveLifecycleNeedsRetry = true
                return
            }
            failed = result
        } else {
            failed = await reconcileLiveLifecycle(epoch: nil)
        }
        liveLifecycleNeedsRetry = failed && requiredICloudMode.allowsLiveWork && syncEnabled
    }

    private func reconcileLiveLifecycle(epoch: LiveLifecycleGate.Epoch?) async -> Bool {
        guard canContinueLiveLifecycle(epoch: epoch) else { return true }
        var failed = await !sync(source: .scene)
        guard canContinueLiveLifecycle(epoch: epoch) else { return true }
        if let subscriptionManager {
            let timeout = min(SyncDeadline.subscriptionSeconds, syncFetchTimeoutSeconds)
            do {
                try await SyncDeadline.withTimeout(seconds: timeout) {
                    try await subscriptionManager.subscribeToZoneChanges()
                }
                syncWakeRecording.record(source: .scene, stage: .subscription, outcome: .success)
            } catch {
                failed = true
                syncWakeRecording.record(
                    source: .scene, stage: .subscription,
                    outcome: error is SyncDeadlineError ? .timedOut : .failure
                )
            }
            guard canContinueLiveLifecycle(epoch: epoch) else { return true }
            if notificationsEnabled {
                do {
                    try await SyncDeadline.withTimeout(seconds: timeout) {
                        try await subscriptionManager.subscribeToWarnings()
                    }
                } catch { failed = true }
            }
        }
        return failed
    }

    private func canContinueLiveLifecycle(epoch: LiveLifecycleGate.Epoch?) -> Bool {
        guard !Task.isCancelled, requiredICloudMode.allowsLiveWork, syncEnabled,
              accountStatus == .available
        else { return false }
        guard let epoch else { return true }
        return liveLifecycleGate?.isCurrent(epoch) == true
    }

    /// Not `private`: also called directly from the `localWarningThresholdPercent`/
    /// `providerSortOption`/`showExhausted` `didSet`s in `DashboardViewModel.swift`.
    func applyPresentationPreferences() {
        providers = Self.presentedProviders(
            allProviders,
            localThreshold: localWarningThresholdPercent,
            sortOption: providerSortOption,
            showExhausted: showExhausted
        )
        updateConnectedSource()
    }

    /// Select the newest source metadata across the complete cached provider
    /// set, not only the filtered presentation set. This keeps the connection
    /// card stable when exhausted providers are hidden locally.
    ///
    /// Not `private`: also called directly from `init` in
    /// `DashboardViewModel.swift`.
    func updateConnectedSource() {
        let latest = allProviders
            .filter { $0.syncSource != nil }
            .max {
                let lhsSnapshot = ResetAlertDetector.parseInstant($0.snapshotUpdatedAt)
                    ?? $0.publishedAt
                let rhsSnapshot = ResetAlertDetector.parseInstant($1.snapshotUpdatedAt)
                    ?? $1.publishedAt
                if lhsSnapshot != rhsSnapshot {
                    return lhsSnapshot < rhsSnapshot
                }
                if $0.publishedAt != $1.publishedAt {
                    return $0.publishedAt < $1.publishedAt
                }
                return $0.providerName < $1.providerName
            }
        connectedSource = latest?.syncSource
        connectedSourcePublishedAt = latest?.publishedAt
        connectedSourceSnapshotUpdatedAt = latest.flatMap {
            ResetAlertDetector.parseInstant($0.snapshotUpdatedAt)
        }
    }

    var isWidgetPublicationAllowed: Bool {
        requiredICloudMode.allowsLiveWork && syncEnabled && accountStatus == .available
    }

    var isWidgetAccountKnownUnavailable: Bool {
        switch accountStatus {
        case .noAccount, .restricted, .temporarilyUnavailable:
            true
        case .available, .couldNotDetermine:
            false
        @unknown default:
            false
        }
    }

    func synchronizeWidgetSnapshot() {
        if !requiredICloudMode.allowsLiveWork || !syncEnabled
            || isWidgetAccountKnownUnavailable {
            clearWidgetSnapshot()
            return
        }
        // A cold launch whose account status is still undetermined keeps the
        // prior widget file instead of erasing it before discovery finishes.
        guard isWidgetPublicationAllowed else { return }
        widgetSnapshotPublisher?.synchronize(
            providers: allProviders.filter {
                !widgetExcludedProviderNames.contains($0.providerName)
            },
            phoneSyncDate: lastSyncedAt,
            localWarningThreshold: localWarningThresholdPercent
        )
    }

    func clearWidgetSnapshot() {
        widgetSnapshotPublisher?.clear()
    }

    /// Not `private`: also called directly from `init` in
    /// `DashboardViewModel.swift`.
    static func presentedProviders(
        _ providers: [ProviderStatus],
        localThreshold: Double,
        sortOption: ProviderSortOption,
        showExhausted: Bool
    ) -> [ProviderStatus] {
        rankProviders(providers, localThreshold: localThreshold, sortOption: sortOption)
            .filter { showExhausted || !$0.isDepleted }
    }
}
