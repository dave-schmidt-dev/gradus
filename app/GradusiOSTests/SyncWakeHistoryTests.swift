import Foundation
@testable import GradusiOS
import Testing

/// Manual clock for repeatable day boundaries, gaps, and bursts.
private final class ControlledClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(startingAt date: Date) {
        current = date
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

private final class BlockedSummaryReader: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    func read(stored: SyncWakeSummary) -> SyncWakeSummary? {
        started.signal()
        guard release.wait(timeout: .now() + 6) == .success else { return nil }
        return stored
    }
}

private final class HistoryFixture {
    let directory: URL
    let clock: ControlledClock
    let history: SyncWakeHistory

    init(directory: URL, clock: ControlledClock) {
        self.directory = directory
        self.clock = clock
        history = SyncWakeHistory(directory: directory, now: { clock.now() })
    }

    deinit {
        history.flush()
        try? FileManager.default.removeItem(at: directory)
    }
}

struct SyncWakeHistoryTests {
    private static let baseDate = Date(timeIntervalSince1970: 1_767_225_600)
    private static let daySeconds: TimeInterval = 24 * 60 * 60

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncWakeHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeHistory(directory: URL, clock: ControlledClock) -> SyncWakeHistory {
        SyncWakeHistory(directory: directory, now: { clock.now() })
    }

    private func makeFixture(startingAt date: Date = Self.baseDate) throws -> HistoryFixture {
        try HistoryFixture(directory: makeDirectory(), clock: ControlledClock(startingAt: date))
    }

    private func readSummary(directory: URL, clock: ControlledClock) -> SyncWakeSummary {
        let history = makeHistory(directory: directory, clock: clock)
        history.flush()
        return history.loadSummary()
    }

    private func count(
        in summary: SyncWakeSummary, source: SyncWakeSource, stage: SyncWakeStage, outcome: SyncWakeOutcome
    ) -> UInt32 {
        let key = "\(source.rawValue).\(stage.rawValue).\(outcome.rawValue)"
        return summary.buckets.reduce(UInt32(0)) { $0 + ($1.counts[key] ?? 0) }
    }

    @Test
    func fixedTaxonomyRoundTripsEverySourceStageAndOutcome() throws {
        #expect(SyncWakeSource.allCases.map(\.rawValue) == ["launch", "scene", "push", "scheduled", "manual"])
        #expect(SyncWakeStage.allCases.map(\.rawValue) == [
            "registration", "subscription", "activeScene", "push", "scheduledRequest",
            "scheduledDelivery", "preflight", "readAdmission", "diskCommit", "skip",
            "cancellation", "expiration", "timeout", "completion"
        ])
        #expect(SyncWakeOutcome.allCases.map(\.rawValue) == [
            "success", "failure", "skipped", "unchanged", "changed", "storageFailure", "unavailable",
            "cancelled", "timedOut"
        ])

        let fixture = try makeFixture(), directory = fixture.directory, clock = fixture.clock, history = fixture.history
        for dayIndex in 0 ..< SyncWakeHistory.retainedDailyBuckets {
            for source in SyncWakeSource.allCases {
                for stage in SyncWakeStage.allCases {
                    for outcome in SyncWakeOutcome.allCases {
                        history.record(source: source, stage: stage, outcome: outcome)
                    }
                }
            }
            if dayIndex + 1 < SyncWakeHistory.retainedDailyBuckets { clock.advance(by: Self.daySeconds) }
        }
        history.flush()

        let summary = readSummary(directory: directory, clock: clock)
        #expect(summary.schemaVersion == SyncWakeHistory.schemaVersion)
        #expect(summary.buckets.count == SyncWakeHistory.retainedDailyBuckets)
        let data = try Data(contentsOf: history.fileURL)
        #expect(data.count <= SyncWakeHistory.maximumStoredBytes)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var strings = Set<String>()
        Self.collectStrings(from: object, into: &strings)
        let fields = ["schemaVersion", "buckets", "day", "counts", "lastSeen", "lastFailureSource",
                      "lastFailureStage", "lastFailureAt", "lastDurableCommitAt", "lastQuietGap",
                      "previousCommitAt", "commitAt", "source"]
        let tokens = Set(fields + SyncWakeSource.allCases.map(\.rawValue)
            + SyncWakeStage.allCases.map(\.rawValue) + SyncWakeOutcome.allCases.map(\.rawValue))
        #expect(strings.allSatisfy {
            tokens.contains($0) || SyncWakeHistory.isKnownDay($0) || SyncWakeHistory.isKnownStorageKey($0)
        })
        for source in SyncWakeSource.allCases {
            for stage in SyncWakeStage.allCases {
                for outcome in SyncWakeOutcome.allCases {
                    #expect(count(in: summary, source: source, stage: stage, outcome: outcome) == 35)
                }
            }
        }
        let resumed = makeHistory(directory: directory, clock: clock)
        resumed.record(source: .launch, stage: .registration, outcome: .success)
        resumed.flush()
        let continued = readSummary(directory: directory, clock: clock)
        #expect(count(in: continued, source: .launch, stage: .registration, outcome: .success) == 36)
    }

    @Test
    func twentyDayGapAndFailureSurviveOrdinarySuccesses() throws {
        let fixture = try makeFixture(), directory = fixture.directory, clock = fixture.clock, history = fixture.history

        history.record(source: .push, stage: .diskCommit, outcome: .success)
        clock.advance(by: Self.daySeconds - 1)
        history.record(source: .push, stage: .diskCommit, outcome: .success)
        #expect(history.loadSummary().lastQuietGap == nil)
        clock.advance(by: 1)
        history.record(source: .push, stage: .diskCommit, outcome: .success)
        clock.advance(by: Self.daySeconds * 20)
        history.record(source: .push, stage: .push, outcome: .success)
        clock.advance(by: 6 * 60)
        history.record(source: .push, stage: .diskCommit, outcome: .success)
        history.record(source: .push, stage: .preflight, outcome: .failure)

        var summary = history.loadSummary()
        let gap = try #require(summary.lastQuietGap)
        #expect(gap.previousCommitAt == Self.baseDate.addingTimeInterval(Self.daySeconds))
        #expect(gap.commitAt == Self.baseDate.addingTimeInterval(Self.daySeconds * 21 + 6 * 60))
        #expect(gap.source == .push)
        #expect(summary.lastFailureAt == Self.baseDate.addingTimeInterval(Self.daySeconds * 21 + 6 * 60))
        #expect(summary.lastFailureSource == .push)
        #expect(summary.lastFailureStage == .preflight)

        for _ in 0 ..< 20 {
            clock.advance(by: Self.daySeconds / 4)
            history.record(source: .scene, stage: .diskCommit, outcome: .success)
            history.record(source: .manual, stage: .completion, outcome: .unchanged)
        }
        history.flush()

        summary = readSummary(directory: directory, clock: clock)
        #expect(summary.lastQuietGap?.commitAt == Self.baseDate.addingTimeInterval(Self.daySeconds * 21 + 6 * 60))
        #expect(summary.lastFailureStage == .preflight)
        #expect(summary.buckets.count <= SyncWakeHistory.retainedDailyBuckets)
    }

    @Test
    func firstLoadIsOffCallerAndGapUsesFirstLocalReceipt() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = ControlledClock(startingAt: Self.baseDate.addingTimeInterval(60 * 60))
        let gate = BlockedSummaryReader()
        let stored = SyncWakeSummary(
            schemaVersion: SyncWakeHistory.schemaVersion, buckets: [], lastFailureSource: nil,
            lastFailureStage: nil, lastFailureAt: nil, lastDurableCommitAt: Self.baseDate, lastQuietGap: nil
        )
        let history = SyncWakeHistory(
            fileURL: directory.appendingPathComponent("history.json"), now: { clock.now() },
            storedSummaryReader: { _ in gate.read(stored: stored) }
        )
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            history.record(source: .push, stage: .diskCommit, outcome: .success)
            returned.signal()
        }
        func observed(_ signal: DispatchSemaphore) async -> Bool {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: signal.wait(timeout: .now() + 2) == .success)
                }
            }
        }
        #expect(await observed(gate.started))
        let recordReturned = await observed(returned)
        #expect(recordReturned)
        if recordReturned {
            clock.advance(by: 48 * 60 * 60)
            history.record(source: .push, stage: .diskCommit, outcome: .success)
        }
        gate.release.signal()
        if !recordReturned { _ = await observed(returned) }
        history.flush()

        let gap = try #require(history.loadSummary().lastQuietGap)
        #expect(gap.previousCommitAt == Self.baseDate.addingTimeInterval(60 * 60))
        #expect(gap.commitAt == Self.baseDate.addingTimeInterval(49 * 60 * 60))
    }

    @Test
    func burstBeyondThirtyTwoEventsAggregatesExactly() throws {
        let fixture = try makeFixture(), directory = fixture.directory, clock = fixture.clock, history = fixture.history
        history.record(source: .scheduled, stage: .preflight, outcome: .timedOut)
        for index in 0 ..< 40 {
            history.record(source: .push, stage: .completion, outcome: index.isMultiple(of: 2) ? .changed : .unchanged)
        }
        clock.advance(by: 2 * 60 * 60)
        history.record(source: .push, stage: .completion, outcome: .changed)
        clock.advance(by: -60 * 60)
        history.record(source: .push, stage: .completion, outcome: .changed)
        history.record(source: .push, stage: .cancellation, outcome: .cancelled)
        history.flush()

        let summary = readSummary(directory: directory, clock: clock)
        #expect(summary.lastFailureStage == .preflight && summary.lastFailureSource == .scheduled)
        #expect(summary.buckets.count == 1)
        #expect(count(in: summary, source: .push, stage: .completion, outcome: .changed) == 22)
        #expect(count(in: summary, source: .push, stage: .completion, outcome: .unchanged) == 20)
        #expect(
            summary.buckets.first?.lastSeen["push.completion.changed"]
                == Self.baseDate.addingTimeInterval(2 * 60 * 60)
        )
    }

    @Test
    func concurrentRecordsProduceExactTotals() async throws {
        let fixture = try makeFixture(), directory = fixture.directory, clock = fixture.clock, history = fixture.history

        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    for _ in 0 ..< 30 {
                        history.record(source: .push, stage: .completion, outcome: .changed)
                        history.record(source: .scene, stage: .skip, outcome: .skipped)
                    }
                }
            }
        }
        history.flush()

        let summary = readSummary(directory: directory, clock: clock)
        #expect(count(in: summary, source: .push, stage: .completion, outcome: .changed) == 240)
        #expect(count(in: summary, source: .scene, stage: .skip, outcome: .skipped) == 240)
    }

    @Test
    func dayRotationAndThirtyFiveDayRetentionHold() throws {
        let fixture = try makeFixture(), directory = fixture.directory, clock = fixture.clock, history = fixture.history

        clock.advance(by: 86340)
        history.record(source: .scene, stage: .activeScene, outcome: .success)
        clock.advance(by: 120)
        history.record(source: .scene, stage: .activeScene, outcome: .success)
        #expect(history.loadSummary().buckets.map(\.day) == ["2026-01-01", "2026-01-02"])

        for _ in 0 ..< 40 {
            clock.advance(by: Self.daySeconds)
            history.record(source: .scheduled, stage: .scheduledRequest, outcome: .success)
        }
        history.flush()

        let summary = readSummary(directory: directory, clock: clock)
        #expect(summary.buckets.count == SyncWakeHistory.retainedDailyBuckets)
        #expect(summary.buckets.first?.day == "2026-01-08")
        #expect(summary.buckets.last?.day == "2026-02-11")

        clock.advance(by: 100 * Self.daySeconds)
        history.record(source: .scheduled, stage: .scheduledRequest, outcome: .success)
        #expect(history.loadSummary().buckets.map(\.day) == [SyncWakeHistory.utcDay(of: clock.now())])
    }
}

extension SyncWakeHistoryTests {
    @Test
    func corruptAndOversizedFilesAreDiscardedAndRecordingContinues() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = ControlledClock(startingAt: Self.baseDate)
        let fileURL = directory.appendingPathComponent("sync-wake-history.json")

        try Data("definitely not json".utf8).write(to: fileURL)
        var history = makeHistory(directory: directory, clock: clock)
        history.flush()
        var summary = history.loadSummary()
        #expect(summary.buckets.isEmpty)
        #expect(summary.lastQuietGap == nil)
        history.record(source: .push, stage: .diskCommit, outcome: .success)
        history.flush()
        summary = readSummary(directory: directory, clock: clock)
        #expect(count(in: summary, source: .push, stage: .diskCommit, outcome: .success) == 1)

        let encoded = try JSONEncoder().encode(summary)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["padding"] = String(repeating: "p", count: SyncWakeHistory.maximumStoredBytes + 1)
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL)
        history = makeHistory(directory: directory, clock: clock)
        history.flush()
        #expect(history.loadSummary().buckets.isEmpty)
        let blocker = directory.appendingPathComponent("blocker")
        try Data([0]).write(to: blocker)
        let unwritten = blocker.appendingPathComponent("sync-wake-history.json")
        let blocked = SyncWakeHistory(fileURL: unwritten, now: { clock.now() })
        for _ in 0 ..< 5 { blocked.record(source: .push, stage: .completion, outcome: .failure) }
        blocked.flush()
        summary = blocked.loadSummary()
        #expect(count(in: summary, source: .push, stage: .completion, outcome: .failure) == 5)
        #expect(summary.lastFailureStage == .completion)
        #expect(!FileManager.default.fileExists(atPath: unwritten.path))
    }

    @Test
    func backwardClockTimeIsTolerated() throws {
        let fixture = try makeFixture(), directory = fixture.directory, clock = fixture.clock, history = fixture.history

        clock.advance(by: 2 * Self.daySeconds)
        history.record(source: .push, stage: .diskCommit, outcome: .success)
        clock.advance(by: -Self.daySeconds)
        history.record(source: .scene, stage: .diskCommit, outcome: .success)

        var summary = history.loadSummary()
        #expect(summary.lastDurableCommitAt == Self.baseDate.addingTimeInterval(2 * Self.daySeconds))
        #expect(summary.buckets.contains { $0.day == "2026-01-02" })

        clock.advance(by: 2 * Self.daySeconds + 25 * 60 * 60)
        history.record(source: .push, stage: .diskCommit, outcome: .success)
        history.flush()

        summary = readSummary(directory: directory, clock: clock)
        let gap = try #require(summary.lastQuietGap)
        #expect(gap.previousCommitAt == Self.baseDate.addingTimeInterval(2 * Self.daySeconds))
        #expect(gap.commitAt == Self.baseDate.addingTimeInterval(3 * Self.daySeconds + 25 * 60 * 60))
    }

    @Test
    func saturatingCountersHoldAtLimitInsteadOfOverflowing() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = ControlledClock(startingAt: Self.baseDate)
        let fileURL = directory.appendingPathComponent("sync-wake-history.json")
        let saturated = SyncWakeSummary(
            schemaVersion: SyncWakeHistory.schemaVersion,
            buckets: [
                SyncWakeDailyBucket(day: "2026-01-01", counts: [
                    "push.completion.changed": UInt32.max, "push.completion.changed.": 7
                ], lastSeen: [:]),
                SyncWakeDailyBucket(day: "2026-02-30", counts: ["push.completion.changed": 9], lastSeen: [:])
            ],
            lastFailureSource: nil, lastFailureStage: nil, lastFailureAt: nil,
            lastDurableCommitAt: nil, lastQuietGap: nil
        )
        try JSONEncoder().encode(saturated).write(to: fileURL)

        let history = makeHistory(directory: directory, clock: clock)
        history.record(source: .push, stage: .completion, outcome: .changed)
        history.flush()

        let summary = readSummary(directory: directory, clock: clock)
        #expect(summary.buckets.count == 1)
        #expect(summary.buckets.first?.counts["push.completion.changed"] == UInt32.max)
        #expect(summary.buckets.first?.counts["push.completion.changed."] == nil)
        #expect(!SyncWakeHistory.isKnownStorageKey("push.completion.changed."))
    }

    private static func collectStrings(from value: Any, into strings: inout Set<String>) {
        switch value {
        case let object as [String: Any]:
            object.keys.forEach { strings.insert($0) }
            object.values.forEach { collectStrings(from: $0, into: &strings) }
        case let array as [Any]:
            array.forEach { collectStrings(from: $0, into: &strings) }
        case let string as String:
            strings.insert(string)
        default:
            break
        }
    }
}
