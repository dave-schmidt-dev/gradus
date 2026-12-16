import BackgroundTasks
import Foundation

enum BackgroundRefreshScheduleResult: Equatable, Sendable {
    case scheduled
    case preservedEarlier
    case cancelled
    case superseded
    case inert
    case failed
}

enum BackgroundRefreshPendingRequest: Equatable, Sendable {
    case none
    case pending(Date?)
}

enum BackgroundRefreshScheduleDecision: Equatable, Sendable {
    case cancel
    case preserve
    case submit

    static func decide(
        eligible: Bool,
        preserveEarlier: Bool,
        requestedDate: Date,
        pending: BackgroundRefreshPendingRequest
    ) -> Self {
        guard eligible else { return .cancel }
        guard preserveEarlier, case let .pending(date) = pending else { return .submit }
        guard let date else { return .preserve }
        return date <= requestedDate ? .preserve : .submit
    }
}

protocol BackgroundRefreshScheduling: Sendable {
    func reconcile(
        eligible: Bool,
        generation: UInt64,
        earliestBeginDate: Date,
        preserveEarlier: Bool
    ) async -> BackgroundRefreshScheduleResult
}

protocol BackgroundRefreshRequestClient: Sendable {
    func pendingRequest() async -> BackgroundRefreshPendingRequest
    func submit(earliestBeginDate: Date) async throws
    func cancelOwnedRequest()
}

private struct SystemBackgroundRefreshRequestClient: BackgroundRefreshRequestClient, @unchecked Sendable {
    let scheduler: BGTaskScheduler

    func pendingRequest() async -> BackgroundRefreshPendingRequest {
        let request = await scheduler.pendingTaskRequests().first {
            $0.identifier == SystemBackgroundRefreshScheduler.identifier
        }
        guard let request else { return .none }
        return .pending(request.earliestBeginDate)
    }

    func submit(earliestBeginDate: Date) async throws {
        let request = BGAppRefreshTaskRequest(identifier: SystemBackgroundRefreshScheduler.identifier)
        request.earliestBeginDate = earliestBeginDate
        if #available(iOS 27.0, *) {
            try await scheduler.submitTaskRequest(request)
        } else {
            try scheduler.submit(request)
        }
    }

    func cancelOwnedRequest() {
        scheduler.cancel(taskRequestWithIdentifier: SystemBackgroundRefreshScheduler.identifier)
    }
}

/// Owns the one permitted app-refresh request and serializes its replacement.
actor SystemBackgroundRefreshScheduler: BackgroundRefreshScheduling {
    static let identifier = "com.zerodelta.gradus.ios.refresh"

    private let client: any BackgroundRefreshRequestClient
    private var latestGeneration: UInt64 = 0
    private var latestEligibility = false
    private var latestDate = Date.distantFuture
    private var latestPreservesEarlier = true

    init(scheduler: BGTaskScheduler = .shared) {
        client = SystemBackgroundRefreshRequestClient(scheduler: scheduler)
    }

    init(client: any BackgroundRefreshRequestClient) {
        self.client = client
    }

    func reconcile(
        eligible: Bool,
        generation: UInt64,
        earliestBeginDate: Date,
        preserveEarlier: Bool
    ) async -> BackgroundRefreshScheduleResult {
        guard generation >= latestGeneration else { return .superseded }
        latestGeneration = generation
        latestEligibility = eligible
        latestDate = earliestBeginDate
        latestPreservesEarlier = preserveEarlier

        if !eligible {
            client.cancelOwnedRequest()
            return .cancelled
        }

        let pending: BackgroundRefreshPendingRequest = preserveEarlier
            ? await client.pendingRequest() : .none
        guard generation == latestGeneration else { return .superseded }
        let decision = BackgroundRefreshScheduleDecision.decide(
            eligible: eligible, preserveEarlier: preserveEarlier,
            requestedDate: earliestBeginDate, pending: pending
        )
        if decision == .preserve { return .preservedEarlier }
        guard decision == .submit else { return .cancelled }

        do {
            // Same-ID requests replace in place, so a failed submit keeps the old request.
            try await client.submit(earliestBeginDate: earliestBeginDate)
        } catch {
            if let latestResult = await reconcileLatestAfterSuspension(generation: generation) {
                return latestResult
            }
            return generation == latestGeneration ? .failed : .superseded
        }
        if let latestResult = await reconcileLatestAfterSuspension(generation: generation) {
            return latestResult
        }
        return .scheduled
    }

    private func reconcileLatestAfterSuspension(generation: UInt64) async -> BackgroundRefreshScheduleResult? {
        guard generation != latestGeneration else { return nil }
        guard latestEligibility else {
            client.cancelOwnedRequest()
            return .superseded
        }
        return await reconcile(
            eligible: true, generation: latestGeneration,
            earliestBeginDate: latestDate, preserveEarlier: latestPreservesEarlier
        )
    }
}

/// Simulator and hosted tests never submit requests to the operating system.
actor InertBackgroundRefreshScheduler: BackgroundRefreshScheduling {
    func reconcile(
        eligible _: Bool,
        generation _: UInt64,
        earliestBeginDate _: Date,
        preserveEarlier _: Bool
    ) async -> BackgroundRefreshScheduleResult {
        .inert
    }
}
