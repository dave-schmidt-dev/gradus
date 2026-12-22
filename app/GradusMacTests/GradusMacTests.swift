import CloudKit
import Foundation
import GradusKit
@testable import GradusMac
import Testing

// MARK: - Mock CloudDatabase (CV-4 / PM-17)

/// Scripted, in-memory `CloudDatabase` so partial-failure/retry/backoff
/// paths can be exercised without a live CloudKit connection. Each call to
/// `modifyRecords` consumes the next scripted response (the last one
/// repeats if calls exceed the script length); default (no script) is
/// "everything succeeds."
actor MockCloudDatabase: CloudDatabase {
    private(set) var savedZones: [CKRecordZone] = []
    private(set) var modifyCallCount = 0
    private(set) var recordsPerCall: [[CKRecord]] = []
    private var scriptedResponses: [[CKRecord.ID: Result<CKRecord, Error>]] = []
    private var scriptedResponseIndex = 0
    private var modifyHandler: (
        @Sendable ([CKRecord], CKModifyRecordsOperation.RecordSavePolicy) async -> RecordSaveOutcome
    )?
    private var fetchRecordHandler: (@Sendable (CKRecord.ID) throws -> CKRecord)?

    func saveZoneIfNeeded(_ zone: CKRecordZone) async throws {
        savedZones.append(zone)
    }

    func modifyRecords(
        toSave records: [CKRecord], savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async -> RecordSaveOutcome {
        recordsPerCall.append(records)
        defer { modifyCallCount += 1 }

        if let modifyHandler {
            return await modifyHandler(records, savePolicy)
        }
        guard !scriptedResponses.isEmpty else {
            var results: [CKRecord.ID: Result<CKRecord, Error>] = [:]
            for record in records {
                results[record.recordID] = .success(record)
            }
            return RecordSaveOutcome(results: results)
        }
        let index = min(scriptedResponseIndex, scriptedResponses.count - 1)
        scriptedResponseIndex += 1
        return RecordSaveOutcome(results: scriptedResponses[index])
    }

    private(set) var deletedRecordIDs: [CKRecord.ID] = []

    func deleteRecords(_ recordIDs: [CKRecord.ID]) async throws {
        deletedRecordIDs.append(contentsOf: recordIDs)
    }

    func fetchRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
        if let handler = fetchRecordHandler {
            return try handler(recordID)
        }
        return CKRecord(recordType: CloudKitConstants.recordType, recordID: recordID)
    }

    func setFetchRecordHandler(_ handler: @escaping @Sendable (CKRecord.ID) throws -> CKRecord) {
        fetchRecordHandler = handler
    }

    func setScriptedResponses(_ responses: [[CKRecord.ID: Result<CKRecord, Error>]]) {
        scriptedResponses = responses
        scriptedResponseIndex = 0
    }

    func setModifyHandler(
        _ handler: (@Sendable ([CKRecord], CKModifyRecordsOperation.RecordSavePolicy) async -> RecordSaveOutcome)?
    ) {
        modifyHandler = handler
    }
}

final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

// MARK: - Fixtures

// Shared across the PublishCoordinator suites split out of this file --
// `internal` (not `private`) so those sibling files can use them too.

let zoneID = CKRecordZone.ID(zoneName: CloudKitConstants.zoneName, ownerName: CKCurrentUserDefaultName)

func status(
    name: String,
    ok: Bool = true,
    errorMessage: String? = nil,
    percentLeft: Double = 80.0,
    resetISO: String? = nil,
    paceDelta: Double? = nil,
    data: [String: JSONValue] = [:],
    observedAt: String? = "2026-08-02T20:00:00-04:00",
    snapshotUpdatedAt: String = "2026-08-02T20:00:00-04:00",
    publishedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) -> ProviderStatus {
    ProviderStatus(
        providerName: name,
        providerDisplayName: name,
        ok: ok,
        errorMessage: errorMessage,
        windows: [
            ProviderWindow(
                id: "weekly",
                percentLeft: percentLeft,
                resetISO: resetISO,
                windowHours: 168.0,
                paceDelta: paceDelta
            )
        ],
        data: data,
        observedAt: observedAt,
        snapshotUpdatedAt: snapshotUpdatedAt,
        publishedAt: publishedAt
    )
}

func recordID(_ name: String) -> CKRecord.ID {
    CKRecord.ID(recordName: name, zoneID: zoneID)
}

// MARK: - Record mapping (T2a.3)

@Test func makeProviderStatusMapsEntryFieldsIncludingDisplayName() throws {
    let entry = ProviderEntry(
        name: "Codex", ok: true, error: nil,
        windows: [ProviderWindow(id: "weekly", percentLeft: 40.0, resetISO: nil, windowHours: nil, paceDelta: nil)],
        data: ["weekly_percent_left": .double(40.0)], observedAt: "2026-08-02T20:00:00-04:00"
    )
    let publishedAt = Date(timeIntervalSince1970: 1_700_000_000)

    let mapped = try makeProviderStatus(
        from: entry, snapshotUpdatedAt: "2026-08-02T20:05:00-04:00", publishedAt: publishedAt
    )

    #expect(mapped.providerName == "Codex")
    // no separate display-name table — the producer's name IS the display name
    #expect(mapped.providerDisplayName == "Codex")
    #expect(mapped.observedAt == "2026-08-02T20:00:00-04:00")
    #expect(mapped.snapshotUpdatedAt == "2026-08-02T20:05:00-04:00")
    #expect(mapped.publishedAt == publishedAt)
    #expect(mapped.windows == entry.windows)
    #expect(mapped.data == entry.data)
}

@Test func makeProviderStatusPreservesFailureMetadataAndSyncSource() throws {
    let entry = ProviderEntry(
        name: "Copilot", ok: false, error: "provider probe timed out",
        windows: [], data: ["payg_enabled": .bool(false)], observedAt: nil
    )
    let syncSource = SyncSource(computerName: "Build Mac", userName: "runner")

    let mapped = try makeProviderStatus(
        from: entry,
        snapshotUpdatedAt: "2026-08-02T20:05:00-04:00",
        publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
        syncSource: syncSource
    )

    #expect(mapped.ok == false)
    #expect(mapped.errorMessage == "provider probe timed out")
    #expect(mapped.observedAt == nil)
    #expect(mapped.data == entry.data)
    #expect(mapped.syncSource == syncSource)
}

// MARK: - Quiet suppression, check-in, and zone recovery

@Test func contentHashIgnoresTimeAndPaceDriftButKeepsMeaningfulFieldsExact() {
    let baseData: [String: JSONValue] = [
        "banked_reset_count": .double(2),
        "banked_reset_generation": .string("01234567-89ab-4cde-8f01-23456789abcd"),
        "banked_reset_observed_at": .string("2026-08-02T20:00:00-04:00")
    ]
    let base = status(
        name: "Codex", percentLeft: 80.0, resetISO: "2026-08-08T05:00:00-04:00",
        paceDelta: 0.05, data: baseData,
        observedAt: "2026-08-02T20:00:00-04:00", snapshotUpdatedAt: "2026-08-02T20:00:00-04:00"
    )
    var driftedData = baseData
    driftedData["banked_reset_observed_at"] = .string("2026-08-02T20:06:00-04:00")
    let drifted = status(
        name: "Codex", percentLeft: 80.0, resetISO: "2026-08-08T05:00:00-04:00",
        paceDelta: 0.09, data: driftedData,
        observedAt: "2026-08-02T20:06:00-04:00", snapshotUpdatedAt: "2026-08-02T20:06:00-04:00",
        publishedAt: Date(timeIntervalSince1970: 1_700_000_360)
    )
    #expect(PublishCoordinator.contentHash(for: base) == PublishCoordinator.contentHash(for: drifted))

    let changedPercent = status(name: "Codex", percentLeft: 79.9, resetISO: "2026-08-08T05:00:00-04:00",
                                paceDelta: 0.05, data: baseData)
    let changedReset = status(name: "Codex", percentLeft: 80.0, resetISO: "2026-08-09T05:00:00-04:00",
                              paceDelta: 0.05, data: baseData)
    let changedOK = status(name: "Codex", ok: false, percentLeft: 80.0, resetISO: "2026-08-08T05:00:00-04:00",
                           paceDelta: 0.05, data: baseData)
    let changedError = status(name: "Codex", errorMessage: "timeout", percentLeft: 80.0,
                              resetISO: "2026-08-08T05:00:00-04:00", paceDelta: 0.05, data: baseData)
    let changedWarning = status(name: "Codex", percentLeft: 80.0, resetISO: "2026-08-08T05:00:00-04:00",
                                paceDelta: -0.20, data: baseData)
    let changedDepleted = status(name: "Codex", percentLeft: 0.0, resetISO: "2026-08-08T05:00:00-04:00",
                                 paceDelta: 0.05, data: baseData)
    for variant in [changedPercent, changedReset, changedOK, changedError, changedWarning, changedDepleted] {
        #expect(PublishCoordinator.contentHash(for: base) != PublishCoordinator.contentHash(for: variant))
    }
}

@Test func advancingClockSuppressesTwoToEightMinutesChecksInAtTenAndSavesPercentChange() async throws {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let database = MockCloudDatabase()
    let coordinator = PublishCoordinator(database: database, zoneID: zoneID, now: { clock.now() })
    let formatter = ISO8601DateFormatter()

    func batch(codexPercent: Double, pace: Double) -> [ProviderStatus] {
        let now = clock.now()
        let stamp = formatter.string(from: now)
        let banked: [String: JSONValue] = [
            "banked_reset_count": .double(2),
            "banked_reset_generation": .string("01234567-89ab-4cde-8f01-23456789abcd"),
            "banked_reset_observed_at": .string(stamp)
        ]
        return [
            status(name: "Codex", percentLeft: codexPercent, resetISO: "2026-08-08T05:00:00-04:00",
                   paceDelta: pace, data: banked, observedAt: stamp, snapshotUpdatedAt: stamp, publishedAt: now),
            status(name: "Claude", percentLeft: 70.0, resetISO: "2026-08-08T05:00:00-04:00",
                   paceDelta: pace, observedAt: stamp, snapshotUpdatedAt: stamp, publishedAt: now)
        ]
    }

    try await coordinator.upsert(batch(codexPercent: 80.0, pace: 0.01))
    #expect(await database.modifyCallCount == 1)

    for index in 0 ..< 4 {
        clock.advance(by: 120)
        try await coordinator.upsert(batch(codexPercent: 80.0, pace: 0.02 + Double(index) * 0.01))
    }
    #expect(await database.modifyCallCount == 1)
    #expect(await database.savedZones.count == 1)

    // At 10 minutes, check-in saves every provider in one push.
    clock.advance(by: 120)
    try await coordinator.upsert(batch(codexPercent: 80.0, pace: 0.06))
    #expect(await database.modifyCallCount == 2)
    let checkInRecords = await database.recordsPerCall[1]
    #expect(Set(checkInRecords.map(\.recordID)) == Set([recordID("Codex"), recordID("Claude")]))

    // A real percentage change saves immediately, without waiting for the next check-in.
    clock.advance(by: 120)
    try await coordinator.upsert(batch(codexPercent: 79.0, pace: 0.05))
    #expect(await database.modifyCallCount == 3)
    let changedRecords = await database.recordsPerCall[2]
    #expect(changedRecords.map(\.recordID) == [recordID("Codex")])

    // 8 minutes later (20m total), Claude's last save is 10 minutes old so both check in together.
    clock.advance(by: 8 * 60)
    try await coordinator.upsert(batch(codexPercent: 79.0, pace: 0.09))
    #expect(await database.modifyCallCount == 4)
    let secondCheckInRecords = await database.recordsPerCall[3]
    #expect(Set(secondCheckInRecords.map(\.recordID)) == Set([recordID("Codex"), recordID("Claude")]))
}

@Test func failedSaveDoesNotCountAsCheckIn() async throws {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let database = MockCloudDatabase()
    let coordinator = PublishCoordinator(database: database, zoneID: zoneID, now: { clock.now() })
    let formatter = ISO8601DateFormatter()

    func codexStatus() -> [ProviderStatus] {
        let now = clock.now()
        let stamp = formatter.string(from: now)
        return [status(name: "Codex", observedAt: stamp, snapshotUpdatedAt: stamp, publishedAt: now)]
    }

    try await coordinator.upsert(codexStatus())
    #expect(await database.modifyCallCount == 1)

    // 10-minute check-in fails and must not reset the check-in timer.
    clock.advance(by: 600)
    await database.setScriptedResponses([[recordID("Codex"): .failure(CKError(.networkUnavailable))]])
    do {
        try await coordinator.upsert(codexStatus())
        Issue.record("Expected failed check-in to throw")
    } catch let error as PublishCoordinatorError {
        #expect(error == .recordFailures(1))
    }
    #expect(await database.modifyCallCount == 2)

    // Two minutes later, the check-in is still due and succeeds.
    clock.advance(by: 120)
    await database.setScriptedResponses([])
    try await coordinator.upsert(codexStatus())
    #expect(await database.modifyCallCount == 3)

    // Two minutes after the successful check-in, quiet cycles stay suppressed.
    clock.advance(by: 120)
    try await coordinator.upsert(codexStatus())
    #expect(await database.modifyCallCount == 3)
}

@Test func deletedZonePerRecordRecoversWithinSamePublish() async throws {
    for code: CKError.Code in [.zoneNotFound, .userDeletedZone] {
        let database = MockCloudDatabase()
        let coordinator = PublishCoordinator(database: database, zoneID: zoneID)
        try await coordinator.upsert([status(name: "Codex", percentLeft: 80.0)])
        #expect(await database.savedZones.count == 1)

        let saved = CKRecord(recordType: CloudKitConstants.recordType, recordID: recordID("Codex"))
        await database.setScriptedResponses([
            [recordID("Codex"): .failure(CKError(code))],
            [recordID("Codex"): .success(saved)]
        ])
        try await coordinator.upsert([status(name: "Codex", percentLeft: 70.0)])

        #expect(await database.savedZones.count == 2)
        #expect(await database.modifyCallCount == 3)
        #expect(await coordinator.publishState(for: "Codex")?.lastSavedContentHash
            == PublishCoordinator.contentHash(for: status(name: "Codex", percentLeft: 70.0)))
    }
}

@Test func deletedZoneForWholeOperationCarriesErrorAndRecoversWithinSamePublish() async throws {
    for code: CKError.Code in [.zoneNotFound, .userDeletedZone] {
        let database = MockCloudDatabase()
        let coordinator = PublishCoordinator(database: database, zoneID: zoneID)
        try await coordinator.upsert([status(name: "Codex", percentLeft: 80.0)])

        let gate = OperationFailureGate()
        await database.setModifyHandler { records, savePolicy in
            let shouldFail = gate.consumeFirstFailure()
            return await CKDatabaseAdapter.modifyRecords(toSave: records, savePolicy: savePolicy) { operation in
                if shouldFail {
                    operation.modifyRecordsResultBlock?(.failure(CKError(code)))
                } else {
                    for record in records {
                        operation.perRecordSaveBlock?(record.recordID, .success(record))
                    }
                    operation.modifyRecordsResultBlock?(.success(()))
                }
            }
        }

        try await coordinator.upsert([status(name: "Codex", percentLeft: 65.0)])
        #expect(await database.savedZones.count == 2)
        #expect(await database.modifyCallCount == 3)
    }
}

@Test func twoQuietCyclesMakeAtMostOneZoneCall() async throws {
    let database = MockCloudDatabase()
    let coordinator = PublishCoordinator(database: database, zoneID: zoneID)

    try await coordinator.upsert([])
    try await coordinator.upsert([])

    #expect(await database.savedZones.count <= 1)
    #expect(await coordinator.zoneInvocationCount <= 1)
}

@Test func staleThresholdExceedsCheckInPlusOneRefreshCycle() {
    let refreshCycleSeconds: TimeInterval = 120
    #expect(staleThresholdSeconds > PublishCoordinator.checkInIntervalSeconds + refreshCycleSeconds)
}

private final class OperationFailureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false

    func consumeFirstFailure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return false }
        failed = true
        return true
    }
}
