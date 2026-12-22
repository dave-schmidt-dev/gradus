import BackgroundTasks
import Foundation
import UserNotifications

protocol BackgroundRefreshTaskControl: AnyObject, Sendable {
    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void)
    func complete(success: Bool)
}

final class UIKitBackgroundRefreshTaskControl: BackgroundRefreshTaskControl, @unchecked Sendable {
    private let task: BGAppRefreshTask

    init(_ task: BGAppRefreshTask) {
        self.task = task
    }

    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) {
        task.expirationHandler = handler
    }

    func complete(success: Bool) {
        task.setTaskCompleted(success: success)
    }
}

private final class BackgroundRefreshDelivery: @unchecked Sendable {
    private let task: any BackgroundRefreshTaskControl
    private let recording: any SyncWakeRecording
    private let onExpiration: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var completed = false
    private var workTask: Task<Void, Never>?
    private var readTask: Task<BackgroundRefreshReadOutcome, Never>?
    private var rearmWaitTask: Task<Bool, Never>?

    init(
        task: any BackgroundRefreshTaskControl,
        recording: any SyncWakeRecording,
        onExpiration: (@Sendable () -> Void)? = nil
    ) {
        self.task = task
        self.recording = recording
        self.onExpiration = onExpiration
    }

    func install(work: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = completed
        if !shouldCancel { workTask = work }
        lock.unlock()
        if shouldCancel { work.cancel() }
    }

    func install(read: Task<BackgroundRefreshReadOutcome, Never>) {
        lock.lock()
        let shouldCancel = completed
        if !shouldCancel { readTask = read }
        lock.unlock()
        if shouldCancel { read.cancel() }
    }

    func install(rearmWait: Task<Bool, Never>) {
        lock.lock()
        let shouldCancel = completed
        if !shouldCancel { rearmWaitTask = rearmWait }
        lock.unlock()
        if shouldCancel { rearmWait.cancel() }
    }

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func expire() {
        finish(success: false, terminalOutcome: nil, expired: true)
    }

    func complete(outcome: BackgroundRefreshReadOutcome) {
        finish(success: outcome.taskSucceeded, terminalOutcome: outcome.wakeOutcome, expired: false)
    }

    private func finish(success: Bool, terminalOutcome: SyncWakeOutcome?, expired: Bool) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let work = workTask
        let read = readTask
        let rearmWait = rearmWaitTask
        workTask = nil
        readTask = nil
        rearmWaitTask = nil
        lock.unlock()

        if expired {
            onExpiration?()
            recording.record(source: .scheduled, stage: .expiration, outcome: .failure)
            work?.cancel()
            read?.cancel()
            rearmWait?.cancel()
        } else if let terminalOutcome {
            recording.record(source: .scheduled, stage: .completion, outcome: terminalOutcome)
        }
        task.complete(success: success)
    }
}

/// Coordinates BGTaskScheduler callbacks without blocking the main actor on a
/// registration or submission result.
@MainActor
final class BackgroundRefreshCoordinator {
    typealias Eligibility = @MainActor () -> Bool
    typealias Read = @MainActor () async -> BackgroundRefreshReadOutcome
    typealias Register = (@escaping @Sendable (any BackgroundRefreshTaskControl) -> Void) -> Bool

    private let scheduler: any BackgroundRefreshScheduling
    private let recording: any SyncWakeRecording
    private let isEligible: Eligibility
    private let read: Read
    private let register: Register?
    private let now: @Sendable () -> Date
    private let rearmWaitSeconds: TimeInterval
    private let onExpiration: (@Sendable () -> Void)?
    private var didRegister = false
    private var scheduleGeneration: UInt64 = 0

    init(
        scheduler: any BackgroundRefreshScheduling,
        recording: any SyncWakeRecording,
        isEligible: @escaping Eligibility,
        read: @escaping Read,
        register: Register? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        rearmWaitSeconds: TimeInterval = SyncDeadline.scheduledRearmSeconds,
        onExpiration: (@Sendable () -> Void)? = nil
    ) {
        self.scheduler = scheduler
        self.recording = recording
        self.isEligible = isEligible
        self.read = read
        self.register = register
        self.now = now
        self.rearmWaitSeconds = rearmWaitSeconds
        self.onExpiration = onExpiration
    }

    func registerOnce() {
        guard !didRegister else { return }
        didRegister = true
        guard let register else { return }
        let recording = recording
        let onExpiration = onExpiration
        let succeeded = register { [weak self, recording, onExpiration] task in
            guard let self else {
                task.complete(success: false)
                return
            }
            let delivery = BackgroundRefreshDelivery(
                task: task, recording: recording, onExpiration: onExpiration
            )
            task.setExpirationHandler { delivery.expire() }
            let work = Task { @MainActor [weak self, delivery] in
                guard let self else {
                    delivery.complete(outcome: .failed)
                    return
                }
                await run(delivery)
            }
            delivery.install(work: work)
        }
        recording.record(
            source: .scheduled, stage: .registration, outcome: succeeded ? .success : .failure
        )
    }

    func scheduleOpportunity(source: SyncWakeSource) {
        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        let eligible = isEligible()
        Task { [scheduler, recording, now] in
            let result = await scheduler.reconcile(
                eligible: eligible,
                generation: generation,
                earliestBeginDate: now().addingTimeInterval(30 * 60),
                preserveEarlier: true
            )
            recording.record(
                source: source, stage: .scheduledRequest,
                outcome: Self.recordedOutcome(for: result, eligible: eligible)
            )
        }
    }

    private func run(_ delivery: BackgroundRefreshDelivery) async {
        guard !delivery.isCompleted else { return }
        recording.record(source: .scheduled, stage: .scheduledDelivery, outcome: .success)
        guard isEligible() else {
            recording.record(source: .scheduled, stage: .skip, outcome: .skipped)
            scheduleGeneration &+= 1
            _ = await scheduler.reconcile(
                eligible: false, generation: scheduleGeneration,
                earliestBeginDate: now(), preserveEarlier: false
            )
            delivery.complete(outcome: .skipped)
            return
        }

        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        let rearm = Task { @MainActor [weak self] in
            await self?.submitSuccessor(generation: generation) ?? false
        }
        let boundedRearm = Task { @MainActor [recording, rearmWaitSeconds] in
            do {
                return try await SyncDeadline.withTimeout(
                    seconds: rearmWaitSeconds,
                    operation: { await rearm.value }
                )
            } catch is SyncDeadlineError {
                recording.record(source: .scheduled, stage: .timeout, outcome: .timedOut)
                return false
            } catch {
                return false
            }
        }
        delivery.install(rearmWait: boundedRearm)
        let read = Task { @MainActor [read] in await read() }
        delivery.install(read: read)

        let readOutcome = await read.value
        _ = await boundedRearm.value
        guard !delivery.isCompleted else { return }
        if readOutcome == .cancelled {
            recording.record(source: .scheduled, stage: .cancellation, outcome: .cancelled)
        }
        delivery.complete(outcome: readOutcome)
    }

    private func submitSuccessor(generation: UInt64) async -> Bool {
        let result = await scheduler.reconcile(
            eligible: isEligible(), generation: generation,
            earliestBeginDate: now().addingTimeInterval(30 * 60), preserveEarlier: false
        )
        let eligible = isEligible()
        recording.record(
            source: .scheduled, stage: .scheduledRequest,
            outcome: Self.recordedOutcome(for: result, eligible: eligible)
        )
        if !eligible {
            scheduleOpportunity(source: .scheduled)
            return false
        }
        return result == .scheduled || result == .superseded
    }

    private static func recordedOutcome(
        for result: BackgroundRefreshScheduleResult, eligible: Bool
    ) -> SyncWakeOutcome {
        switch result {
        case .scheduled, .preservedEarlier: .success
        case .cancelled where !eligible: .skipped
        case .cancelled, .failed: .failure
        case .superseded, .inert: .skipped
        }
    }
}

@MainActor
extension AppDelegate {
    func registerBackgroundRefreshHandler() {
        backgroundRefreshCoordinator?.registerOnce()
    }

    func scheduleBackgroundRefresh(source: SyncWakeSource) {
        backgroundRefreshCoordinator?.scheduleOpportunity(source: source)
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated static let foregroundPresentationOptions: UNNotificationPresentationOptions = [.banner, .list, .sound]

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        Self.foregroundPresentationOptions
    }
}
