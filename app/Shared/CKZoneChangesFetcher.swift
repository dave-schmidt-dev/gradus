import CloudKit
import Foundation
import GradusKit

/// Real `ZoneChangesFetcher` conformance backed by
/// `CKFetchRecordZoneChangesOperation` against `GradusZone` (T4.1/CR-4).
/// Lives in `Shared` because both platforms read `GradusZone` through it:
/// iOS for delta sync, and the Mac for the presence directory (see
/// `CKDevicePresenceClient.fetchAll`, which uses a nil-token fetch here rather
/// than a `CKQuery` that the deployed schema cannot serve). The
/// `CKServerChangeToken`<->`Data` bridging uses the exact `NSKeyedArchiver`/
/// `NSKeyedUnarchiver` pattern Apple documents on `CKServerChangeToken`
/// itself -- confirmed by reading the real SDK header, not guessed -- since
/// the token has no public initializer and can't be round-tripped any other
/// way.
public struct CKZoneChangesFetcher: ZoneChangesFetcher {
    private let zoneID: CKRecordZone.ID
    private let submit: @Sendable (CKFetchRecordZoneChangesOperation) -> Void
    private let cancellationEnabled: Bool

    public init(
        database: CKDatabase,
        zoneID: CKRecordZone.ID,
        cancellationEnabled: Bool = false
    ) {
        self.zoneID = zoneID
        submit = { database.add($0) }
        self.cancellationEnabled = cancellationEnabled
    }

    init(
        zoneID: CKRecordZone.ID,
        cancellationEnabled: Bool = false,
        submit: @escaping @Sendable (CKFetchRecordZoneChangesOperation) -> Void
    ) {
        self.zoneID = zoneID
        self.submit = submit
        self.cancellationEnabled = cancellationEnabled
    }

    /// Dashboard reads must run promptly instead of waiting for discretionary networking.
    static func makeOperation(
        zoneID: CKRecordZone.ID, previousToken: CKServerChangeToken?
    ) -> CKFetchRecordZoneChangesOperation {
        let config = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
        config.previousServerChangeToken = previousToken
        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zoneID], configurationsByRecordZoneID: [zoneID: config]
        )
        operation.fetchAllChanges = true
        operation.configuration.qualityOfService = .userInitiated
        operation.configuration.timeoutIntervalForRequest = 30
        operation.configuration.timeoutIntervalForResource = 60
        return operation
    }

    // The CloudKit operation's callbacks and typed routing must stay together.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    public func fetchZoneChanges(sinceToken token: Data?) async -> ZoneChangesOutcome {
        let previousToken = token.flatMap(Self.decodeToken)
        let completion = CKZoneFetchCompletion()

        let waitForResult: () async -> ZoneChangesOutcome = {
            await withCheckedContinuation { continuation in
                let operation = Self.makeOperation(zoneID: zoneID, previousToken: previousToken)

                operation.recordWasChangedBlock = { _, result in
                    guard case let .success(record) = result else { return }
                    if record.recordType == CloudKitConstants.recordType {
                        if let status = try? ProviderStatus(record: record) {
                            completion.append(status)
                        }
                    } else if record.recordType == CloudKitConstants.devicePresenceRecordType,
                              let presence = try? DevicePresence(record: record) {
                        completion.append(presence)
                    }
                }
                operation.recordWithIDWasDeletedBlock = { recordID, recordType in
                    guard let route = DevicePresenceDeletionRouter.route(
                        recordName: recordID.recordName, recordType: recordType
                    ) else { return }
                    switch route {
                    case let .presence(installationID):
                        completion.deletePresence(installationID)
                    case let .provider(providerName):
                        completion.deleteProvider(providerName)
                    }
                }

                operation.recordZoneFetchResultBlock = { _, result in
                    switch result {
                    case let .success((serverChangeToken, _, _)):
                        // `serverChangeToken` is non-optional on success --
                        // confirmed empirically (an initial `.flatMap` guess
                        // assuming it was optional crashed the type-checker's
                        // diagnostic engine rather than reporting cleanly;
                        // isolated via a standalone `swiftc -typecheck` probe).
                        let newToken = Self.encodeToken(serverChangeToken)
                        completion.setNewToken(newToken)
                    case let .failure(error):
                        completion.setZoneFailure(Self.classify(error))
                    }
                }

                operation.fetchRecordZoneChangesResultBlock = { result in
                    switch result {
                    case .success:
                        completion.finish()
                    case let .failure(error):
                        completion.finish(with: Self.classify(error))
                    }
                }

                guard completion.install(continuation, operation: operation) else { return }
                submit(operation)
            }
        }
        if cancellationEnabled {
            return await withTaskCancellationHandler {
                await waitForResult()
            } onCancel: {
                completion.cancel()
            }
        }
        return await waitForResult()
    }

    private static func classify(_ error: Error) -> ZoneChangesOutcome {
        guard let ckError = error as? CKError else { return .failure }
        switch ckError.code {
        case .changeTokenExpired: return .changeTokenExpired
        case .zoneNotFound: return .zoneNotFound
        case .userDeletedZone: return .zoneDeleted
        default: return .failure
        }
    }

    private static func decodeToken(_ data: Data) -> CKServerChangeToken? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        let token = coder.decodeObject(of: CKServerChangeToken.self, forKey: Self.tokenCoderKey)
        coder.finishDecoding()
        return token
    }

    private static func encodeToken(_ token: CKServerChangeToken) -> Data? {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        coder.encode(token, forKey: Self.tokenCoderKey)
        coder.finishEncoding()
        return coder.encodedData
    }

    private static let tokenCoderKey = "token"
}

final class CKZoneFetchCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ZoneChangesOutcome, Never>?
    private var operation: CKFetchRecordZoneChangesOperation?
    private var finished = false
    private var changed: [ProviderStatus] = []
    private var deletedProviderNames: [String] = []
    private var changedPresence: [DevicePresence] = []
    private var deletedPresenceInstallationIDs: [String] = []
    private var newToken: Data?
    private var zoneSucceeded = false
    private var zoneFailure: ZoneChangesOutcome?

    func install(
        _ continuation: CheckedContinuation<ZoneChangesOutcome, Never>,
        operation: CKFetchRecordZoneChangesOperation
    ) -> Bool {
        lock.lock()
        guard !finished else {
            lock.unlock()
            continuation.resume(returning: .failure)
            return false
        }
        self.continuation = continuation
        self.operation = operation
        lock.unlock()
        return true
    }

    func append(_ status: ProviderStatus) {
        lock.lock()
        if !finished { changed.append(status) }
        lock.unlock()
    }

    func append(_ presence: DevicePresence) {
        lock.lock()
        if !finished { changedPresence.append(presence) }
        lock.unlock()
    }

    func deleteProvider(_ name: String) {
        lock.lock()
        if !finished { deletedProviderNames.append(name) }
        lock.unlock()
    }

    func deletePresence(_ installationID: String) {
        lock.lock()
        if !finished { deletedPresenceInstallationIDs.append(installationID) }
        lock.unlock()
    }

    func setNewToken(_ token: Data?) {
        lock.lock()
        if !finished {
            newToken = token
            zoneSucceeded = true
        }
        lock.unlock()
    }

    func setZoneFailure(_ outcome: ZoneChangesOutcome) {
        lock.lock()
        if !finished { zoneFailure = outcome }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let outcome = completedZoneOutcome
        let savedContinuation = continuation
        continuation = nil
        operation = nil
        lock.unlock()
        savedContinuation?.resume(returning: outcome)
    }

    func finish(with outcome: ZoneChangesOutcome) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let outcome = zoneSucceeded ? completedZoneOutcome : (zoneFailure ?? outcome)
        let savedContinuation = continuation
        continuation = nil
        operation = nil
        lock.unlock()
        savedContinuation?.resume(returning: outcome)
    }

    private var completedZoneOutcome: ZoneChangesOutcome {
        guard zoneSucceeded else { return zoneFailure ?? .failure }
        return .successWithPresence(
            changed: changed.uniquedByProviderName(),
            deletedProviderNames: deletedProviderNames,
            changedPresence: changedPresence,
            deletedPresenceInstallationIDs: deletedPresenceInstallationIDs,
            newToken: newToken
        )
    }

    func cancel() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let operationToCancel = operation
        operation = nil
        let savedContinuation = continuation
        continuation = nil
        lock.unlock()
        operationToCancel?.cancel()
        savedContinuation?.resume(returning: .failure)
    }
}
