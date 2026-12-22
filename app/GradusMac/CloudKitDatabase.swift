import CloudKit
import Foundation

/// Outcome of a `CKModifyRecordsOperation` save, one entry per record that
/// was submitted. `CloudPublisher` uses this to leave the coordinator's
/// per-provider state well-defined even when only some records save (CV-4).
public struct RecordSaveOutcome: Sendable {
    public var results: [CKRecord.ID: Result<CKRecord, Error>]

    public init(results: [CKRecord.ID: Result<CKRecord, Error>]) {
        self.results = results
    }
}

/// Thin abstraction over the exact slice of `CKDatabase` the publisher
/// needs, so tests can exercise partial-failure/backoff paths (PM-17)
/// without a live CloudKit connection.
public protocol CloudDatabase: Sendable {
    /// Idempotent zone creation (PM-8): must succeed as a no-op if the zone
    /// already exists — callers can call this on every publish cycle.
    func saveZoneIfNeeded(_ zone: CKRecordZone) async throws

    /// Non-atomic save of `records` with the given save policy. Returns a
    /// per-record result — callers must not assume all-or-nothing.
    func modifyRecords(
        toSave records: [CKRecord], savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async -> RecordSaveOutcome

    /// Fetch the current server copy of a record (used for the
    /// fetch-merge-resave retry on `.serverRecordChanged`).
    func fetchRecord(_ recordID: CKRecord.ID) async throws -> CKRecord

    /// Deletes the given records. Deleting a record that no longer exists is
    /// not an error, so callers can repeat this until they are sure it stuck.
    func deleteRecords(_ recordIDs: [CKRecord.ID]) async throws
}

/// Production adapter backed by a real `CKDatabase`.
public struct CKDatabaseAdapter: CloudDatabase {
    private let database: CKDatabase

    public init(database: CKDatabase) {
        self.database = database
    }

    public func saveZoneIfNeeded(_ zone: CKRecordZone) async throws {
        // CloudKit has no "zone already exists" error (PM-8) — saving a
        // zone that already exists is idempotent at the API level.
        _ = try await database.save(zone)
    }

    public func modifyRecords(
        toSave records: [CKRecord], savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async -> RecordSaveOutcome {
        await Self.modifyRecords(toSave: records, savePolicy: savePolicy) { operation in
            database.add(operation)
        }
    }

    static func modifyRecords(
        toSave records: [CKRecord],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        submit: @Sendable (CKModifyRecordsOperation) -> Void
    ) async -> RecordSaveOutcome {
        await withCheckedContinuation { continuation in
            let operation = CKModifyRecordsOperation(recordsToSave: records, recordIDsToDelete: nil)
            operation.savePolicy = savePolicy
            operation.isAtomic = false

            var results: [CKRecord.ID: Result<CKRecord, Error>] = [:]
            operation.perRecordSaveBlock = { recordID, result in
                results[recordID] = result
            }
            operation.modifyRecordsResultBlock = { operationResult in
                // Carry an operation-level error (such as `.zoneNotFound` or
                // `.userDeletedZone`) into any submitted record that got no
                // per-record result so recovery sees the actual failure.
                let operationError: Error? = switch operationResult {
                case .success:
                    nil
                case let .failure(error):
                    error
                }
                let partialErrors = (operationError as? CKError)?.partialErrorsByItemID
                for record in records where results[record.recordID] == nil {
                    let fallback = partialErrors?[record.recordID] ?? operationError ?? CKError(.internalError)
                    results[record.recordID] = .failure(fallback)
                }
                continuation.resume(returning: RecordSaveOutcome(results: results))
            }

            submit(operation)
        }
    }

    public func fetchRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
        try await database.record(for: recordID)
    }

    public func deleteRecords(_ recordIDs: [CKRecord.ID]) async throws {
        _ = try await database.modifyRecords(saving: [], deleting: recordIDs)
    }
}
