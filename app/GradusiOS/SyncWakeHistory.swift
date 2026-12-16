import Foundation

/// Fixed wake or sync trigger recorded per event.
public enum SyncWakeSource: String, Codable, CaseIterable, Sendable {
    case launch, scene, push, scheduled, manual
}

/// Fixed lifecycle boundary recorded for wake and sync work.
public enum SyncWakeStage: String, Codable, CaseIterable, Sendable {
    case registration, subscription, activeScene, push, scheduledRequest, scheduledDelivery
    case preflight, readAdmission, diskCommit, skip, cancellation, expiration, timeout, completion
}

/// Fixed outcome values paired with `SyncWakeStage`.
public enum SyncWakeOutcome: String, Codable, CaseIterable, Sendable {
    case success, failure, skipped, unchanged, changed, storageFailure, unavailable, cancelled, timedOut
}

/// A quiet interval between two successful durable read commits.
public struct SyncWakeQuietGap: Codable, Equatable, Sendable {
    public let previousCommitAt: Date
    public let commitAt: Date
    public let source: SyncWakeSource
}

/// One UTC calendar day of fixed-key counters and timestamps.
public struct SyncWakeDailyBucket: Codable, Equatable, Sendable {
    /// UTC calendar day, "yyyy-MM-dd".
    public let day: String
    public var counts: [String: UInt32]
    public var lastSeen: [String: Date]
}

/// Bounded aggregate evidence; this never stores an event stream.
public struct SyncWakeSummary: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public var buckets: [SyncWakeDailyBucket]
    public var lastFailureSource: SyncWakeSource?
    public var lastFailureStage: SyncWakeStage?
    public var lastFailureAt: Date?
    public var lastDurableCommitAt: Date?
    public var lastQuietGap: SyncWakeQuietGap?
}

/// Test seam shared by the wake and sync paths.
public protocol SyncWakeRecording: Sendable {
    func record(source: SyncWakeSource, stage: SyncWakeStage, outcome: SyncWakeOutcome)
}

/// Dependency-free no-op for previews, sample mode, and tests.
public struct NoopSyncWakeRecording: SyncWakeRecording {
    public init() {}

    public func record(source _: SyncWakeSource, stage _: SyncWakeStage, outcome _: SyncWakeOutcome) {}
}

private struct SyncWakeCommitEvidence {
    let date: Date
    let source: SyncWakeSource
}

/// Retains fixed private wake and sync evidence with one coalesced off-main writer.
public final class SyncWakeHistory: SyncWakeRecording, @unchecked Sendable {
    public static let schemaVersion = 1
    public static let retainedDailyBuckets = 35
    static let minimumQuietGapSeconds: TimeInterval = 24 * 60 * 60
    static let maximumStoredBytes = 8 * 1024 * 1024

    public let fileURL: URL
    private let now: @Sendable () -> Date
    private let storedSummaryReader: @Sendable (URL) -> SyncWakeSummary?
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "com.zerodelta.gradus.sync-wake-history", qos: .utility)
    private var summary = SyncWakeSummary(
        schemaVersion: 1, buckets: [], lastFailureSource: nil,
        lastFailureStage: nil, lastFailureAt: nil, lastDurableCommitAt: nil, lastQuietGap: nil
    )
    private var loadedFromDisk = false
    private var dirty = false
    private var workScheduled = false
    private var earliestLocalCommit: SyncWakeCommitEvidence?
    private var latestEventDate: Date?

    public convenience init(
        directory: URL,
        filename: String = "sync-wake-history.json",
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(fileURL: directory.appendingPathComponent(filename), now: now)
    }

    public init(fileURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.now = now
        storedSummaryReader = { Self.decodeStoredSummary(at: $0) }
    }

    init(
        fileURL: URL,
        now: @escaping @Sendable () -> Date,
        storedSummaryReader: @escaping @Sendable (URL) -> SyncWakeSummary?
    ) {
        self.fileURL = fileURL
        self.now = now
        self.storedSummaryReader = storedSummaryReader
    }

    public func record(source: SyncWakeSource, stage: SyncWakeStage, outcome: SyncWakeOutcome) {
        let date = now()
        let day = Self.utcDay(of: date)
        lock.lock()
        apply(source, stage, outcome, at: date, day: day)
        let shouldSchedule = scheduleWorkLocked()
        lock.unlock()
        if shouldSchedule { writer.async { self.drainWriter() } }
    }

    /// Returns the current memory snapshot and starts a pending disk load.
    /// Call `flush()` when a caller needs restored data before continuing.
    public func loadSummary() -> SyncWakeSummary {
        lock.lock()
        let snapshot = summary
        let shouldSchedule = loadedFromDisk ? false : scheduleWorkLocked()
        lock.unlock()
        if shouldSchedule { writer.async { self.drainWriter() } }
        return snapshot
    }

    /// Waits for queued reads and writes. Ordinary callers need not use this.
    public func flush() {
        writer.sync { drainWriter() }
    }

    private func scheduleWorkLocked() -> Bool {
        guard !workScheduled else { return false }
        workScheduled = true
        return true
    }

    private func apply(
        _ source: SyncWakeSource, _ stage: SyncWakeStage, _ outcome: SyncWakeOutcome,
        at date: Date, day: String
    ) {
        let key = Self.storageKey(source: source, stage: stage, outcome: outcome)
        if let index = summary.buckets.firstIndex(where: { $0.day == day }) {
            tally(key, at: date, into: &summary.buckets[index])
        } else {
            var bucket = SyncWakeDailyBucket(day: day, counts: [:], lastSeen: [:])
            tally(key, at: date, into: &bucket)
            summary.buckets.append(bucket)
        }
        latestEventDate = max(latestEventDate ?? date, date)
        if outcome == .failure || outcome == .storageFailure || outcome == .timedOut,
           summary.lastFailureAt.map({ date > $0 }) ?? true {
            summary.lastFailureSource = source
            summary.lastFailureStage = stage
            summary.lastFailureAt = date
        }
        if stage == .diskCommit, outcome == .success,
           summary.lastDurableCommitAt.map({ date > $0 }) ?? true {
            if let previous = summary.lastDurableCommitAt,
               date.timeIntervalSince(previous) >= Self.minimumQuietGapSeconds {
                summary.lastQuietGap = SyncWakeQuietGap(
                    previousCommitAt: previous, commitAt: date, source: source
                )
            }
            summary.lastDurableCommitAt = date
            if earliestLocalCommit.map({ date < $0.date }) ?? true {
                earliestLocalCommit = SyncWakeCommitEvidence(date: date, source: source)
            }
        }
        Self.prune(&summary, relativeTo: latestEventDate ?? date)
        dirty = true
    }

    private func tally(_ key: String, at date: Date, into bucket: inout SyncWakeDailyBucket) {
        let current = bucket.counts[key] ?? 0
        bucket.counts[key] = current == UInt32.max ? current : current + 1
        if bucket.lastSeen[key].map({ $0 < date }) ?? true { bucket.lastSeen[key] = date }
    }

    private func drainWriter() {
        while true {
            lock.lock()
            let needsLoad = !loadedFromDisk
            lock.unlock()

            if needsLoad {
                let stored = storedSummaryReader(fileURL).map { Self.normalize($0, relativeTo: now()) }
                let storedLatestDay = stored.flatMap { Self.latestDayStart(in: $0.buckets) }
                lock.lock()
                if !loadedFromDisk {
                    if let stored { merge(stored) }
                    loadedFromDisk = true
                    let currentDate = now()
                    latestEventDate = [latestEventDate, storedLatestDay, currentDate].compactMap(\.self).max()
                    let referenceDate = latestEventDate ?? currentDate
                    Self.prune(&summary, relativeTo: referenceDate)
                }
                lock.unlock()
                continue
            }

            lock.lock()
            guard dirty else {
                workScheduled = false
                lock.unlock()
                return
            }
            dirty = false
            let snapshot = summary
            lock.unlock()

            Self.persistIfPossible(snapshot, to: fileURL)
        }
    }

    /// Merges normalized persisted totals with records made while the read waited.
    private func merge(_ storedSummary: SyncWakeSummary) {
        let localSummary = summary
        var byDay = Dictionary(uniqueKeysWithValues: storedSummary.buckets.map { ($0.day, $0) })
        for localBucket in localSummary.buckets {
            var merged = byDay[localBucket.day]
                ?? SyncWakeDailyBucket(day: localBucket.day, counts: [:], lastSeen: [:])
            for (key, count) in localBucket.counts {
                merged.counts[key] = Self.saturatingAdd(merged.counts[key] ?? 0, count)
            }
            for (key, date) in localBucket.lastSeen where merged.lastSeen[key].map({ $0 < date }) ?? true {
                merged.lastSeen[key] = date
            }
            byDay[localBucket.day] = merged
        }
        summary.buckets = byDay.values.sorted { $0.day < $1.day }

        let failure = (localSummary.lastFailureAt ?? .distantPast) > (storedSummary.lastFailureAt ?? .distantPast)
            ? localSummary : storedSummary
        summary.lastFailureSource = failure.lastFailureSource
        summary.lastFailureStage = failure.lastFailureStage
        summary.lastFailureAt = failure.lastFailureAt

        let storedCommit = storedSummary.lastDurableCommitAt
        let localCommit = localSummary.lastDurableCommitAt
        summary.lastDurableCommitAt = [storedCommit, localCommit].compactMap(\.self).max()
        var gaps = [storedSummary.lastQuietGap].compactMap(\.self)
        if let localGap = localSummary.lastQuietGap {
            if let storedCommit, storedCommit > localGap.previousCommitAt, storedCommit < localGap.commitAt {
                if localGap.commitAt.timeIntervalSince(storedCommit) >= Self.minimumQuietGapSeconds {
                    gaps.append(SyncWakeQuietGap(
                        previousCommitAt: storedCommit, commitAt: localGap.commitAt, source: localGap.source
                    ))
                }
            } else {
                gaps.append(localGap)
            }
        }
        if let storedCommit, let firstLocal = earliestLocalCommit,
           firstLocal.date > storedCommit,
           firstLocal.date.timeIntervalSince(storedCommit) >= Self.minimumQuietGapSeconds {
            gaps.append(SyncWakeQuietGap(
                previousCommitAt: storedCommit, commitAt: firstLocal.date, source: firstLocal.source
            ))
        }
        summary.lastQuietGap = gaps.max { $0.commitAt < $1.commitAt }
    }
}

extension SyncWakeHistory {
    private static let utcDayFormat = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()

    private static func persistIfPossible(_ snapshot: SyncWakeSummary, to fileURL: URL) {
        guard let data = try? JSONEncoder().encode(snapshot), data.count <= maximumStoredBytes else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Diagnostics must never alter wake or sync work.
        }
    }

    static func decodeStoredSummary(at fileURL: URL) -> SyncWakeSummary? {
        do {
            let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if let size, size > maximumStoredBytes { return nil }
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: maximumStoredBytes + 1),
                  data.count <= maximumStoredBytes,
                  let decoded = try? JSONDecoder().decode(SyncWakeSummary.self, from: data),
                  decoded.schemaVersion == schemaVersion
            else { return nil }
            return decoded
        } catch {
            return nil
        }
    }

    static func normalize(_ input: SyncWakeSummary, relativeTo date: Date) -> SyncWakeSummary {
        var byDay: [String: SyncWakeDailyBucket] = [:]
        for bucket in input.buckets where isKnownDay(bucket.day) {
            var accumulated = byDay[bucket.day]
                ?? SyncWakeDailyBucket(day: bucket.day, counts: [:], lastSeen: [:])
            for (key, count) in bucket.counts where isKnownStorageKey(key) {
                accumulated.counts[key] = saturatingAdd(accumulated.counts[key] ?? 0, count)
            }
            for (key, seenAt) in bucket.lastSeen where isKnownStorageKey(key) {
                if accumulated.lastSeen[key].map({ $0 > seenAt }) ?? false { continue }
                accumulated.lastSeen[key] = seenAt
            }
            byDay[bucket.day] = accumulated
        }
        var normalized = input
        normalized.buckets = byDay.values.sorted { $0.day < $1.day }
        let referenceDate = max(date, latestDayStart(in: normalized.buckets) ?? date)
        prune(&normalized, relativeTo: referenceDate)

        if normalized.lastFailureSource == nil || normalized.lastFailureStage == nil
            || normalized.lastFailureAt.map({ !isValidDate($0) }) ?? true {
            normalized.lastFailureSource = nil
            normalized.lastFailureStage = nil
            normalized.lastFailureAt = nil
        }
        if let gap = normalized.lastQuietGap,
           !isValid(gap, relativeTo: referenceDate) {
            normalized.lastQuietGap = nil
        }
        if let commitAt = normalized.lastDurableCommitAt, !isValidDate(commitAt) {
            normalized.lastDurableCommitAt = nil
        }
        return normalized
    }

    static func saturatingAdd(_ left: UInt32, _ right: UInt32) -> UInt32 {
        let sum = UInt64(left) + UInt64(right)
        return sum >= UInt64(UInt32.max) ? UInt32.max : UInt32(sum)
    }

    static func storageKey(
        source: SyncWakeSource, stage: SyncWakeStage, outcome: SyncWakeOutcome
    ) -> String {
        "\(source.rawValue).\(stage.rawValue).\(outcome.rawValue)"
    }

    static func isKnownStorageKey(_ key: String) -> Bool {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3
            && SyncWakeSource(rawValue: String(parts[0])) != nil
            && SyncWakeStage(rawValue: String(parts[1])) != nil
            && SyncWakeOutcome(rawValue: String(parts[2])) != nil
    }

    static func isKnownDay(_ day: String) -> Bool {
        let bytes = Array(day.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
              bytes.enumerated().allSatisfy({ $0.offset == 4 || $0.offset == 7 || (48 ... 57).contains($0.element) }),
              let parsed = try? utcDayFormat.parseStrategy.parse(day)
        else { return false }
        return utcDayFormat.format(parsed) == day
    }

    static func utcDay(of date: Date) -> String {
        utcDayFormat.format(date)
    }

    private static func prune(_ summary: inout SyncWakeSummary, relativeTo date: Date) {
        let cutoff = utcDay(of: date.addingTimeInterval(-Double(retainedDailyBuckets - 1) * 86400))
        summary.buckets = summary.buckets.filter { $0.day >= cutoff }
        if let failureAt = summary.lastFailureAt, utcDay(of: failureAt) < cutoff {
            summary.lastFailureSource = nil
            summary.lastFailureStage = nil
            summary.lastFailureAt = nil
        }
        if let gap = summary.lastQuietGap, !isValid(gap, relativeTo: date) { summary.lastQuietGap = nil }
    }

    private static func latestDayStart(in buckets: [SyncWakeDailyBucket]) -> Date? {
        guard let day = buckets.map(\.day).max(), isKnownDay(day) else { return nil }
        return try? utcDayFormat.parseStrategy.parse(day)
    }

    private static func isValid(_ gap: SyncWakeQuietGap, relativeTo date: Date) -> Bool {
        isValidDate(gap.previousCommitAt) && isValidDate(gap.commitAt)
            && gap.commitAt > gap.previousCommitAt
            && gap.commitAt.timeIntervalSince(gap.previousCommitAt) >= minimumQuietGapSeconds
            && utcDay(of: gap.commitAt) >= utcDay(
                of: date.addingTimeInterval(-Double(retainedDailyBuckets - 1) * 86400)
            )
    }

    private static func isValidDate(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite
            && date.timeIntervalSince1970 >= -62_135_596_800
            && date.timeIntervalSince1970 <= 253_402_300_799
    }
}
