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
        guard syncEnabled, accountStatus == .available, zoneChangesFetcher != nil else { return .unchanged }
        if let task = syncRequestState.deltaTask { return await task.value }
        if let liveLifecycleGate {
            return await liveLifecycleGate.withOperation { epoch in
                await startIncrementalSync(lifecycleEpoch: epoch, diagnostics: diagnostics)
            } ?? .unchanged
        }
        return await startIncrementalSync(lifecycleEpoch: nil, diagnostics: diagnostics)
    }

    private func startIncrementalSync(
        lifecycleEpoch: LiveLifecycleGate.Epoch?, diagnostics: GradusDiagnostics
    ) async -> BackgroundSyncOutcome {
        guard syncEnabled, accountStatus == .available, let zoneChangesFetcher else { return .unchanged }
        if let task = syncRequestState.deltaTask { return await task.value }

        guard !Task.isCancelled else { return .unchanged }
        syncRequestState.requestSequence &+= 1
        let sequence = syncRequestState.requestSequence
        let generation = syncRequestState.generation
        let deadline = Date().addingTimeInterval(syncFetchTimeoutSeconds)
        let taskID = UUID()
        // Reserve the shared read before the first actor hop. Another push can
        // arrive while diagnostics are being prepared.
        let task: Task<BackgroundSyncOutcome, Never> = Task { @MainActor [weak self] in
            let operation = await diagnostics.operation(.fetch)
            guard let self,
                  canApplySyncResult(
                      generation, requestSequence: sequence, lifecycleEpoch: lifecycleEpoch
                  )
            else {
                operation.finish(.cancelled)
                return .unchanged
            }
            let attempt = IncrementalSyncAttempt(
                deadline: deadline, generation: generation, requestSequence: sequence,
                lifecycleEpoch: lifecycleEpoch, operation: operation
            )
            return await performIncrementalSync(
                using: zoneChangesFetcher,
                token: cache.loadChangeToken(),
                allowRetryOnExpiredToken: true,
                attempt: attempt
            )
        }
        syncRequestState.deltaID = taskID
        syncRequestState.deltaTask = task
        let outcome = await waitForDeltaSync(task)
        if syncRequestState.deltaID == taskID {
            syncRequestState.deltaID = nil
            syncRequestState.deltaTask = nil
        }
        return outcome
    }

    private func waitForDeltaSync(_ task: Task<BackgroundSyncOutcome, Never>) async -> BackgroundSyncOutcome {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Fetches the current CloudKit state and refreshes the offline cache.
    /// No-ops (leaving the last-known/cached state on screen) when sync is
    /// off or the account isn't ready -- CV-6's "distinct state, not silent
    /// failure" applies to the empty-state copy, not to spamming a fetch
    /// that would just fail.
    public func sync(diagnostics: GradusDiagnostics = .shared) async -> Bool {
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
                return await performSync(
                    using: fetcher, generation: generation, requestSequence: sequence,
                    lifecycleEpoch: epoch, operation: operation
                )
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

    func refreshDashboard() async -> Bool {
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
        return await sync()
    }

    static let syncLogger = Logger(subsystem: "com.zerodelta.gradus", category: "sync")

    private func performSync(
        using fetcher: CloudFetcher,
        generation: UInt64,
        requestSequence: UInt64,
        lifecycleEpoch: LiveLifecycleGate.Epoch?,
        operation: GradusDiagnosticsOperation
    ) async -> Bool {
        isSyncing = true
        defer { isSyncing = false }
        let fetched: [ProviderStatus]
        do {
            operation.attempt()
            fetched = try await SyncDeadline.withTimeout(seconds: syncFetchTimeoutSeconds) {
                try await fetcher.fetchAll()
            }
        } catch {
            // Leave the cached dashboard as-is (CV-6) but say so. Discarding
            // this error with `try?` is how a full-zone read that never once
            // succeeded could look identical to a quiet zone -- the exact
            // failure mode that hid the Mac's presence bug until 2026-09-08.
            if canApplySyncResult(
                generation, requestSequence: requestSequence, lifecycleEpoch: lifecycleEpoch
            ) {
                operation.finish(.failure, error: error)
                markSyncFailure(
                    generation, requestSequence: requestSequence, lifecycleEpoch: lifecycleEpoch
                )
            } else {
                operation.finish(.cancelled)
            }
            return false
        }
        guard canApplySyncResult(
            generation, requestSequence: requestSequence, lifecycleEpoch: lifecycleEpoch
        ) else {
            operation.finish(.cancelled)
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
                generation, requestSequence: requestSequence, lifecycleEpoch: lifecycleEpoch
            )
            operation.finish(.failure, error: error)
            return false
        }
        syncRequestState.lastCommittedSequence = requestSequence
        allProviders = current
        evaluateResetStatuses(current)
        applyPresentationPreferences()
        if current != previous { notifyForWarningTransitions(from: previous, to: current) }
        lastSyncedAt = syncedAt
        lastSyncFailed = false
        synchronizeWidgetSnapshot()
        operation.finish(.success, count: fetched.count)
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
        var failed = await !sync()
        guard canContinueLiveLifecycle(epoch: epoch) else { return true }
        if let subscriptionManager {
            let timeout = min(SyncDeadline.subscriptionSeconds, syncFetchTimeoutSeconds)
            do {
                try await SyncDeadline.withTimeout(seconds: timeout) {
                    try await subscriptionManager.subscribeToZoneChanges()
                }
            } catch { failed = true }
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
                if $0.publishedAt != $1.publishedAt {
                    return $0.publishedAt < $1.publishedAt
                }
                return $0.providerName < $1.providerName
            }
        connectedSource = latest?.syncSource
        connectedSourcePublishedAt = latest?.publishedAt
    }

    var isWidgetPublicationAllowed: Bool {
        requiredICloudMode.allowsLiveWork && syncEnabled && accountStatus == .available
    }

    func synchronizeWidgetSnapshot() {
        guard isWidgetPublicationAllowed else {
            clearWidgetSnapshot()
            return
        }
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
