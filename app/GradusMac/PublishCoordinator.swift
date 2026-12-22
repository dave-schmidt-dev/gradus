// This coordinator keeps CloudKit ordering, retry state, and record encoding
// together because they share one actor-isolated publish transaction.
// swiftlint:disable file_length
import CloudKit
import Foundation
import GradusKit

/// Per-provider bookkeeping the coordinator uses to decide what to save and
/// to report which providers just crossed into a warning state.
struct ProviderPublishState: Equatable {
    var lastSavedContentHash: String?
    var lastSuccessfulPublishedAt: Date?
    var lastSuccessfulSaveAt: Date?
    var wasWarning: Bool = false
}

enum PublishCoordinatorError: Error, Equatable {
    case recordFailures(Int)
    case evidenceWriteFailed
}

private struct ProducerPublishEvidence: Encodable {
    let producerBuildNumber: String
    let cloudKitEnvironment: String
    let sourceRevision: String
    let projectSha256: String
    let publishedAt: Date
}

// Kept as one actor because queueing, retries, and state mutation share
// isolation; extracting these would expand a lint-only repair.
// swiftlint:disable type_body_length
/// Implements `GradusKit.CloudPublisher`: idempotent zone creation (PM-8),
/// content-hash save-suppression (PM-2), non-atomic per-record
/// partial-failure handling with retry/backoff (CV-4/PM-17), and warning
/// 0→1 edge tracking (CR-2, §5.2 — warning computation lives in the
/// publisher).
public actor PublishCoordinator: CloudPublisher {
    let database: CloudDatabase
    let zoneID: CKRecordZone.ID
    private let diagnostics: GradusDiagnostics
    private let evidencePath: URL?
    private let producerBuildNumber: String?
    private let cloudKitEnvironment: String?
    private let producerSourceRevision: String?
    private let producerProjectSha256: String?
    private let now: @Sendable () -> Date
    private var state: [String: ProviderPublishState] = [:]
    private var latestUsageStatuses: [ProviderStatus] = []
    private var latestUsageDate: Date?
    private var latestBankedEvidence: BankedResetEvidence?
    private var queuedWaiters: [CheckedContinuation<Void, Error>] = []
    private var isPublishing = false
    private var zoneEnsured = false
    private var reportedZoneProgress = false
    private(set) var zoneInvocationCount = 0
    var retiredProvidersPurged = false

    /// Providers whose `isWarning` flipped false→true on the most recently
    /// processed `upsert` call — consumed by Phase 4's push trigger. Cleared
    /// and repopulated on every `upsert` call (not accumulated).
    public private(set) var newlyWarningProviders: Set<String> = []

    static let checkInIntervalSeconds: TimeInterval = 600
    private static let maxBackoffAttempts = 3
    static let maxRetryDelaySeconds = 60.0

    public init(
        database: CloudDatabase,
        zoneID: CKRecordZone.ID,
        evidencePath: URL? = nil,
        producerBuildNumber: String? = nil,
        cloudKitEnvironment: String? = nil,
        producerSourceRevision: String? = nil,
        producerProjectSha256: String? = nil,
        diagnostics: GradusDiagnostics = .shared,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.diagnostics = diagnostics
        self.database = database
        self.zoneID = zoneID
        self.evidencePath = evidencePath
        self.producerBuildNumber = producerBuildNumber
        self.cloudKitEnvironment = cloudKitEnvironment
        self.producerSourceRevision = producerSourceRevision
        self.producerProjectSha256 = producerProjectSha256
        self.now = now
    }

    /// Read-only snapshot of a provider's last known publish state — used by
    /// tests to assert the CV-4 "well-defined state" contract.
    func publishState(for providerName: String) -> ProviderPublishState? {
        state[providerName]
    }

    public func upsert(_ statuses: [ProviderStatus]) async throws {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            enqueue(statuses, waiter: waiter)
        }
    }

    /// Capture both clocks before any suspension. CloudKit writes then run in
    /// one drain loop, so a delayed retry cannot finish after a newer write.
    private func enqueue(_ statuses: [ProviderStatus], waiter: CheckedContinuation<Void, Error>) {
        for status in statuses where status.providerName == "Codex" {
            var rawData = status.data
            Self.removeBankedKeys(from: &rawData)
            guard let evidence = BankedResetEvidence(data: status.data),
                  addingBankedEvidence(evidence, to: rawData) != rawData
            else { continue }
            if let previous = latestBankedEvidence,
               evidence.observedDate < previous.observedDate {
                continue
            }
            latestBankedEvidence = evidence
        }

        if !statuses.isEmpty {
            let incomingDate = statuses.compactMap {
                BankedResetEvidence.parseTimestamp($0.snapshotUpdatedAt)
            }.max()
            let isNewer = incomingDate.map { incoming in
                latestUsageDate.map { incoming >= $0 } ?? true
            } ?? false
            if latestUsageStatuses.isEmpty || isNewer {
                latestUsageStatuses = statuses
                latestUsageDate = incomingDate
            }
        }
        queuedWaiters.append(waiter)
        if !isPublishing {
            isPublishing = true
            Task { await drainQueuedPublishes() }
        }
    }

    private func drainQueuedPublishes() async {
        while !queuedWaiters.isEmpty {
            let waiters = queuedWaiters
            queuedWaiters.removeAll()
            let statuses = latestUsageStatuses.map { statusWithLatestBankedEvidence($0) }
            do {
                try await publishOnce(statuses)
                for waiter in waiters {
                    waiter.resume()
                }
            } catch {
                for waiter in waiters {
                    waiter.resume(throwing: error)
                }
            }
        }
        isPublishing = false
    }

    private func statusWithLatestBankedEvidence(_ status: ProviderStatus) -> ProviderStatus {
        guard status.providerName == "Codex" else { return status }
        var data = status.data
        Self.removeBankedKeys(from: &data)
        if let evidence = latestBankedEvidence {
            data = addingBankedEvidence(evidence, to: data)
        }
        return ProviderStatus(
            providerName: status.providerName,
            providerDisplayName: status.providerDisplayName,
            ok: status.ok,
            errorMessage: status.errorMessage,
            windows: status.windows,
            data: data,
            observedAt: status.observedAt,
            snapshotUpdatedAt: status.snapshotUpdatedAt,
            publishedAt: status.publishedAt,
            isWarning: status.isWarning,
            isDepleted: status.isDepleted,
            syncSource: status.syncSource
        )
    }

    private static func removeBankedKeys(from data: inout [String: JSONValue]) {
        data.removeValue(forKey: "banked_reset_count")
        data.removeValue(forKey: "banked_reset_generation")
        data.removeValue(forKey: "banked_reset_observed_at")
    }

    private func ensureZoneIfNeeded() async throws {
        guard !zoneEnsured else { return }
        try await ensureZone()
    }

    private func ensureZone() async throws {
        let zoneOperation = await diagnostics.operation(.zone)
        zoneInvocationCount += 1
        zoneOperation.attempt(report: !reportedZoneProgress)
        do {
            try await database.saveZoneIfNeeded(CKRecordZone(zoneID: zoneID))
            zoneEnsured = true
            zoneOperation.finish(.success, report: !reportedZoneProgress)
            reportedZoneProgress = true
        } catch {
            zoneEnsured = false
            zoneOperation.finish(.failure, error: error)
            throw error
        }
    }

    private func publishOnce(_ statuses: [ProviderStatus]) async throws {
        try await ensureZoneIfNeeded()

        let (newlyWarning, toSave) = diffAgainstState(statuses, at: now())
        newlyWarningProviders = newlyWarning

        guard !toSave.isEmpty else {
            try await writeProducerEvidenceWithDiagnostics()
            GradusLog.publish.info(
                "no changes to publish: all \(statuses.count) provider(s) matched their last saved content hash"
            )
            return
        }
        GradusLog.publish.info(
            "publishing \(toSave.count) of \(statuses.count) provider(s); "
                + "\(statuses.count - toSave.count) suppressed by content hash"
        )

        let records = try toSave.map { try $0.status.toCKRecord(zoneID: zoneID) }
        let operation = await diagnostics.operation(.publish)
        operation.attempt()
        var outcome = await database.modifyRecords(toSave: records, savePolicy: .changedKeys)
        outcome = await retryMissingZone(outcome, toSave: toSave, operation: operation)
        outcome = await retryServerRecordChanged(outcome, toSave: toSave, operation: operation)
        outcome = await retryWithBackoff(outcome, toSave: toSave, attempt: 1, operation: operation)

        let (failedRecordCount, representativeError) = recordOutcomes(outcome, for: toSave, completedAt: now())
        if failedRecordCount > 0 {
            // Successful records retain their committed state, while the
            // caller receives a sanitized aggregate signal suitable for UI.
            GradusLog.publish.error(
                "publish incomplete: \(failedRecordCount) of \(toSave.count) record(s) failed to save"
            )
            operation.finish(.failure, count: failedRecordCount, error: representativeError)
            throw PublishCoordinatorError.recordFailures(failedRecordCount)
        }
        operation.finish(.success, count: toSave.count)
        try await writeProducerEvidenceWithDiagnostics()
        GradusLog.publish.notice("published \(toSave.count) record(s) successfully")
    }

    /// Walks `statuses` against `state` once: records the warning 0→1 edge
    /// (CR-2) and the content-hash save-suppression / check-in decision (PM-2)
    /// for each provider, committing `wasWarning` into `state` as it goes. Kept
    /// synchronous (no `await`) so this runs atomically with the
    /// `newlyWarningProviders` assignment immediately after it in `upsert`.
    private func diffAgainstState(
        _ statuses: [ProviderStatus],
        at currentTime: Date
    ) -> (newlyWarning: Set<String>, toSave: [(status: ProviderStatus, hash: String)]) {
        let checkInDue = statuses.contains { status in
            guard let lastSavedAt = state[status.providerName]?.lastSuccessfulSaveAt else {
                return false
            }
            return currentTime.timeIntervalSince(lastSavedAt) >= Self.checkInIntervalSeconds
        }
        var newlyWarning: Set<String> = []
        var toSave: [(status: ProviderStatus, hash: String)] = []
        for status in statuses {
            let hash = Self.contentHash(for: status)
            let previous = state[status.providerName]
            if status.isWarning, !(previous?.wasWarning ?? false) {
                newlyWarning.insert(status.providerName)
            }
            var updated = previous ?? ProviderPublishState()
            updated.wasWarning = status.isWarning
            state[status.providerName] = updated

            if !checkInDue, previous?.lastSavedContentHash == hash {
                continue // PM-2: only timestamps or pace drifted, nothing to save.
            }
            toSave.append((status, hash))
        }
        return (newlyWarning, toSave)
    }

    private func writeProducerEvidenceWithDiagnostics() async throws {
        do {
            try writeProducerEvidenceIfConfigured()
        } catch {
            await diagnostics.artifactFailure(error)
            throw error
        }
    }

    private func writeProducerEvidenceIfConfigured() throws {
        guard let evidencePath else { return }
        guard let producerBuildNumber,
              let cloudKitEnvironment,
              let producerSourceRevision,
              let producerProjectSha256,
              !producerSourceRevision.isEmpty,
              !producerProjectSha256.isEmpty
        else {
            GradusLog.publish.error("published records but producer provenance metadata is missing")
            throw PublishCoordinatorError.evidenceWriteFailed
        }
        do {
            try Self.writeProducerEvidence(
                to: evidencePath,
                producerBuildNumber: producerBuildNumber,
                cloudKitEnvironment: cloudKitEnvironment,
                sourceRevision: producerSourceRevision,
                projectSha256: producerProjectSha256
            )
        } catch {
            GradusLog.publish.error("published records but could not write producer evidence")
            throw PublishCoordinatorError.evidenceWriteFailed
        }
    }

    private static func writeProducerEvidence(
        to path: URL,
        producerBuildNumber: String,
        cloudKitEnvironment: String,
        sourceRevision: String,
        projectSha256: String
    ) throws {
        let evidence = ProducerPublishEvidence(
            producerBuildNumber: producerBuildNumber,
            cloudKitEnvironment: cloudKitEnvironment,
            sourceRevision: sourceRevision,
            projectSha256: projectSha256,
            publishedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(evidence)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: path, options: .atomic)
    }

    /// `.serverRecordChanged` means our change tag was stale. Fetch the
    /// current server record (which carries the fresh tag), reapply our
    /// field values onto it, and resave once.
    private func retryServerRecordChanged(
        _ outcome: RecordSaveOutcome, toSave: [(status: ProviderStatus, hash: String)],
        operation: GradusDiagnosticsOperation
    ) async -> RecordSaveOutcome {
        let conflicted = toSave.filter { entry in
            let recordID = CKRecord.ID(recordName: entry.status.providerName, zoneID: zoneID)
            guard case let .failure(error) = outcome.results[recordID],
                  let ckError = error as? CKError
            else { return false }
            return ckError.code == .serverRecordChanged
        }
        guard !conflicted.isEmpty else { return outcome }

        var merged: [CKRecord] = []
        for entry in conflicted {
            let recordID = CKRecord.ID(recordName: entry.status.providerName, zoneID: zoneID)
            operation.attempt()
            guard let serverRecord = try? await database.fetchRecord(recordID),
                  let freshRecord = try? entry.status.toCKRecord(zoneID: zoneID)
            else { continue }
            for key in freshRecord.allKeys() {
                serverRecord[key] = freshRecord[key]
            }
            merged.append(serverRecord)
        }
        guard !merged.isEmpty else { return outcome }

        operation.attempt()
        let retryOutcome = await database.modifyRecords(toSave: merged, savePolicy: .changedKeys)
        var combined = outcome.results
        for (id, result) in retryOutcome.results {
            combined[id] = result
        }
        return RecordSaveOutcome(results: combined)
    }

    /// `.zoneBusy` / `.limitExceeded` / rate limiting carry a
    /// `retryAfterSeconds` hint — sleep that long (or a small exponential
    /// default) and retry the still-failing subset, bounded.
    private func retryWithBackoff(
        _ outcome: RecordSaveOutcome, toSave: [(status: ProviderStatus, hash: String)], attempt: Int,
        operation: GradusDiagnosticsOperation
    ) async -> RecordSaveOutcome {
        guard attempt <= Self.maxBackoffAttempts else { return outcome }

        let retryable = toSave.filter { entry in
            let recordID = CKRecord.ID(recordName: entry.status.providerName, zoneID: zoneID)
            guard case let .failure(error) = outcome.results[recordID],
                  let ckError = error as? CKError
            else { return false }
            return ckError.retryAfterSeconds != nil
                || ckError.code == .zoneBusy || ckError.code == .limitExceeded
        }
        guard !retryable.isEmpty else { return outcome }

        let retryAfterSeconds = retryable.lazy.compactMap { entry -> Double? in
            let recordID = CKRecord.ID(recordName: entry.status.providerName, zoneID: self.zoneID)
            guard case let .failure(error) = outcome.results[recordID],
                  let ckError = error as? CKError
            else { return nil }
            return ckError.retryAfterSeconds
        }
        let delaySeconds = Self.retryDelaySeconds(retryAfter: Array(retryAfterSeconds), attempt: attempt)
        try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))

        guard let retryRecords = try? retryable.map({ try $0.status.toCKRecord(zoneID: zoneID) }) else {
            return outcome
        }
        operation.attempt()
        let retryOutcome = await database.modifyRecords(toSave: retryRecords, savePolicy: .changedKeys)
        var combined = outcome.results
        for (id, result) in retryOutcome.results {
            combined[id] = result
        }
        return await retryWithBackoff(
            RecordSaveOutcome(results: combined),
            toSave: toSave,
            attempt: attempt + 1,
            operation: operation
        )
    }

    private func recordOutcomes(
        _ outcome: RecordSaveOutcome,
        for toSave: [(status: ProviderStatus, hash: String)],
        completedAt: Date
    ) -> (failedCount: Int, representativeError: Error?) {
        var failedRecordCount = 0
        var representativeError: Error?
        for (status, hash) in toSave {
            let recordID = CKRecord.ID(recordName: status.providerName, zoneID: zoneID)
            guard case .success = outcome.results[recordID] else {
                failedRecordCount += 1
                if case let .failure(error) = outcome.results[recordID] {
                    if Self.isMissingZoneError(error) {
                        zoneEnsured = false
                    }
                    if representativeError == nil {
                        representativeError = error
                    }
                }
                // The only point where a per-record cause is still known.
                // Everything above has finished retrying it and everything
                // below collapses it into a bare count, so a line not written
                // here is gone for good: the caller receives
                // `recordFailures(n)` and `cloudd` logs only the saves that
                // succeeded. This is the gap RELEASE_CHECKLIST step 3 calls
                // out — "a failed one is still invisible".
                GradusLog.publish.warning(
                    "save failed for \(status.providerName): \(Self.describe(outcome.results[recordID]))"
                )
                continue // Well-defined state: leave prior hash/check-in timestamps untouched.
            }
            var updated = state[status.providerName] ?? ProviderPublishState()
            updated.lastSavedContentHash = hash
            updated.lastSuccessfulPublishedAt = status.publishedAt
            updated.lastSuccessfulSaveAt = completedAt
            state[status.providerName] = updated
        }
        return (failedRecordCount, representativeError)
    }

    /// `.zoneNotFound` / `.userDeletedZone` means the custom zone disappeared
    /// after our initial check. Recreate the zone once and retry the affected
    /// records once within the same publish.
    private func retryMissingZone(
        _ outcome: RecordSaveOutcome,
        toSave: [(status: ProviderStatus, hash: String)],
        operation: GradusDiagnosticsOperation
    ) async -> RecordSaveOutcome {
        let missingZone = toSave.filter { entry in
            let recordID = CKRecord.ID(recordName: entry.status.providerName, zoneID: zoneID)
            guard case let .failure(error) = outcome.results[recordID] else { return false }
            return Self.isMissingZoneError(error)
        }
        guard !missingZone.isEmpty else { return outcome }

        zoneEnsured = false
        do {
            try await ensureZone()
        } catch {
            GradusLog.publish.warning("zone recovery failed before retry: \(Self.describe(error))")
            return outcome
        }

        guard let retryRecords = try? missingZone.map({ try $0.status.toCKRecord(zoneID: zoneID) }) else {
            return outcome
        }
        operation.attempt()
        let retryOutcome = await database.modifyRecords(toSave: retryRecords, savePolicy: .changedKeys)
        var combined = outcome.results
        for (id, result) in retryOutcome.results {
            combined[id] = result
            if case let .failure(error) = result, Self.isMissingZoneError(error) {
                zoneEnsured = false
            }
        }
        return RecordSaveOutcome(results: combined)
    }

    private static func isMissingZoneError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        return ckError.code == .zoneNotFound || ckError.code == .userDeletedZone
    }

    /// Bounds both server-provided hints and the exponential fallback before
    /// converting seconds to nanoseconds. Invalid hints are ignored.
    static func retryDelaySeconds(retryAfter hints: [Double], attempt: Int) -> Double {
        let validHints = hints.filter { $0.isFinite && $0 >= 0 }
        if let longestHint = validHints.max() {
            return min(longestHint, maxRetryDelaySeconds)
        }
        let boundedExponent = min(max(attempt, 0), 10)
        return min(pow(2.0, Double(boundedExponent)), maxRetryDelaySeconds)
    }

    /// Deterministic fingerprint of meaningful provider state, excluding
    /// timestamps (`publishedAt`, `snapshotUpdatedAt`, `observedAt`, and
    /// time-only `data` values such as `banked_reset_observed_at`) and
    /// `paceDelta` (which only drifts toward healthy without new usage).
    /// Percentages, reset times, `ok`, errors, warnings, and depletion stay exact.
    static func contentHash(for status: ProviderStatus) -> String {
        struct WindowFingerprint: Encodable {
            let id: String
            let percentLeft: Double
            let resetISO: String?
            let windowHours: Double?
        }
        struct Fingerprint: Encodable {
            let providerName: String
            let providerDisplayName: String
            let ok: Bool
            let errorMessage: String?
            let windows: [WindowFingerprint]
            let data: [String: JSONValue]
            let isWarning: Bool
            let isDepleted: Bool
            let syncSource: SyncSource?
        }
        let fingerprint = Fingerprint(
            providerName: status.providerName,
            providerDisplayName: status.providerDisplayName,
            ok: status.ok,
            errorMessage: status.errorMessage,
            windows: status.windows.map {
                WindowFingerprint(
                    id: $0.id,
                    percentLeft: $0.percentLeft,
                    resetISO: $0.resetISO,
                    windowHours: $0.windowHours
                )
            },
            data: status.data.filter { !Self.isTimeOnlyDataKey($0.key) },
            isWarning: status.isWarning,
            isDepleted: status.isDepleted,
            syncSource: status.syncSource
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(fingerprint) else {
            // Must never suppress a save we couldn't fingerprint.
            return UUID().uuidString
        }
        return encoded.base64EncodedString()
    }

    private static func isTimeOnlyDataKey(_ key: String) -> Bool {
        key == "observed_at" || key.hasSuffix("_observed_at")
    }
}

// swiftlint:enable type_body_length
// swiftlint:enable file_length
