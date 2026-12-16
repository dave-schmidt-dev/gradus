import Foundation
@testable import GradusiOS
import Testing

@MainActor
struct BackgroundRefreshTests {
    @Test func handlerRegistrationIsOnceAndBoundToTheSignedPhoneApp() async {
        let registrar = TestBackgroundRefreshRegistrar()
        let coordinator = makeTestBackgroundRefreshCoordinator(register: registrar.register)

        coordinator.registerOnce()
        coordinator.registerOnce()

        #expect(registrar.registrationCount == 1)
        #expect(GradusiOSApp.shouldRegisterBackgroundRefreshHandler(
            isSimulator: false, isTesting: false, bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(!GradusiOSApp.shouldRegisterBackgroundRefreshHandler(
            isSimulator: false, isTesting: true, bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(!GradusiOSApp.shouldRegisterBackgroundRefreshHandler(
            isSimulator: true, isTesting: false, bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(!GradusiOSApp.shouldRegisterBackgroundRefreshHandler(
            isSimulator: false, isTesting: false, bundleIdentifier: "com.zerodelta.gradus.ios.tests"
        ))
        #expect(GradusiOSApp.isXcodeGenTesting(environment: ["GRADUS_XCODEGEN_TESTING": "1"]))
        #expect(!GradusiOSApp.isXcodeGenTesting(environment: ["GRADUS_XCODEGEN_TESTING": "true"]))
        #expect(!GradusiOSApp.shouldUseProductionBackgroundRefresh(
            isSimulator: false, environment: ["GRADUS_XCODEGEN_TESTING": "1"],
            hasFixture: false, bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(!GradusiOSApp.shouldUseProductionBackgroundRefresh(
            isSimulator: false, environment: [:], hasFixture: true,
            bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(!GradusiOSApp.shouldUseProductionBackgroundRefresh(
            isSimulator: false, environment: ["GRADUS_UITEST_FIXTURE": "seeded-dashboard"],
            hasFixture: false, bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(!GradusiOSApp.shouldUseProductionBackgroundRefresh(
            isSimulator: true, environment: [:], hasFixture: false,
            bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        #expect(GradusiOSApp.shouldUseProductionBackgroundRefresh(
            isSimulator: false, environment: [:], hasFixture: false,
            bundleIdentifier: "com.zerodelta.gradus.ios"
        ))
        await checkInertSchedulerHistory()
    }

    private func checkInertSchedulerHistory() async {
        let history = TestSyncWakeRecorder()
        let inert = BackgroundRefreshCoordinator(
            scheduler: InertBackgroundRefreshScheduler(), recording: history,
            isEligible: { true }, read: { .failed }
        )
        inert.scheduleOpportunity(source: .scene)
        let deadline = Date().addingTimeInterval(2)
        while history.events.isEmpty, Date() < deadline { await Task.yield() }
        #expect(history.events.filter { $0.stage == .scheduledRequest }.map(\.outcome) == [.skipped])
    }

    @Test func suppressedDeliveryCancelsOwnedRequestWithoutStartingRead() async {
        var eligible = false
        let scheduler = TestBackgroundRefreshScheduler()
        let reads = TestBackgroundRefreshRead(.changed)
        let registrar = TestBackgroundRefreshRegistrar()
        let coordinator = makeTestBackgroundRefreshCoordinator(
            scheduler: scheduler, reads: reads,
            eligibility: { eligible }, register: registrar.register
        )
        coordinator.registerOnce()
        let task = TestBackgroundRefreshTask()

        registrar.deliver(task)
        #expect(await task.waitForCompletion() == true)
        #expect(await reads.readCount == 0)
        #expect(await scheduler.calls.first?.eligible == false)

        eligible = true
        coordinator.scheduleOpportunity(source: .scene)
        #expect(await scheduler.waitForCallCount(2))
        #expect(await scheduler.calls[1].preserveEarlier)
    }

    @Test func normalCompletionWaitsForRearmAndDurableReadSurvivesRearmFailure() async {
        let scheduler = TestBackgroundRefreshScheduler(suspended: true)
        let reads = TestBackgroundRefreshRead(.changed)
        let registrar = TestBackgroundRefreshRegistrar()
        let coordinator = makeTestBackgroundRefreshCoordinator(
            scheduler: scheduler, reads: reads, register: registrar.register
        )
        coordinator.registerOnce()
        let task = TestBackgroundRefreshTask()

        registrar.deliver(task)
        #expect(await scheduler.waitForCallCount(1))
        #expect(await reads.waitForRead())
        #expect(task.completionValues.isEmpty)
        await scheduler.releaseNext(.failed)

        #expect(await task.waitForCompletion() == true)
        #expect(task.completionValues == [true])
        #expect(await reads.readCount == 1)
    }

    @Test func recentReceiptSkipStillWaitsForRearm() async {
        let scheduler = TestBackgroundRefreshScheduler(suspended: true)
        let reads = TestBackgroundRefreshRead(.skipped)
        let registrar = TestBackgroundRefreshRegistrar()
        let coordinator = makeTestBackgroundRefreshCoordinator(
            scheduler: scheduler, reads: reads, register: registrar.register
        )
        coordinator.registerOnce()
        let task = TestBackgroundRefreshTask()

        registrar.deliver(task)
        #expect(await scheduler.waitForCallCount(1))
        #expect(await reads.waitForRead())
        #expect(task.completionValues.isEmpty)
        await scheduler.releaseNext(.scheduled)

        #expect(await task.waitForCompletion())
        #expect(task.completionValues == [true])
        #expect(await reads.readCount == 1)
    }

    @Test func unreturnedSuccessorTimesOutWithoutDuplicateCompletion() async {
        let scheduler = TestBackgroundRefreshScheduler(suspended: true)
        let reads = TestBackgroundRefreshRead(.skipped)
        let registrar = TestBackgroundRefreshRegistrar()
        let recording = TestSyncWakeRecorder()
        let coordinator = makeTestBackgroundRefreshCoordinator(
            scheduler: scheduler, reads: reads, register: registrar.register,
            recording: recording, rearmWaitSeconds: 0.01
        )
        coordinator.registerOnce()
        let task = TestBackgroundRefreshTask()

        registrar.deliver(task)
        #expect(await scheduler.waitForCallCount(1))
        #expect(await task.waitForCompletion())
        #expect(recording.events.contains {
            $0.stage == .timeout && $0.outcome == .timedOut
        })
        await scheduler.releaseNext(.scheduled)

        #expect(await scheduler.waitForCompletionCount(1))
        #expect(task.completionValues == [true])
    }

    @Test func expirationCompletesImmediatelyAndOnlyOnce() async {
        let scheduler = TestBackgroundRefreshScheduler(suspended: true)
        let reads = TestBackgroundRefreshRead(.skipped)
        let registrar = TestBackgroundRefreshRegistrar()
        let recording = TestSyncWakeRecorder()
        let coordinator = makeTestBackgroundRefreshCoordinator(
            scheduler: scheduler, reads: reads, register: registrar.register, recording: recording
        )
        coordinator.registerOnce()
        let task = TestBackgroundRefreshTask()

        registrar.deliver(task)
        #expect(await scheduler.waitForCallCount(1))
        task.expire()
        #expect(await task.waitForCompletion() == false)
        task.expire()
        await scheduler.releaseNext(.scheduled)
        #expect(await scheduler.waitForCompletionCount(1))
        #expect(task.completionValues == [false])
        #expect(recording.events.filter { $0.stage == .expiration }.count == 1)
        #expect(!recording.events.contains { $0.stage == .completion })
    }

    @Test func expirationBeforeMainActorWorkPreventsTheRead() async {
        let reads = TestBackgroundRefreshRead(.changed)
        let registrar = TestBackgroundRefreshRegistrar()
        let coordinator = makeTestBackgroundRefreshCoordinator(reads: reads, register: registrar.register)
        coordinator.registerOnce()
        let task = TestBackgroundRefreshTask(expireWhenInstalled: true)

        registrar.deliver(task)

        #expect(await task.waitForCompletion() == false)
        #expect(await reads.readCount == 0)
    }

    @Test func consecutiveDeliveriesRunIndependently() async {
        let scheduler = TestBackgroundRefreshScheduler()
        let reads = TestBackgroundRefreshRead(.skipped)
        let registrar = TestBackgroundRefreshRegistrar()
        let coordinator = makeTestBackgroundRefreshCoordinator(
            scheduler: scheduler, reads: reads, register: registrar.register
        )
        coordinator.registerOnce()
        let first = TestBackgroundRefreshTask()
        let second = TestBackgroundRefreshTask()

        registrar.deliver(first)
        #expect(await first.waitForCompletion() == true)
        registrar.deliver(second)
        #expect(await second.waitForCompletion() == true)

        #expect(await reads.readCount == 2)
        #expect(first.completionValues == [true])
        #expect(second.completionValues == [true])
    }
}

extension BackgroundRefreshTests {
    @Test func schedulerPreservesEarlierPendingAndReplacesLaterPending() async {
        let requested = Date(timeIntervalSince1970: 2000)
        let client = TestBackgroundRefreshRequestClient(pending: .pending(requested.addingTimeInterval(-60)))
        let scheduler = SystemBackgroundRefreshScheduler(client: client)

        #expect(await scheduler.reconcile(
            eligible: true, generation: 1, earliestBeginDate: requested, preserveEarlier: true
        ) == .preservedEarlier)
        #expect(client.submissionCount == 0)
        #expect(client.cancelCount == 0)

        client.setPending(.pending(requested.addingTimeInterval(60)))
        #expect(await scheduler.reconcile(
            eligible: true, generation: 2, earliestBeginDate: requested, preserveEarlier: true
        ) == .scheduled)
        #expect(client.submissionCount == 1)
        #expect(await client.pendingRequest() == .pending(requested))
        #expect(client.cancelCount == 0)
    }

    @Test func deniedSubmissionKeepsPendingAndNextOpportunityRetries() async {
        let earlier = Date(timeIntervalSince1970: 2000)
        let requested = earlier.addingTimeInterval(60)
        let client = TestBackgroundRefreshRequestClient(pending: .pending(earlier))
        let scheduler = SystemBackgroundRefreshScheduler(client: client)
        client.rejectNextSubmission()

        #expect(await scheduler.reconcile(
            eligible: true, generation: 1, earliestBeginDate: requested, preserveEarlier: false
        ) == .failed)
        #expect(await client.pendingRequest() == .pending(earlier))

        #expect(await scheduler.reconcile(
            eligible: true, generation: 2, earliestBeginDate: requested, preserveEarlier: false
        ) == .scheduled)
        #expect(await client.pendingRequest() == .pending(requested))
        #expect(client.submissionCount == 2)
        #expect(client.cancelCount == 0)
    }

    @Test func suppressionDuringSubmissionCancelsLateAcceptedRequest() async {
        let requested = Date(timeIntervalSince1970: 2000)
        let client = TestBackgroundRefreshRequestClient(suspendedSubmissionLimit: 1)
        let scheduler = SystemBackgroundRefreshScheduler(client: client)
        let submission = Task {
            await scheduler.reconcile(
                eligible: true, generation: 1, earliestBeginDate: requested, preserveEarlier: false
            )
        }
        #expect(await client.waitForSubmissionCount(1))

        #expect(await scheduler.reconcile(
            eligible: false, generation: 2, earliestBeginDate: requested, preserveEarlier: true
        ) == .cancelled)
        client.releaseSubmission()

        #expect(await submission.value == .superseded)
        #expect(await client.pendingRequest() == .none)
        #expect(client.cancelCount == 2)
    }

    @Test func lateSubmissionReconcilesToNewerEligibleRequest() async {
        let earlierDate = Date(timeIntervalSince1970: 2000)
        let laterDate = earlierDate.addingTimeInterval(300)
        let client = TestBackgroundRefreshRequestClient(suspendedSubmissionLimit: 2)
        let scheduler = SystemBackgroundRefreshScheduler(client: client)
        let older = Task {
            await scheduler.reconcile(
                eligible: true, generation: 1, earliestBeginDate: laterDate, preserveEarlier: false
            )
        }
        #expect(await client.waitForSubmissionCount(1))
        let newer = Task {
            await scheduler.reconcile(
                eligible: true, generation: 2, earliestBeginDate: earlierDate, preserveEarlier: false
            )
        }
        #expect(await client.waitForSubmissionCount(2))
        client.releaseSubmission(at: 1)

        #expect(await newer.value == .scheduled)
        client.releaseSubmission()

        #expect(await older.value == .scheduled)
        #expect(await client.pendingRequest() == .pending(earlierDate))
        #expect(client.cancelCount == 0)
        #expect(client.submissionCount == 3)
    }

    @Test func readTerminalOutcomesArePreservedAndFailuresReachOS() async {
        let cases = [
            BackgroundRefreshTerminalCase(readOutcome: .cancelled, taskSucceeded: false, recordedOutcome: .cancelled),
            BackgroundRefreshTerminalCase(
                readOutcome: .unavailable, taskSucceeded: false, recordedOutcome: .unavailable
            ),
            BackgroundRefreshTerminalCase(readOutcome: .failed, taskSucceeded: false, recordedOutcome: .failure),
            BackgroundRefreshTerminalCase(
                readOutcome: .storageFailure, taskSucceeded: false, recordedOutcome: .storageFailure
            ),
            BackgroundRefreshTerminalCase(readOutcome: .timedOut, taskSucceeded: false, recordedOutcome: .timedOut),
            BackgroundRefreshTerminalCase(readOutcome: .unchanged, taskSucceeded: true, recordedOutcome: .unchanged)
        ]

        for testCase in cases {
            let recording = TestSyncWakeRecorder()
            let registrar = TestBackgroundRefreshRegistrar()
            let coordinator = makeTestBackgroundRefreshCoordinator(
                reads: TestBackgroundRefreshRead(testCase.readOutcome), register: registrar.register,
                recording: recording
            )
            coordinator.registerOnce()
            let task = TestBackgroundRefreshTask()
            registrar.deliver(task)

            #expect(await task.waitForCompletion() == testCase.taskSucceeded)
            #expect(task.completionValues == [testCase.taskSucceeded])
            #expect(recording.events.filter { $0.stage == .completion }.map(\.outcome) == [testCase.recordedOutcome])
        }
    }
}
