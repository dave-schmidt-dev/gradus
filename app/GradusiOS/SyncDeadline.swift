import Foundation

enum SyncDeadlineError: Error, Equatable {
    case timedOut
}

public enum BackgroundSyncOutcome: Equatable, Sendable {
    case changed
    case unchanged
    case failed
}

/// Races one asynchronous operation against a deadline and caller cancellation.
/// The losing operation is cancelled but never joined, so a transport that
/// ignores cancellation cannot hold the caller or lifecycle gate indefinitely.
enum SyncDeadline {
    // A cold zone read can succeed after 18 seconds. Allow the CloudKit
    // request window on screen. A delivered push has its own shorter budget.
    static let foregroundFetchSeconds: TimeInterval = 30
    static let accountStatusSeconds: TimeInterval = 5
    static let subscriptionSeconds: TimeInterval = 3
    static let backgroundPushSeconds: TimeInterval = 20
    static let scheduledRefreshSeconds: TimeInterval = 25
    static let scheduledRearmSeconds: TimeInterval = 3
    static let scheduledRecentReceiptSeconds: TimeInterval = 180

    static func withTimeout<Value: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let race = SyncDeadlineRace<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard race.install(continuation) else { return }
                race.start(seconds: seconds, operation: operation)
            }
        } onCancel: {
            race.cancel()
        }
    }
}

private final class SyncDeadlineRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var operationTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var result: Result<Value, any Error>?
    private var finished = false

    func install(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        lock.lock()
        let terminalResult = result
        let shouldWait = !finished
        if shouldWait {
            self.continuation = continuation
        }
        lock.unlock()

        if let terminalResult {
            continuation.resume(with: terminalResult)
            return false
        }
        return shouldWait
    }

    func start(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> Value
    ) {
        lock.lock()
        let alreadyFinished = finished
        lock.unlock()
        guard !alreadyFinished else { return }

        let worker = Task { [weak self] in
            do {
                let value = try await operation()
                self?.finish(.success(value))
            } catch {
                self?.finish(.failure(error))
            }
        }
        store(worker, asDeadline: false)

        let timer = Task { [weak self] in
            guard seconds > 0 else {
                self?.finish(.failure(SyncDeadlineError.timedOut))
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } catch {
                return
            }
            self?.finish(.failure(SyncDeadlineError.timedOut))
        }
        store(timer, asDeadline: true)
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func store(_ task: Task<Void, Never>, asDeadline: Bool) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished {
            if asDeadline {
                deadlineTask = task
            } else {
                operationTask = task
            }
        }
        lock.unlock()
        if alreadyFinished { task.cancel() }
    }

    private func finish(_ result: Result<Value, any Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        self.result = result
        let savedContinuation = continuation
        continuation = nil
        let savedOperationTask = operationTask
        operationTask = nil
        let savedDeadlineTask = deadlineTask
        deadlineTask = nil
        lock.unlock()

        savedOperationTask?.cancel()
        savedDeadlineTask?.cancel()
        savedContinuation?.resume(with: result)
    }
}
