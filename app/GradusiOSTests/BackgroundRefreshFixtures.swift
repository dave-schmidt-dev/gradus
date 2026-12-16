import Foundation
@testable import GradusiOS

final class TestBackgroundRefreshRegistrar: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (any BackgroundRefreshTaskControl) -> Void)?
    private var count = 0

    var registrationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func register(_ handler: @escaping @Sendable (any BackgroundRefreshTaskControl) -> Void) -> Bool {
        lock.lock()
        count += 1
        self.handler = handler
        lock.unlock()
        return true
    }

    func deliver(_ task: any BackgroundRefreshTaskControl) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(task)
    }
}

final class TestBackgroundRefreshTask: BackgroundRefreshTaskControl, @unchecked Sendable {
    private let lock = NSLock()
    private var expiration: (@Sendable () -> Void)?
    private var completionWaiters: [CheckedContinuation<Bool, Never>] = []
    private var completions: [Bool] = []
    private let expireWhenInstalled: Bool

    init(expireWhenInstalled: Bool = false) {
        self.expireWhenInstalled = expireWhenInstalled
    }

    var completionValues: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return completions
    }

    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        expiration = handler
        lock.unlock()
        if expireWhenInstalled { handler() }
    }

    func complete(success: Bool) {
        lock.lock()
        completions.append(success)
        let waiters = completionWaiters
        completionWaiters.removeAll()
        lock.unlock()
        waiters.forEach { $0.resume(returning: success) }
    }

    func expire() {
        lock.lock()
        let expiration = expiration
        lock.unlock()
        expiration?()
    }

    func waitForCompletion() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result = completions.first {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                completionWaiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

actor TestBackgroundRefreshScheduler: BackgroundRefreshScheduling {
    struct Call {
        let eligible: Bool
        let preserveEarlier: Bool
    }

    private let suspended: Bool
    private var configuredResult: BackgroundRefreshScheduleResult
    private var continuations: [CheckedContinuation<BackgroundRefreshScheduleResult, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Bool, Never>)] = []
    private var completionCount = 0
    private var completionWaiters: [(Int, CheckedContinuation<Bool, Never>)] = []
    private(set) var calls: [Call] = []

    init(
        suspended: Bool = false,
        result: BackgroundRefreshScheduleResult = .scheduled
    ) {
        self.suspended = suspended
        configuredResult = result
    }

    func reconcile(
        eligible: Bool,
        generation _: UInt64,
        earliestBeginDate _: Date,
        preserveEarlier: Bool
    ) async -> BackgroundRefreshScheduleResult {
        calls.append(Call(eligible: eligible, preserveEarlier: preserveEarlier))
        let reached = countWaiters.filter { calls.count >= $0.0 }
        countWaiters.removeAll { calls.count >= $0.0 }
        reached.forEach { $0.1.resume(returning: true) }
        guard suspended else {
            completionCount += 1
            return eligible ? configuredResult : .cancelled
        }
        let result = await withCheckedContinuation { continuations.append($0) }
        completionCount += 1
        let reachedCompletions = completionWaiters.filter { completionCount >= $0.0 }
        completionWaiters.removeAll { completionCount >= $0.0 }
        reachedCompletions.forEach { $0.1.resume(returning: true) }
        return result
    }

    func waitForCallCount(_ expected: Int) async -> Bool {
        if calls.count >= expected { return true }
        return await withCheckedContinuation { countWaiters.append((expected, $0)) }
    }

    func releaseNext(_ result: BackgroundRefreshScheduleResult) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: result)
    }

    func waitForCompletionCount(_ expected: Int) async -> Bool {
        if completionCount >= expected { return true }
        return await withCheckedContinuation { completionWaiters.append((expected, $0)) }
    }
}

actor TestBackgroundRefreshRead {
    private let result: BackgroundRefreshReadOutcome
    private var started = false
    private var startWaiters: [CheckedContinuation<Bool, Never>] = []
    private(set) var readCount = 0

    init(_ result: BackgroundRefreshReadOutcome) {
        self.result = result
    }

    func read() async -> BackgroundRefreshReadOutcome {
        readCount += 1
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume(returning: true) }
        return result
    }

    func waitForRead() async -> Bool {
        if started { return true }
        return await withCheckedContinuation { startWaiters.append($0) }
    }
}

final class TestBackgroundRefreshRequestClient: BackgroundRefreshRequestClient, @unchecked Sendable {
    private enum SubmissionError: Error {
        case rejected
    }

    private let lock = NSLock()
    private var pending: BackgroundRefreshPendingRequest
    private let suspendedSubmissionLimit: Int
    private var rejectSubmission = false
    private var submissionContinuations: [CheckedContinuation<Void, Never>] = []
    private var submissionCountWaiters: [(Int, CheckedContinuation<Bool, Never>)] = []
    private var storedSubmissionCount = 0
    private var storedCancelCount = 0

    init(
        pending: BackgroundRefreshPendingRequest = .none,
        suspendedSubmissionLimit: Int = 0
    ) {
        self.pending = pending
        self.suspendedSubmissionLimit = suspendedSubmissionLimit
    }

    var submissionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedSubmissionCount
    }

    var cancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCancelCount
    }

    func pendingRequest() async -> BackgroundRefreshPendingRequest {
        lock.withLock { pending }
    }

    func submit(earliestBeginDate: Date) async throws {
        await withCheckedContinuation { continuation in
            lock.lock()
            storedSubmissionCount += 1
            let shouldSuspend = storedSubmissionCount <= suspendedSubmissionLimit
            if shouldSuspend { submissionContinuations.append(continuation) }
            let reached = submissionCountWaiters.filter { storedSubmissionCount >= $0.0 }
            submissionCountWaiters.removeAll { storedSubmissionCount >= $0.0 }
            lock.unlock()
            reached.forEach { $0.1.resume(returning: true) }
            if !shouldSuspend { continuation.resume() }
        }

        try lock.withLock {
            if rejectSubmission {
                rejectSubmission = false
                throw SubmissionError.rejected
            }
            pending = .pending(earliestBeginDate)
        }
    }

    func cancelOwnedRequest() {
        lock.lock()
        storedCancelCount += 1
        pending = .none
        lock.unlock()
    }

    func setPending(_ value: BackgroundRefreshPendingRequest) {
        lock.lock()
        pending = value
        lock.unlock()
    }

    func rejectNextSubmission() {
        lock.lock()
        rejectSubmission = true
        lock.unlock()
    }

    func waitForSubmissionCount(_ expected: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if storedSubmissionCount >= expected {
                lock.unlock()
                continuation.resume(returning: true)
            } else {
                submissionCountWaiters.append((expected, continuation))
                lock.unlock()
            }
        }
    }

    func releaseSubmission(at index: Int = 0) {
        lock.lock()
        guard submissionContinuations.indices.contains(index) else {
            lock.unlock()
            return
        }
        let continuation = submissionContinuations.remove(at: index)
        lock.unlock()
        continuation.resume()
    }
}

final class TestSyncWakeRecorder: SyncWakeRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [TestSyncWakeEvent] = []

    var events: [TestSyncWakeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }

    func record(source: SyncWakeSource, stage: SyncWakeStage, outcome: SyncWakeOutcome) {
        lock.lock()
        storedEvents.append(TestSyncWakeEvent(source: source, stage: stage, outcome: outcome))
        lock.unlock()
    }
}

struct TestSyncWakeEvent {
    let source: SyncWakeSource
    let stage: SyncWakeStage
    let outcome: SyncWakeOutcome
}

struct BackgroundRefreshTerminalCase {
    let readOutcome: BackgroundRefreshReadOutcome
    let taskSucceeded: Bool
    let recordedOutcome: SyncWakeOutcome
}

@MainActor
func makeTestBackgroundRefreshCoordinator(
    scheduler: TestBackgroundRefreshScheduler = TestBackgroundRefreshScheduler(),
    reads: TestBackgroundRefreshRead = TestBackgroundRefreshRead(.skipped),
    eligibility: @escaping @MainActor () -> Bool = { true },
    register: BackgroundRefreshCoordinator.Register? = nil,
    recording: any SyncWakeRecording = TestSyncWakeRecorder(),
    rearmWaitSeconds: TimeInterval = 1
) -> BackgroundRefreshCoordinator {
    BackgroundRefreshCoordinator(
        scheduler: scheduler,
        recording: recording,
        isEligible: eligibility,
        read: { await reads.read() },
        register: register,
        rearmWaitSeconds: rearmWaitSeconds
    )
}
