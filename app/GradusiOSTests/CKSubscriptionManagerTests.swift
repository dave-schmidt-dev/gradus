import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

// T4.3 gate: both subscriptions (CR-3) are constructed with the fields the
// real CloudKit push path depends on -- verified against a mock database
// (no live CloudKit), since the subscription *objects* themselves are
// plain, locally-constructible value types (unlike CKServerChangeToken).
//
// P5/T5.1 gate (added below the original T4.3 tests): `unsubscribeFromWarnings()`
// removes the subscription by ID, and a failed delete leaves
// `DashboardViewModel.notificationsEnabled` at `true` -- the success-gated
// toggle-off behavior from CR-5, exercised end-to-end through the real
// `DashboardViewModel.setNotificationsEnabled(_:)` against this same mock.

private struct MockDeleteError: Error {}

private final class MockSubscriptionDatabase: SubscriptionDatabase {
    private(set) var saved: [CKSubscription] = []
    var saveCallCount = 0
    var saveErrors: [Error] = []
    private(set) var deletedSubscriptionIDs: [CKSubscription.ID] = []
    var deleteError: Error?

    func saveSubscription(_ subscription: CKSubscription) async throws {
        saveCallCount += 1
        if !saveErrors.isEmpty {
            throw saveErrors.removeFirst()
        }
        saved.append(subscription)
    }

    func deleteSubscription(withID subscriptionID: CKSubscription.ID) async throws {
        if let deleteError {
            throw deleteError
        }
        deletedSubscriptionIDs.append(subscriptionID)
    }
}

private struct RetryableSubscriptionError: Error {}

private actor SuspendedSubscriptionDatabase: SubscriptionDatabase {
    private var continuation: CheckedContinuation<Void, any Error>?
    private(set) var saveCallCount = 0

    func saveSubscription(_: CKSubscription) async throws {
        saveCallCount += 1
        guard saveCallCount == 1 else { return }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func deleteSubscription(withID _: CKSubscription.ID) async throws {}

    func waitUntilSaveStarts() async {
        while saveCallCount == 0 { await Task.yield() }
    }

    func failFirstSave() {
        continuation?.resume(throwing: RetryableSubscriptionError())
        continuation = nil
    }
}

/// A fresh suite per call, matching `DashboardViewModelSyncTests.swift`'s
/// `isolatedDefaults()` -- `.standard` is shared process-wide and these
/// tests persist `notificationsEnabled`/`syncEnabled`.
private func isolatedDefaults(_ test: String = #function) -> UserDefaults {
    scratchDefaults("subscription-manager", test)!
}

private func tempCache() -> FileLocalCacheStore {
    FileLocalCacheStore(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(
            "gradus-subscription-manager-tests-\(UUID().uuidString)", isDirectory: true
        )
    )
}

private let zoneID = CKRecordZone.ID(zoneName: CloudKitConstants.zoneName, ownerName: CKCurrentUserDefaultName)

@Test func zoneSyncSubscriptionUsesContentAvailableSilentPush() async throws {
    let database = MockSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
    try await manager.subscribeToZoneChanges()

    let subscription = try #require(database.saved.first as? CKRecordZoneSubscription)
    #expect(subscription.subscriptionID == GradusSubscriptionID.zoneSync)
    #expect(subscription.zoneID == zoneID)
    #expect(subscription.notificationInfo?.shouldSendContentAvailable == true)
}

@Test func warningSubscriptionUsesSilentContentAvailablePush() async throws {
    let database = MockSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
    try await manager.subscribeToWarnings()

    let subscription = try #require(database.saved.first as? CKQuerySubscription)
    #expect(subscription.subscriptionID == GradusSubscriptionID.warning)
    #expect(subscription.recordType == CloudKitConstants.recordType)
    #expect(subscription.zoneID == zoneID)
    #expect(subscription.querySubscriptionOptions.contains(.firesOnRecordCreation))
    #expect(subscription.querySubscriptionOptions.contains(.firesOnRecordUpdate))
    #expect(subscription.notificationInfo?.shouldSendContentAvailable == true)
    #expect(subscription.notificationInfo?.alertLocalizationKey == nil)
    #expect(subscription.notificationInfo?.alertLocalizationArgs == nil)
    #expect(subscription.notificationInfo?.shouldBadge == false)
}

@Test func creatingBothSubscriptionsIsIdempotentAcrossRelaunches() async throws {
    // PM-8-style: no "already exists" branching -- calling subscribe again
    // (simulating a second app launch) must not throw or special-case.
    let database = MockSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
    try await manager.subscribeToZoneChanges()
    try await manager.subscribeToZoneChanges()

    #expect(database.saveCallCount == 2)
}

@Test func retryableSubscriptionRegistrationRetriesOnceAndSucceeds() async throws {
    let database = MockSubscriptionDatabase()
    database.saveErrors = [RetryableSubscriptionError()]
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)

    try await manager.subscribeToZoneChanges()

    #expect(database.saveCallCount == 2)
    #expect(database.saved.count == 1)
}

@Test func cancelledSubscriptionAttemptDoesNotRetry() async {
    let database = SuspendedSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
    let attempt = Task { try await manager.subscribeToZoneChanges() }
    await database.waitUntilSaveStarts()
    attempt.cancel()
    await database.failFirstSave()

    await #expect(throws: CancellationError.self) { try await attempt.value }
    #expect(await database.saveCallCount == 1)
}

@MainActor
@Test func stalledZoneSubscriptionReleasesForegroundRecovery() async throws {
    let database = SuspendedSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
    let defaults = isolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    let model = DashboardViewModel(
        cache: tempCache(), fetcher: StaticPublisherFetcher(result: .success([makeStatus("saved")])),
        subscriptionManager: manager, liveLifecycleGate: LiveLifecycleGate(),
        initialAccountStatus: .available, userDefaults: defaults, syncFetchTimeoutSeconds: 0.5
    )
    await model.reconcileLiveLifecycle()
    let firstReceipt = try #require(model.lastSyncedAt)
    #expect(model.liveLifecycleNeedsRetry)
    #expect(!model.isReconcilingLiveLifecycle)

    // A second foreground read must finish before the first save calls back.
    await model.reconcileLiveLifecycle()
    let secondReceipt = try #require(model.lastSyncedAt)
    #expect(secondReceipt > firstReceipt)
    #expect(!model.liveLifecycleNeedsRetry)
    await database.failFirstSave()
    #expect(await database.saveCallCount == 2)
    #expect(model.lastSyncedAt == secondReceipt)
}

@Test func zoneSubscriptionSaveRecordsOnlyFixedDiagnosticFields() async throws {
    let database = MockSubscriptionDatabase()
    let diagnostics = PushDiagnostics(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("gradus-zone-diagnostics-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("push-diagnostics.json")
    )
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID, pushDiagnostics: diagnostics)

    try await manager.subscribeToZoneChanges()

    let receipt = try #require(diagnostics.loadReceipt())
    #expect(receipt.events.map(\.stage) == [.zoneSubscriptionSave])
    #expect(receipt.events.map(\.status) == [.success])
    #expect(receipt.events.allSatisfy { $0.timestamp.hasSuffix("Z") })
}

@Test func zoneSubscriptionFailureDoesNotPersistRawError() async throws {
    let database = MockSubscriptionDatabase()
    database.saveErrors = [RetryableSubscriptionError(), RetryableSubscriptionError()]
    let diagnostics = PushDiagnostics(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("gradus-zone-failure-diagnostics-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("push-diagnostics.json")
    )
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID, pushDiagnostics: diagnostics)

    await #expect(throws: RetryableSubscriptionError.self) {
        try await manager.subscribeToZoneChanges()
    }

    let data = try Data(contentsOf: diagnostics.fileURL)
    let receipt = try JSONDecoder().decode(PushDiagnosticsReceipt.self, from: data)
    #expect(receipt.events.map(\.stage) == [.zoneSubscriptionSave])
    #expect(receipt.events.map(\.status) == [.failure])
    let object = try JSONSerialization.jsonObject(with: data)
    let serializedReceipt = try #require(object as? [String: Any])
    #expect(Set(serializedReceipt.keys) == ["schemaVersion", "events"])
    let serializedEvents = try #require(serializedReceipt["events"] as? [[String: Any]])
    #expect(serializedEvents.allSatisfy { Set($0.keys) == ["stage", "status", "timestamp"] })
    let serialized = try #require(String(data: data, encoding: .utf8))
    #expect(!serialized.contains("RetryableSubscriptionError"))
    #expect(!serialized.contains("provider"))
    #expect(!serialized.contains("account"))
    #expect(!serialized.contains("record"))
}

@Test func unsubscribeFromWarningsRemovesTheSubscriptionByID() async throws {
    let database = MockSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)
    try await manager.unsubscribeFromWarnings()

    #expect(database.deletedSubscriptionIDs == [GradusSubscriptionID.warning])
}

@MainActor
@Test func failedUnsubscribeLeavesNotificationsEnabledTrue() async {
    let database = MockSubscriptionDatabase()
    database.deleteError = MockDeleteError()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)

    let defaults = isolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.notificationsEnabledKey)
    let viewModel = DashboardViewModel(cache: tempCache(), subscriptionManager: manager, userDefaults: defaults)
    #expect(viewModel.notificationsEnabled)

    await viewModel.setNotificationsEnabled(false)

    #expect(viewModel.notificationsEnabled)
    #expect(viewModel.notificationsToggleError != nil)
    #expect(database.deletedSubscriptionIDs.isEmpty)
}

@MainActor
@Test func successfulUnsubscribeFlipsNotificationsEnabledFalse() async {
    let database = MockSubscriptionDatabase()
    let manager = CKSubscriptionManager(database: database, zoneID: zoneID)

    let defaults = isolatedDefaults()
    defaults.set(true, forKey: DashboardViewModel.notificationsEnabledKey)
    let viewModel = DashboardViewModel(cache: tempCache(), subscriptionManager: manager, userDefaults: defaults)

    await viewModel.setNotificationsEnabled(false)

    #expect(!viewModel.notificationsEnabled)
    #expect(viewModel.notificationsToggleError == nil)
    #expect(database.deletedSubscriptionIDs == [GradusSubscriptionID.warning])
}
