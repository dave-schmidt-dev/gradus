import CloudKit
import Foundation
import GradusKit
@testable import GradusMac
import Testing

/// Scripted account status source for publish-gating tests. Every call
/// consumes the next result; after the script ends the last status repeats.
private actor PublishAccountStatusSource: AccountStatusSource {
    private var results: [Result<CKAccountStatus, Error>]
    private var lastStatus: CKAccountStatus = .available

    init(_ statuses: [CKAccountStatus]) {
        results = statuses.map { .success($0) }
    }

    func currentAccountStatus() async throws -> CKAccountStatus {
        guard !results.isEmpty else { return lastStatus }
        let status = try results.removeFirst().get()
        lastStatus = status
        return status
    }
}

private func syncTestPayload() -> SnapshotPayload {
    SnapshotPayload(
        schemaVersion: supportedSchemaVersion,
        updatedAt: "2026-12-16T12:00:00-05:00",
        providers: [
            ProviderEntry(
                name: "Codex",
                ok: true,
                error: nil,
                windows: [
                    ProviderWindow(
                        id: "weekly", percentLeft: 77, resetISO: nil,
                        windowHours: 168, paceDelta: 0.1
                    )
                ],
                data: [:],
                observedAt: "2026-12-16T12:00:00-05:00"
            )
        ]
    )
}

// MARK: - Cloud sync state machine

@Test @MainActor func cloudSyncFailureIsVisibleAndClearsWhenDisabled() throws {
    // Scratch suite: this bundle is hosted, so `.standard` is the shipping
    // app's own preference domain. Isolating the store keeps a test from
    // writing state the real menu then reports as fact.
    let suite = "com.zerodelta.gradus.mac.tests.cloudSyncFailure"
    let defaults = try #require(scratchDefaults(suite))
    defer { removeScratchDefaultsSuite(suite, using: defaults) }

    let viewModel = PublisherViewModel(defaults: defaults)
    viewModel.syncEnabled = true
    let operationID = try #require(viewModel.cloudSyncDidStart())
    #expect(viewModel.syncState == .publishing)
    viewModel.cloudSyncDidFail(operationID: operationID)
    #expect(viewModel.syncState == .failed)
    viewModel.syncEnabled = false
    #expect(viewModel.syncState == .idle)
}

@Test @MainActor func staleCloudSyncCompletionsCannotOverwriteCurrentOrDisabledState() throws {
    // Scratch suite rather than save/restore against `.standard`. This bundle
    // is hosted, so `.standard` is the shipping app's own preference domain --
    // and the save/restore this replaced only covered `syncEnabledKey`, so the
    // moment `cloudSyncDidSucceed` began persisting a timestamp, this test
    // started stamping a live `Date()` into the real menu's state. Isolating
    // the store removes the whole class instead of adding a second key to a
    // list someone has to remember to extend.
    let suite = "com.zerodelta.gradus.mac.tests.staleCloudSync"
    let defaults = try #require(scratchDefaults(suite))
    defer { removeScratchDefaultsSuite(suite, using: defaults) }

    let viewModel = PublisherViewModel(defaults: defaults)
    viewModel.syncEnabled = true
    let olderOperation = try #require(viewModel.cloudSyncDidStart())
    let currentOperation = try #require(viewModel.cloudSyncDidStart())

    viewModel.cloudSyncDidFail(operationID: olderOperation)
    #expect(viewModel.syncState == .publishing)
    viewModel.cloudSyncDidSucceed(operationID: currentOperation)
    #expect(viewModel.syncState == .synced)

    let disabledOperation = try #require(viewModel.cloudSyncDidStart())
    viewModel.syncEnabled = false
    viewModel.cloudSyncDidFail(operationID: disabledOperation)
    #expect(viewModel.syncState == .idle)
}

@Test @MainActor func cloudSyncCannotStartAfterSyncWasDisabled() throws {
    // Scratch suite: this bundle is hosted, so `.standard` is the shipping
    // app's own preference domain. Isolating the store keeps a test from
    // writing state the real menu then reports as fact.
    let suite = "com.zerodelta.gradus.mac.tests.syncDisabled"
    let defaults = try #require(scratchDefaults(suite))
    defer { removeScratchDefaultsSuite(suite, using: defaults) }

    let viewModel = PublisherViewModel(defaults: defaults)
    viewModel.syncEnabled = false

    #expect(viewModel.cloudSyncDidStart() == nil)
    #expect(viewModel.syncState == .idle)
}

@Test @MainActor func pausedSyncIsExposedAndShownAsUnavailableText() throws {
    let suite = "com.zerodelta.gradus.mac.tests.syncPaused"
    let defaults = try #require(scratchDefaults(suite))
    defer { removeScratchDefaultsSuite(suite, using: defaults) }

    let viewModel = PublisherViewModel(defaults: defaults)
    viewModel.syncEnabled = true
    let staleOperation = try #require(viewModel.cloudSyncDidStart())
    viewModel.cloudSyncDidPause()

    #expect(viewModel.syncState == .paused)
    #expect(MenuContentView.syncPausedText == "iCloud unavailable, sync paused")
    // A completion from the superseded operation cannot overwrite the pause.
    viewModel.cloudSyncDidSucceed(operationID: staleOperation)
    #expect(viewModel.syncState == .paused)
}

@Test @MainActor func unavailableAccountThenRecoveryPublishesWithoutRelaunch() async throws {
    let suite = "com.zerodelta.gradus.mac.tests.syncRecovery"
    let defaults = try #require(scratchDefaults(suite))
    defer { removeScratchDefaultsSuite(suite, using: defaults) }
    let viewModel = PublisherViewModel(defaults: defaults)
    viewModel.syncEnabled = true

    let source = PublishAccountStatusSource([.noAccount, .available])
    let monitor = AccountStatusMonitor(source: source, notificationCenter: NotificationCenter()) { _ in }
    await monitor.start()
    #expect(await monitor.lastKnownStatus == .noAccount)

    let database = MockCloudDatabase()
    let coordinator = PublishCoordinator(database: database, zoneID: zoneID)
    let pipeline = PublishPipeline(
        viewModel: viewModel,
        accountMonitor: monitor,
        coordinator: coordinator
    )
    await pipeline.publish(syncTestPayload())

    #expect(await monitor.lastKnownStatus == .available)
    let modifyCallCount = await database.modifyCallCount
    #expect(viewModel.syncState == .synced)
    #expect(viewModel.lastSyncedAt != nil)
    #expect(modifyCallCount > 0)
}

@Test @MainActor func unavailableAccountAfterRefreshExposesPausedState() async throws {
    let suite = "com.zerodelta.gradus.mac.tests.syncUnavailable"
    let defaults = try #require(scratchDefaults(suite))
    defer { removeScratchDefaultsSuite(suite, using: defaults) }
    let viewModel = PublisherViewModel(defaults: defaults)
    viewModel.syncEnabled = true

    let source = PublishAccountStatusSource([.noAccount, .noAccount])
    let monitor = AccountStatusMonitor(source: source, notificationCenter: NotificationCenter()) { _ in }
    await monitor.start()
    let pipeline = PublishPipeline(viewModel: viewModel, accountMonitor: monitor)
    await pipeline.publish(syncTestPayload())

    #expect(await monitor.lastKnownStatus == .noAccount)
    #expect(viewModel.syncState == .paused)
    #expect(MenuContentView.syncPausedText == "iCloud unavailable, sync paused")
    // Calling again while still unavailable leaves the exposed pause stable.
    await pipeline.publish(syncTestPayload())
    #expect(viewModel.syncState == .paused)
}
