import Foundation

struct SharedDeltaReadKey: Equatable, Sendable {
    let accountGeneration: UInt64
    let lifecycleEpoch: LiveLifecycleGate.Epoch?

    func isOlder(than other: Self) -> Bool {
        accountGeneration < other.accountGeneration
            || Self.epoch(lifecycleEpoch, isOlderThan: other.lifecycleEpoch)
    }

    private static func epoch(_ candidate: UInt64?, isOlderThan current: UInt64?) -> Bool {
        switch (candidate, current) {
        case let (.some(candidate), .some(current)): candidate < current
        case (.none, .some): true
        case (.some, .none), (.none, .none): false
        }
    }
}

/// Shares one tagged delta operation while keeping caller cancellation local.
final class SharedDeltaRead: @unchecked Sendable {
    private typealias Continuation = CheckedContinuation<BackgroundRefreshReadOutcome, Never>

    private struct Run {
        let key: SharedDeltaReadKey
        var continuations: [UUID: Continuation]
        var activeWaiters: Set<UUID>
        var task: Task<Void, Never>?
        var acceptsWaiters = true
    }

    private let lock = NSLock()
    private var currentRunID: UUID?
    private var newestKey: SharedDeltaReadKey?
    private var runs: [UUID: Run] = [:]
    private var waiterRunIDs: [UUID: UUID] = [:]

    var activeWaiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentRunID.flatMap { runs[$0]?.activeWaiters.count } ?? 0
    }

    func value(
        for key: SharedDeltaReadKey,
        operation: @escaping @Sendable () async -> BackgroundRefreshReadOutcome
    ) async -> BackgroundRefreshReadOutcome {
        let waiterID = UUID()
        let cancellation = WaiterCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                join(
                    waiterID: waiterID, cancellation: cancellation,
                    continuation: continuation, key: key, operation: operation
                )
            }
        } onCancel: {
            cancellation.cancel()
            detach(waiterID)
        }
    }

    private func join(
        waiterID: UUID,
        cancellation: WaiterCancellation,
        continuation: Continuation,
        key: SharedDeltaReadKey,
        operation: @escaping @Sendable () async -> BackgroundRefreshReadOutcome
    ) {
        guard !cancellation.isCancelled else {
            continuation.resume(returning: .cancelled)
            return
        }

        var cancelledTask: Task<Void, Never>?
        var runID: UUID?
        var shouldStart = false
        lock.lock()
        if let newestKey, key.isOlder(than: newestKey) {
            lock.unlock()
            continuation.resume(returning: .cancelled)
            return
        }
        if let currentRunID,
           var current = runs[currentRunID], current.key == key, current.acceptsWaiters {
            current.continuations[waiterID] = continuation
            current.activeWaiters.insert(waiterID)
            runs[currentRunID] = current
            waiterRunIDs[waiterID] = currentRunID
            runID = currentRunID
        } else {
            newestKey = key
            if let oldRunID = currentRunID, var oldRun = runs[oldRunID] {
                oldRun.acceptsWaiters = false
                runs[oldRunID] = oldRun
                cancelledTask = oldRun.task
            }
            let newRunID = UUID()
            runs[newRunID] = Run(
                key: key,
                continuations: [waiterID: continuation], activeWaiters: [waiterID], task: nil
            )
            currentRunID = newRunID
            waiterRunIDs[waiterID] = newRunID
            runID = newRunID
            shouldStart = true
        }
        lock.unlock()
        cancelledTask?.cancel()

        guard let runID else { return }
        if shouldStart { start(runID: runID, operation: operation) }
        if cancellation.isCancelled { detach(waiterID) }
    }

    private func start(
        runID: UUID,
        operation: @escaping @Sendable () async -> BackgroundRefreshReadOutcome
    ) {
        let task = Task { [weak self] in
            let outcome = await operation()
            self?.finish(runID: runID, outcome: outcome)
        }
        lock.lock()
        var shouldCancel = false
        if var run = runs[runID] {
            run.task = task
            shouldCancel = !run.acceptsWaiters || run.activeWaiters.isEmpty
            runs[runID] = run
        } else {
            lock.unlock()
            task.cancel()
            return
        }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    private func detach(_ waiterID: UUID) {
        var cancelledTask: Task<Void, Never>?
        var continuation: Continuation?
        lock.lock()
        if let runID = waiterRunIDs.removeValue(forKey: waiterID),
           var run = runs[runID] {
            continuation = run.continuations.removeValue(forKey: waiterID)
            _ = run.activeWaiters.remove(waiterID)
            if run.activeWaiters.isEmpty {
                run.acceptsWaiters = false
                if currentRunID == runID { currentRunID = nil }
                cancelledTask = run.task
            }
            runs[runID] = run
        }
        lock.unlock()
        cancelledTask?.cancel()
        continuation?.resume(returning: .cancelled)
    }

    private func finish(runID: UUID, outcome: BackgroundRefreshReadOutcome) {
        lock.lock()
        guard let run = runs.removeValue(forKey: runID) else {
            lock.unlock()
            return
        }
        if currentRunID == runID { currentRunID = nil }
        let continuations = Array(run.continuations.values)
        run.continuations.keys.forEach { waiterRunIDs.removeValue(forKey: $0) }
        lock.unlock()
        continuations.forEach { $0.resume(returning: outcome) }
    }
}

private final class WaiterCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
