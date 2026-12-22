import BackgroundTasks
import CloudKit
import Foundation
import GradusKit
import os

struct InertNotificationAuthorizationSource: NotificationAuthorizationSource {
    func currentAuthorization() async -> NotificationAuthorization { .notDetermined }
}

struct BoundedAccountStatusSource: AccountStatusSource {
    let source: AccountStatusSource
    let timeoutSeconds: TimeInterval

    init(
        source: AccountStatusSource,
        timeoutSeconds: TimeInterval = SyncDeadline.accountStatusSeconds
    ) {
        self.source = source
        self.timeoutSeconds = timeoutSeconds
    }

    func currentAccountStatus() async throws -> CKAccountStatus {
        try await SyncDeadline.withTimeout(seconds: timeoutSeconds) {
            try await source.currentAccountStatus()
        }
    }
}

/// Static configuration and environment helpers: CloudKit dependency wiring,
/// on-disk cache locations, UI-test/sample-data seeding, and the launch-mode
/// predicates the scene and lifecycle methods gate on.
extension GradusiOSApp {
    /// Both independent lifecycle paths write to this one private receipt.
    static let pushDiagnostics: any PushDiagnosticsRecording = PushDiagnostics(directory: cacheDirectory())
    static let syncWakeHistory: any SyncWakeRecording = SyncWakeHistory(directory: cacheDirectory())

    static func makeCloudKitDependencies() -> CloudKitDependencies {
        guard CloudKitRuntimeConfiguration.currentValue, !isXcodeGenTesting else { return .offline }

        let container = CKContainer(identifier: CloudKitConstants.containerIdentifier)
        let zoneID = CKRecordZone.ID(zoneName: CloudKitConstants.zoneName, ownerName: CKCurrentUserDefaultName)
        let database = container.privateCloudDatabase
        let fetcher = CKCloudFetcher(database: database, zoneID: zoneID)
        let zoneChangesFetcher = CKZoneChangesFetcher(
            database: database, zoneID: zoneID, cancellationEnabled: true
        )
        let accountSource = ContainerAccountStatusSource(containerIdentifier: CloudKitConstants.containerIdentifier)
        let subscriptionManager = CKSubscriptionManager(
            database: CKSubscriptionDatabaseAdapter(database: database), zoneID: zoneID,
            pushDiagnostics: pushDiagnostics
        )
        let presenceClient = CKDevicePresenceClient(database: database, zoneID: zoneID)
        return CloudKitDependencies(
            fetcher: fetcher, accountSource: accountSource, zoneChangesFetcher: zoneChangesFetcher,
            subscriptionManager: subscriptionManager, presenceClient: presenceClient
        )
    }

    static func cacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Gradus", isDirectory: true)
    }

    static func sampleCacheDirectory() -> URL {
        SampleDataMode.storageDirectory(baseDirectory: cacheDirectory())
    }

    static func makeNotificationAuthorizationSource(
        fixture: GradusUITestFixture?,
        isInert: Bool
    ) -> NotificationAuthorizationSource {
        if let fixture { return GradusUITestAuthSource(authorization: fixture.notificationAuthorization) }
        return isInert ? InertNotificationAuthorizationSource() : SystemNotificationAuthorizationSource()
    }

    static func shouldCreateWidgetPublisher(
        isUITesting: Bool,
        sampleDataModeEnabled: Bool
    ) -> Bool {
        !isUITesting && !sampleDataModeEnabled
    }

    @MainActor
    static func makeWidgetSnapshotPublisher(
        isUITesting: Bool,
        sampleDataModeEnabled: Bool
    ) -> WidgetSnapshotPublisher? {
        guard shouldCreateWidgetPublisher(
            isUITesting: isUITesting,
            sampleDataModeEnabled: sampleDataModeEnabled
        ) else { return nil }
        return WidgetSnapshotPublisher.live()
    }

    /// T3.5's XCUITest asserts the dashboard renders from a seeded offline
    /// cache without needing a live CloudKit round-trip in CI. The XCUITest
    /// passes fixture JSON via `launchEnvironment`; this writes it straight
    /// into the on-disk cache before the view model's `init` reads it, so
    /// the very first frame already shows seeded data.
    static func seedCacheForUITestsIfRequested(into cache: FileLocalCacheStore) {
        guard let seedJSON = ProcessInfo.processInfo.environment["GRADUS_UITEST_SEED_JSON"],
              let data = seedJSON.data(using: .utf8),
              let seeded = try? JSONDecoder().decode([ProviderStatus].self, from: data)
        else { return }
        try? cache.saveCachedStatuses(seeded, syncedAt: Date())
    }

    /// Legacy launch-argument seeding remains available for Debug screenshot
    /// launches. The shipped user path uses `SampleDataSession` instead.
    static func seedSampleDataIfRequested(
        into cache: FileLocalCacheStore,
        arguments: [String] = CommandLine.arguments,
        isDebugBuild: Bool = Self.isDebugBuild,
        bundle: Bundle = .main
    ) -> Bool {
        guard SampleDataMode.isEnabled(arguments: arguments, isDebugBuild: isDebugBuild),
              let providers = try? SampleDataMode.bundledProviders(bundle: bundle),
              (try? cache.saveCachedStatuses(providers, syncedAt: SampleDataMode.fixedNow)) != nil else { return false }
        return true
    }

    static func shouldRunLiveLifecycle(
        isUITesting: Bool,
        sampleDataModeEnabled: Bool,
        syncEnabled: Bool = true
    ) -> Bool {
        !isUITesting && !sampleDataModeEnabled && syncEnabled
    }

    static var canRegisterBackgroundRefreshHandler: Bool {
        #if targetEnvironment(simulator)
            false
        #else
            shouldUseProductionBackgroundRefresh(
                isSimulator: false,
                environment: ProcessInfo.processInfo.environment,
                hasFixture: GradusUITestFixture.current != nil,
                bundleIdentifier: Bundle.main.bundleIdentifier
            )
        #endif
    }

    static func shouldUseProductionBackgroundRefresh(
        isSimulator: Bool,
        environment: [String: String],
        hasFixture: Bool,
        bundleIdentifier: String?
    ) -> Bool {
        let hasUITestMarker = environment["GRADUS_UITEST_SEED_JSON"] != nil
            || environment[GradusUITestFixture.environmentKey] != nil
        return shouldRegisterBackgroundRefreshHandler(
            isSimulator: isSimulator,
            isTesting: hasFixture || hasUITestMarker || isXcodeGenTesting(environment: environment),
            bundleIdentifier: bundleIdentifier
        )
    }

    static func shouldRegisterBackgroundRefreshHandler(
        isSimulator: Bool,
        isTesting: Bool,
        bundleIdentifier: String?
    ) -> Bool {
        !isSimulator && !isTesting && bundleIdentifier == "com.zerodelta.gradus.ios"
    }

    @MainActor
    static func makeBackgroundRefreshCoordinator(
        delegate: AppDelegate,
        viewModel: DashboardViewModel
    ) -> BackgroundRefreshCoordinator {
        let canUseSystemScheduler = canRegisterBackgroundRefreshHandler
        let scheduler: any BackgroundRefreshScheduling = canUseSystemScheduler
            ? SystemBackgroundRefreshScheduler() : InertBackgroundRefreshScheduler()
        let register: BackgroundRefreshCoordinator.Register? = canUseSystemScheduler
            ? { handler in
                BGTaskScheduler.shared.register(
                    forTaskWithIdentifier: SystemBackgroundRefreshScheduler.identifier,
                    using: nil, launchHandler: { task in
                        guard let appRefreshTask = task as? BGAppRefreshTask else {
                            task.setTaskCompleted(success: false)
                            return
                        }
                        handler(UIKitBackgroundRefreshTaskControl(appRefreshTask))
                    }
                )
            } : nil
        let syncCrashGuard = viewModel.syncCrashGuard
        return BackgroundRefreshCoordinator(
            scheduler: scheduler, recording: viewModel.syncWakeRecording,
            isEligible: { [weak delegate, weak viewModel] in
                guard let delegate, let viewModel else { return false }
                return !delegate.liveActivitySuppressed
                    && viewModel.requiredICloudMode.allowsLiveWork
                    && viewModel.syncEnabled
            },
            read: { [weak viewModel] in
                guard let viewModel else { return .cancelled }
                return await viewModel.handleScheduledBackgroundRefresh()
            },
            register: register,
            onExpiration: {
                syncCrashGuard?.clearMarkForBackgroundExpiration()
            }
        )
    }

    static var isDebugBuild: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }

    /// Clears the live cache only after three consecutive processes started a
    /// sync and never finished it. Sample mode and UI fixtures never clear.
    @discardableResult
    static func recoverCacheFromSyncCrashLoopIfNeeded(
        syncCrashGuard: SyncCrashGuard,
        cache: FileLocalCacheStore,
        sampleMode: Bool,
        isUITesting: Bool
    ) -> Bool {
        guard !sampleMode, !isUITesting,
              syncCrashGuard.interruptedCount >= SyncCrashGuard.interruptedLaunchThreshold
        else { return false }
        do {
            try cache.clear()
        } catch {
            return false
        }
        syncCrashGuard.resetCount()
        DashboardViewModel.syncLogger.error("Cleared cached sync state after 3 interrupted syncs")
        return true
    }

    /// True whenever a UITest has seeded the offline cache (see above). Also
    /// gates `accountMonitor.start()`/`sync()`/subscription creation off of a
    /// real, live CloudKit round-trip: on the shared dev simulator, the
    /// signed-in Apple ID genuinely needs periodic re-verification, so a real
    /// `CKContainer.accountStatus()` call (inside `AccountStatusMonitor.start()`)
    /// surfaces a full-screen, OS-level "Apple Account Verification" dialog
    /// that's unrelated to app correctness and can recur mid-test (observed:
    /// it reappeared after being dismissed once). This is a genuine,
    /// independent OS-level nag on the shared simulator's real signed-in
    /// Apple ID -- confirmed to resurface roughly every 5s on its own,
    /// unrelated to any particular view lifecycle event (an earlier
    /// hypothesis blaming `NavigationSplitView` collapse transitions
    /// rerunning `.task` was investigated and ruled out: the dialog kept
    /// recurring even with CloudKit calls gated off entirely). Fixture data
    /// from `GRADUS_UITEST_SEED_JSON` already renders the dashboard fully
    /// from the on-disk cache with no CloudKit involvement at all, so
    /// skipping these calls under UI tests removes a source of flakiness
    /// without weakening what's under test.
    static var isUITesting: Bool {
        isXcodeGenTesting
            || ProcessInfo.processInfo.environment["GRADUS_UITEST_SEED_JSON"] != nil
            || GradusUITestFixture.current != nil
    }

    static var isXcodeGenTesting: Bool {
        isXcodeGenTesting(environment: ProcessInfo.processInfo.environment)
    }

    static func isXcodeGenTesting(environment: [String: String]) -> Bool {
        environment["GRADUS_XCODEGEN_TESTING"] == "1"
    }
}
