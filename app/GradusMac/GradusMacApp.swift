import CloudKit
import GradusKit
import Security
import SwiftUI
import UserNotifications

@main
struct GradusMacApp: App {
    @State private var isMenuBarInserted: Bool
    @NSApplicationDelegateAdaptor(GradusApplicationDelegate.self)
    private var applicationDelegate

    init() {
        _isMenuBarInserted = State(initialValue: !Self.isTestHost() && !Self.uiTestMenuFixtureEnabled)
        // Resolve the required iCloud authority before the publisher, account
        // monitor, or SwiftUI menu can read live-mode state.
        _ = RequiredICloudMigration.migrate(
            defaults: .standard, legacyKey: PublisherViewModel.syncEnabledKey
        )
        // `GradusMacTests` is a hosted unit-test bundle, so every
        // `xcodebuild test` run launches this app for real. A Debug host must
        // never start the live pipeline by default: doing so reads the local
        // snapshot and can mutate
        // CloudKit. A developer debugging the live pipeline must opt in with
        // GRADUS_ENABLE_PIPELINE=1; distribution builds remain live by
        // default. This is deliberately a fail-closed code boundary, not a
        // convention in an Xcode scheme that an ad-hoc test command can miss.
        guard !Self.pipelineDisabled else { return }
        PublishPipeline.shared.start()
    }

    /// True when this launch must not run the live pipeline.
    ///
    /// A test can supply `GRADUS_DISABLE_PIPELINE=1`; that remains useful for
    /// Release-like test artifacts. Debug builds also fail closed unless a
    /// human explicitly sets `GRADUS_ENABLE_PIPELINE=1`. Runtime XCTest
    /// detection alone is insufficient because `App.init()` runs before the
    /// test bundle is injected. `XCTestConfigurationFilePath` remains a
    /// secondary signal for test launches outside the scheme.
    static var pipelineDisabled: Bool {
        pipelineDisabled(environment: ProcessInfo.processInfo.environment)
    }

    static func pipelineDisabled(environment: [String: String]) -> Bool {
        if environment["GRADUS_DISABLE_PIPELINE"] == "1" || environment["XCTestConfigurationFilePath"] != nil {
            return true
        }

        #if DEBUG
            return environment["GRADUS_ENABLE_PIPELINE"] != "1"
        #else
            return false
        #endif
    }

    /// Hosted unit tests launch this application binary. They must not create
    /// a status item: the test host has its pipeline disabled and can outlive
    /// `xcodebuild`, leaving the user a real-looking but permanently empty
    /// Gradus menu instead of the signed app's live one.
    static func isTestHost(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
    }

    /// Debug-only launch seam for GradusMacUITests. The production path is
    /// still the MenuBarExtra below; this only supplies a deterministic
    /// window because XCUITest cannot click an LSUIElement status item.
    static var uiTestMenuFixtureEnabled: Bool {
        #if DEBUG
            CommandLine.arguments.contains("--ui-test-menu-fixture")
                || ProcessInfo.processInfo.environment["GRADUS_UI_TEST_MENU_FIXTURE"] == "1"
        #else
            false
        #endif
    }

    var body: some Scene {
        MenuBarExtra(isInserted: $isMenuBarInserted) {
            MenuBarContentRoot(viewModel: PublishPipeline.shared.viewModel)
        } label: {
            MenuBarBucketLabel(viewModel: PublishPipeline.shared.viewModel)
        }
        .menuBarExtraStyle(.window)

        // REQUIRED, not cosmetic. `MenuBarExtra` defaults to `.menu`, which
        // does not render SwiftUI: it translates the content into `NSMenu`
        // items, flattening every stack into one item per `Text`, dropping
        // custom shapes, and replacing colors with menu text styling. The
        // dropdown shipped that way until 2026-08-05, so `MenuContentView`'s
        // usage bars and four-tier ramp had never been drawn once -- the
        // giveaway in a screenshot was the old sync toggle rendering as an
        // NSMenu checkmark rather than a switch. The snapshot gate could not catch
        // it: `ProviderListViewSnapshotTests` renders the subview through
        // `ImageRenderer`, where SwiftUI draws normally, so the baselines were
        // correct and green against a path the user never saw.

        // No `Settings` scene here on purpose. Declaring one is the idiomatic
        // way to get a preferences window, and on macOS 26.5.2 nothing opens
        // it: `showSettingsWindow:` returns true and does nothing, the pre-13
        // `showPreferencesWindow:` no longer resolves at all, and neither
        // changes when the app is promoted out of `.accessory` first. The
        // window is built directly instead -- see `SettingsWindow`, which
        // carries the measurements. A declared-but-unreachable scene would
        // read as working code.
    }
}

/// Owns the Mac remote-notification seam. The same delegate also retains the
/// DEBUG-only UI-test window behavior; production stays fail-closed whenever
/// the pipeline is disabled.
@MainActor
final class GradusApplicationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        // Without a delegate macOS drops a banner posted while Gradus is
        // frontmost (Settings or the menu open), and the episode is already
        // recorded as alerted, so it would never show.
        UNUserNotificationCenter.current().delegate = self
        #if DEBUG
            if GradusMacApp.uiTestMenuFixtureEnabled {
                MenuUITestFixtureWindow.show()
            }
        #endif
        guard !GradusMacApp.pipelineDisabled else { return }
        NSApplication.shared.registerForRemoteNotifications()
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func application(_: NSApplication, didReceiveRemoteNotification _: [String: Any]) {
        guard !GradusMacApp.pipelineDisabled else { return }
        Task { await PublishPipeline.shared.refreshPresence() }
    }

    #if DEBUG
        func applicationWillFinishLaunching(_: Notification) {
            guard GradusMacApp.uiTestMenuFixtureEnabled else { return }
            NSApplication.shared.setActivationPolicy(.regular)
        }
    #endif
}

/// Holds the long-lived publish pipeline (snapshot watcher → CloudKit
/// publisher) for the app's process lifetime. A `MenuBarExtra` app has no
/// mounted root view, so it lives as a singleton started from `init()`.
@MainActor
final class PublishPipeline {
    private struct ProducerMetadata {
        let buildNumber: String
        let sourceRevision: String
        let projectSha256: String
    }

    static let shared = PublishPipeline()

    var coordinator: PublishCoordinator?
    private var observationPipeline: ResetObservationPipeline?
    var accountMonitor: AccountStatusMonitor?
    private var presenceDirectory: DevicePresenceDirectoryStore?
    private var localStarted = false
    private var publisherStarted = false

    /// Local display state + required-iCloud status -- the menu content view's
    /// single source of truth.
    var viewModel: PublisherViewModel

    init(
        viewModel: PublisherViewModel? = nil,
        accountMonitor: AccountStatusMonitor? = nil,
        coordinator: PublishCoordinator? = nil
    ) {
        self.viewModel = viewModel ?? PublisherViewModel(
            legacyMigrator: LegacyRuntimeMigratorFactory.make(),
            warningNotificationScheduler: LocalWarningNotificationScheduler()
        )
        self.coordinator = coordinator
        self.accountMonitor = accountMonitor
    }

    /// The one canonical installed-mode snapshot, shared with the refresh
    /// agent (`AgentPaths.installed`), the frozen runtime, and `--json`
    /// (`gradus.paths.installed_runtime_paths`). Deliberately no fallback to
    /// the legacy `Gradus/snapshot-v2.json` mirror: that file is kept only so a
    /// rollback to the old launchd job has somewhere to write, and silently
    /// reading it would let a stale legacy snapshot masquerade as a fresh one
    /// while the agent is failing. An empty Installed directory is the honest
    /// answer, and the setup/health UI is what explains it.
    /// `nonisolated` so the one construction site stays the one construction
    /// site: the background-agent UI needs the same directory, and the only
    /// alternative to reading it from here is a second `NSHomeDirectory()`.
    nonisolated static let defaultSnapshotPath = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/Gradus/Installed/snapshot-v2.json")

    /// The refresh agent's credential-free status file, which it writes beside
    /// the snapshot it produces (`AgentPaths.installed`).
    nonisolated static func agentStatusPath(for snapshotPath: URL) -> URL {
        snapshotPath
            .deletingLastPathComponent()
            .appendingPathComponent("agent-status.json")
    }

    static func publishEvidencePath(for snapshotPath: URL) -> URL {
        snapshotPath
            .deletingLastPathComponent()
            .appendingPathComponent("publish-evidence.json")
    }

    private static func signedCloudKitEnvironment() -> String {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task,
                  "com.apple.developer.icloud-container-environment" as CFString,
                  nil
              ) as? String,
              !value.isEmpty
        else {
            // The Debug entitlement omits this key, so CloudKit uses Development.
            return "Development"
        }
        return value
    }

    private static func producerProvenance() -> (sourceRevision: String, projectSha256: String)? {
        guard let sourceRevision = Bundle.main.infoDictionary?["GRADUS_SOURCE_REVISION"] as? String,
              !sourceRevision.isEmpty,
              !sourceRevision.contains("$("),
              let projectSha256 = Bundle.main.infoDictionary?["GRADUS_PROJECT_SHA256"] as? String,
              projectSha256.range(of: "^[0-9a-fA-F]{64}$", options: .regularExpression) != nil
        else {
            return nil
        }
        return (sourceRevision, projectSha256.lowercased())
    }

    /// `snapshotPath` is the publisher's single injected dependency onto the
    /// filesystem (INV-7). Optional rather than defaulting to the
    /// MainActor-isolated `defaultSnapshotPath`: a default-argument expression
    /// is evaluated nonisolated, which Swift 6 rejects for that static property.
    func start(snapshotPath: URL? = nil) {
        let snapshotPath = snapshotPath ?? Self.defaultSnapshotPath
        if !localStarted {
            localStarted = true
            startLocalObservation(snapshotPath: snapshotPath)
        }
        guard !publisherStarted, viewModel.requiredICloudMode.allowsLiveWork else { return }
        publisherStarted = true

        if coordinator == nil {
            guard let producer = Self.producerMetadata() else { return }
            let container = CKContainer(identifier: CloudKitConstants.containerIdentifier)
            let zoneID = CKRecordZone.ID(zoneName: CloudKitConstants.zoneName, ownerName: CKCurrentUserDefaultName)
            let database = CKDatabaseAdapter(database: container.privateCloudDatabase)
            let presenceClient = CKDevicePresenceClient(database: container.privateCloudDatabase, zoneID: zoneID)
            let coordinator = PublishCoordinator(
                database: database,
                zoneID: zoneID,
                evidencePath: Self.publishEvidencePath(for: snapshotPath),
                producerBuildNumber: producer.buildNumber,
                cloudKitEnvironment: Self.signedCloudKitEnvironment(),
                producerSourceRevision: producer.sourceRevision,
                producerProjectSha256: producer.projectSha256
            )
            self.coordinator = coordinator
            let presenceDirectory = DevicePresenceDirectoryStore(client: presenceClient)
            self.presenceDirectory = presenceDirectory
            Task { [weak self] in
                _ = await presenceDirectory.start()
                await self?.refreshPresence()
            }
        }

        let resolvedAccountMonitor = accountMonitor ?? makeAccountMonitor()
        accountMonitor = resolvedAccountMonitor
        Task { [weak self] in
            await resolvedAccountMonitor.start()
            self?.observationPipeline?.publishCurrentIfCommitted()
        }
    }

    private func startLocalObservation(snapshotPath: URL) {
        let pipeline = ResetObservationPipeline(
            snapshotURL: snapshotPath,
            mode: .installed,
            onDisplay: { [weak self] payload in self?.viewModel.apply(payload) },
            onEvaluation: { [weak self] evaluation in self?.applyResetEvaluation(evaluation) },
            onCommit: { [weak self] payload, banked in
                Task { @MainActor [weak self] in
                    await self?.publish(payload, bankedObservation: banked)
                }
            },
            onProgress: { [weak self] progress in
                self?.viewModel.updateResetObservationProgress(progress)
            },
            onStatusChange: { [weak self] in self?.viewModel.refreshBackgroundAgentState() }
        )
        observationPipeline = pipeline
        pipeline.start()
        Task {
            await viewModel.prepareWarningAlerts()
            await viewModel.refreshResetNotificationAuthorization()
        }
    }

    func refreshPresence() async {
        guard let presenceDirectory else { return }
        _ = await presenceDirectory.refresh()
        let devices = await presenceDirectory.devices
        let unavailable = await presenceDirectory.lastReadFailed
        viewModel.updateConnectedDevices(devices, unavailable: unavailable)
    }

    private static func producerMetadata() -> ProducerMetadata? {
        guard let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String else {
            GradusLog.app.error("could not resolve signed producer metadata; publishing disabled")
            return nil
        }
        guard let provenance = producerProvenance() else {
            GradusLog.app.error("could not resolve signed source/project provenance; publishing disabled")
            return nil
        }
        return ProducerMetadata(
            buildNumber: buildNumber,
            sourceRevision: provenance.sourceRevision,
            projectSha256: provenance.projectSha256
        )
    }

    private func makeAccountMonitor() -> AccountStatusMonitor {
        // CV-6: gate publishing on account status rather than let a
        // signed-out/restricted account surface as an opaque CloudKit error
        // on every upsert.
        let accountSource = ContainerAccountStatusSource(containerIdentifier: CloudKitConstants.containerIdentifier)
        return AccountStatusMonitor(source: accountSource) { _ in }
    }

    private func applyResetEvaluation(_ evaluation: ResetEvaluation) {
        switch evaluation.bankedStatus {
        case let .current(count, _):
            viewModel.updateBankedCreditObservation(count: count)
        case let .unavailable(lastObservedCount, _):
            viewModel.updateBankedCreditObservation(count: nil, lastObservedCount: lastObservedCount)
        }
        for alert in evaluation.alerts {
            let event = switch alert {
            case let .bankedGrant(increase, currentCount):
                ResetNotificationEvent(
                    kind: .grant, providerName: "Codex", increase: increase, currentCount: currentCount
                )
            case let .usageRefill(providerName, windowID):
                ResetNotificationEvent(
                    kind: .refill, providerName: providerName, windowLabel: windowID
                )
            }
            Task { await viewModel.scheduleResetAlert(event) }
        }
    }

    func publish(_ payload: SnapshotPayload, bankedObservation: BankedObservation? = nil) async {
        guard viewModel.requiredICloudMode.allowsLiveWork,
              viewModel.syncEnabled,
              let accountMonitor
        else { return }
        var status = await accountMonitor.lastKnownStatus
        if AccountStatusMonitor.publishingState(for: status) != .ready {
            await accountMonitor.refresh()
            status = await accountMonitor.lastKnownStatus
        }
        guard AccountStatusMonitor.publishingState(for: status) == .ready else {
            viewModel.cloudSyncDidPause()
            return
        }
        guard let coordinator, let operationID = viewModel.cloudSyncDidStart() else { return }
        do {
            let publishedAt = Date()
            let syncSource = LocalSyncSource.current
            await coordinator.purgeRetiredProviders()
            let statuses = try payload.providers.map {
                try makeProviderStatus(
                    from: $0,
                    snapshotUpdatedAt: payload.updatedAt,
                    publishedAt: publishedAt,
                    syncSource: syncSource,
                    bankedObservation: bankedObservation
                )
            }
            try await coordinator.upsert(statuses)
            viewModel.cloudSyncDidSucceed(operationID: operationID)
        } catch {
            GradusLog.publish.warning(
                "cloud sync failed (operation \(operationID), error \(PublishCoordinator.describe(error)))"
            )
            viewModel.cloudSyncDidFail(operationID: operationID)
        }
    }
}
