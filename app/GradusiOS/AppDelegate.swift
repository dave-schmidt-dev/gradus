import Foundation
import UIKit
import UserNotifications

/// The only lifecycle boundaries recorded for silent-push diagnosis. Values
/// are intentionally fixed so the receipt cannot accidentally acquire data
/// from an APNs token, notification payload, or CloudKit error.
public enum PushDiagnosticStage: String, Codable, Sendable {
    case apnsRegistration
    case zoneSubscriptionSave
    case remoteNotificationEntry
    case remoteNotificationCompletion
}

/// Fixed outcome values paired with `PushDiagnosticStage` in the receipt.
public enum PushDiagnosticStatus: String, Codable, Sendable {
    case success
    case failure
    case received
    case newData
}

/// Test seam shared by the UIKit delegate and the CloudKit subscription path.
public protocol PushDiagnosticsRecording: Sendable {
    func record(stage: PushDiagnosticStage, status: PushDiagnosticStatus)
}

public struct PushDiagnosticEvent: Codable, Equatable, Sendable {
    public let stage: PushDiagnosticStage
    public let status: PushDiagnosticStatus
    public let timestamp: String
}

public struct PushDiagnosticsReceipt: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let events: [PushDiagnosticEvent]
}

/// Private, bounded, best-effort receipt for observing silent-push lifecycle
/// boundaries on a device. The file contains only schema version, fixed enums,
/// and UTC timestamps; callers never pass payloads, tokens, or errors here.
public final class PushDiagnostics: PushDiagnosticsRecording, @unchecked Sendable {
    public static let schemaVersion = 1
    private static let maximumEvents = 32

    public let fileURL: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    public init(
        directory: URL,
        filename: String = "push-diagnostics.json",
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        fileURL = directory.appendingPathComponent(filename)
        self.now = now
    }

    public init(
        fileURL: URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.now = now
    }

    public func record(stage: PushDiagnosticStage, status: PushDiagnosticStatus) {
        lock.lock()
        defer { lock.unlock() }

        var events = loadReceiptLocked()?.events ?? []
        events.append(
            PushDiagnosticEvent(
                stage: stage,
                status: status,
                timestamp: Self.utcTimestamp(now())
            )
        )
        if events.count > Self.maximumEvents {
            events.removeFirst(events.count - Self.maximumEvents)
        }

        let receipt = PushDiagnosticsReceipt(schemaVersion: Self.schemaVersion, events: events)
        guard let data = try? JSONEncoder().encode(receipt) else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Diagnostics must never alter the notification or subscription path.
        }
    }

    public func loadReceipt() -> PushDiagnosticsReceipt? {
        lock.lock()
        defer { lock.unlock() }
        return loadReceiptLocked()
    }

    private func loadReceiptLocked() -> PushDiagnosticsReceipt? {
        guard let data = try? Data(contentsOf: fileURL),
              let receipt = try? JSONDecoder().decode(PushDiagnosticsReceipt.self, from: data),
              receipt.schemaVersion == Self.schemaVersion
        else { return nil }
        return receipt
    }

    private static func utcTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

public struct NoopPushDiagnostics: PushDiagnosticsRecording {
    public init() {}

    public func record(stage _: PushDiagnosticStage, status _: PushDiagnosticStatus) {}
}

/// Bridges UIKit's remote-notification delegate callbacks into the SwiftUI
/// app via `@UIApplicationDelegateAdaptor`.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Set while the local sample flow is active; blocks remote pushes.
    var liveActivitySuppressed = CommandLine.arguments.contains(SampleDataMode.launchArgument)
    var onRemoteNotification: (@MainActor () async -> BackgroundSyncOutcome)?
    var onRemoteRegistrationFailure: (() -> Void)?
    var backgroundRefreshCoordinator: BackgroundRefreshCoordinator?
    var syncWakeRecording: any SyncWakeRecording = NoopSyncWakeRecording()

    /// Fires once the first-launch permission prompt has been answered,
    /// whichever way it went. The app's `.task` reads the authorization state
    /// concurrently with the prompt, so without this a denial stays invisible.
    var onAuthorizationResolved: (() -> Void)?

    /// The alert choice is deliberately separate from APNs registration; a
    /// prompt only starts after the Warning alerts control is enabled.
    private(set) var warningAlertAuthorization: NotificationAuthorization = .off

    private let clearBadge: (UIApplication) -> Void
    private let liveModeEnabled: () -> Bool
    private let registerForRemoteNotifications: @MainActor (UIApplication) -> Void
    private let pushDiagnostics: any PushDiagnosticsRecording
    private let pushWorkBudgetSeconds: TimeInterval
    private let now: () -> Date
    private let launchingInBackground: @MainActor (UIApplication) -> Bool

    /// Injected so the launch path can be exercised in a unit test without a
    /// real prompt (which no test can answer) or a real registration attempt.
    private let requestNotificationAuthorization: (UIApplication, @escaping (Bool) -> Void) -> Void
    private var liveLifecycleStarted = false
    private var warningAlertIntentGeneration: UInt64 = 0
    private var warningAlertsEnabled = false
    private(set) var remoteRegistrationPendingSince: Date?
    private var remoteRegistrationSource: SyncWakeSource = .launch
    private var remoteRegistrationSucceeded = false
    private var deferredBadgeClearPending = false

    private static let systemNotificationAuthorizationRequest:
        (UIApplication, @escaping (Bool) -> Void) -> Void = { _, resolved in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
                DispatchQueue.main.async {
                    UNUserNotificationCenter.current().getNotificationSettings { settings in
                        DispatchQueue.main.async { resolved(settings.authorizationStatus != .denied) }
                    }
                }
            }
        }

    /// Real APNs registration is inert on simulators and in hosted tests.
    private static var systemRemoteRegistrationIsInert: Bool {
        #if targetEnvironment(simulator)
            true
        #else
            GradusiOSApp.isUITesting
        #endif
    }

    override init() {
        // Constructed before the SwiftUI App initializer: run the migration
        // here so launch cannot read the legacy Boolean early.
        _ = RequiredICloudMigration.migrate(
            defaults: .standard, legacyKey: DashboardViewModel.syncEnabledKey
        )
        clearBadge = { application in
            // `setBadgeCount` is the modern API; `applicationIconBadgeNumber`
            // also clears a stale badge left by an earlier app version.
            application.applicationIconBadgeNumber = 0
            UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
        }
        requestNotificationAuthorization = Self.systemNotificationAuthorizationRequest
        registerForRemoteNotifications = { application in
            guard !Self.systemRemoteRegistrationIsInert else { return }
            application.registerForRemoteNotifications()
        }
        pushDiagnostics = GradusiOSApp.pushDiagnostics
        pushWorkBudgetSeconds = SyncDeadline.backgroundPushSeconds
        now = { Date() }
        launchingInBackground = { $0.applicationState == .background }
        liveModeEnabled = {
            RequiredICloudMigration.migrate(
                defaults: .standard, legacyKey: DashboardViewModel.syncEnabledKey
            ).allowsLiveWork
        }
        super.init()
    }

    init(
        clearBadge: @escaping () -> Void,
        requestNotificationAuthorization: @escaping (UIApplication, @escaping (Bool) -> Void) -> Void = { _, _ in },
        liveModeEnabled: @escaping () -> Bool = { true },
        registerForRemoteNotifications: @escaping @MainActor (UIApplication) -> Void = { _ in },
        pushDiagnostics: any PushDiagnosticsRecording = NoopPushDiagnostics(),
        pushWorkBudgetSeconds: TimeInterval = SyncDeadline.backgroundPushSeconds,
        now: @escaping () -> Date = { Date() },
        launchingInBackground: @escaping @MainActor (UIApplication) -> Bool = { _ in false }
    ) {
        self.clearBadge = { _ in clearBadge() }
        self.requestNotificationAuthorization = requestNotificationAuthorization
        self.liveModeEnabled = liveModeEnabled
        self.registerForRemoteNotifications = registerForRemoteNotifications
        self.pushDiagnostics = pushDiagnostics
        self.pushWorkBudgetSeconds = pushWorkBudgetSeconds
        self.now = now
        self.launchingInBackground = launchingInBackground
        super.init()
    }

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        registerBackgroundRefreshHandler()
        beginLiveLifecycle(application, source: .launch)
        scheduleBackgroundRefresh(source: .launch)
        return true
    }

    /// Every live entry can retry explicit failures independently of one-time startup.
    func beginLiveLifecycle() {
        beginLiveLifecycle(UIApplication.shared)
    }

    func beginLiveLifecycle(_ application: UIApplication, source: SyncWakeSource = .scene) {
        guard !liveActivitySuppressed else { return }
        if !liveLifecycleStarted {
            liveLifecycleStarted = true
            deferredBadgeClearPending = launchingInBackground(application)
            if !deferredBadgeClearPending { clearBadge(application) }
        }
        guard liveModeEnabled() else { return }
        registerIfEligible(application, source: source)
    }

    func liveSceneDidEnterBackground() {
        deferredBadgeClearPending = true
        scheduleBackgroundRefresh(source: .scene)
    }

    func liveSceneDidBecomeActive() {
        scheduleBackgroundRefresh(source: .scene)
        guard !liveActivitySuppressed else { return }
        let application = UIApplication.shared
        if deferredBadgeClearPending {
            deferredBadgeClearPending = false
            clearBadge(application)
        }
        guard liveModeEnabled() else { return }
        registerIfEligible(application)
        syncWakeRecording.record(source: .scene, stage: .activeScene, outcome: .success)
    }

    /// Compatibility seam for the sample transition; never waits on consent.
    func awaitAuthorizationResolution() async {}

    /// Applies the user-visible Warning alerts choice. Every request carries
    /// a generation, so a late completion cannot restore an older choice.
    func setWarningAlertsEnabled(
        _ enabled: Bool,
        knownAuthorization: NotificationAuthorization? = nil,
        application: UIApplication? = nil
    ) {
        let application = application ?? UIApplication.shared
        // Turning on a second visible alert while the shared iOS prompt is
        // already open must keep the first completion valid.
        if enabled, warningAlertsEnabled, warningAlertAuthorization == .requesting {
            return
        }
        warningAlertIntentGeneration &+= 1
        let generation = warningAlertIntentGeneration
        warningAlertsEnabled = enabled
        guard enabled else {
            warningAlertAuthorization = .off
            return
        }
        if let knownAuthorization, warningAlertAuthorization != .requesting {
            warningAlertAuthorization = knownAuthorization
        }

        switch warningAlertAuthorization {
        case .authorized, .denied, .requesting:
            return
        case .off, .notDetermined:
            warningAlertAuthorization = .requesting
        }

        requestNotificationAuthorization(application) { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self,
                      warningAlertIntentGeneration == generation,
                      warningAlertsEnabled
                else { return }
                warningAlertAuthorization = granted ? .authorized : .denied
                onAuthorizationResolved?()
            }
        }
    }

    /// Syncs recovery state with the view model's authoritative settings read.
    func updateWarningAlertAuthorization(_ authorization: NotificationAuthorization) {
        guard warningAlertsEnabled else {
            warningAlertAuthorization = .off
            return
        }
        guard warningAlertAuthorization != .requesting else { return }
        warningAlertAuthorization = authorization
    }

    private func registerIfEligible(_ application: UIApplication, source: SyncWakeSource = .scene) {
        guard liveLifecycleStarted, !liveActivitySuppressed, liveModeEnabled(),
              remoteRegistrationPendingSince == nil, !remoteRegistrationSucceeded
        else { return }
        remoteRegistrationPendingSince = now()
        remoteRegistrationSource = source
        registerForRemoteNotifications(application)
    }

    func application(_: UIApplication, didReceiveRemoteNotification _: [AnyHashable: Any]) async
        -> UIBackgroundFetchResult {
        await handleRemoteNotificationOnMainActor()
    }

    private func handleRemoteNotificationOnMainActor() async -> UIBackgroundFetchResult {
        guard !liveActivitySuppressed else { return .noData }
        pushDiagnostics.record(stage: .remoteNotificationEntry, status: .received)
        syncWakeRecording.record(source: .push, stage: .push, outcome: .success)
        let outcome = try? await SyncDeadline.withTimeout(seconds: pushWorkBudgetSeconds) { [weak self] in
            guard let self else { return BackgroundSyncOutcome.unchanged }
            return await onRemoteNotification?() ?? .unchanged
        }
        switch outcome {
        case .some(.changed):
            pushDiagnostics.record(stage: .remoteNotificationCompletion, status: .newData)
            syncWakeRecording.record(source: .push, stage: .completion, outcome: .changed)
            return .newData
        case .some(.unchanged):
            pushDiagnostics.record(stage: .remoteNotificationCompletion, status: .success)
            syncWakeRecording.record(source: .push, stage: .completion, outcome: .unchanged)
            return .noData
        case .some(.failed), .none:
            pushDiagnostics.record(stage: .remoteNotificationCompletion, status: .failure)
            syncWakeRecording.record(source: .push, stage: .completion, outcome: .failure)
            return .failed
        }
    }

    func application(_: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken _: Data) {
        remoteRegistrationPendingSince = nil
        remoteRegistrationSucceeded = true
        pushDiagnostics.record(stage: .apnsRegistration, status: .success)
        syncWakeRecording.record(source: remoteRegistrationSource, stage: .registration, outcome: .success)
    }

    func application(_: UIApplication, didFailToRegisterForRemoteNotificationsWithError _: Error) {
        // Keep the error non-sensitive; live scene entry retries after a failure.
        remoteRegistrationPendingSince = nil
        remoteRegistrationSucceeded = false
        pushDiagnostics.record(stage: .apnsRegistration, status: .failure)
        syncWakeRecording.record(source: remoteRegistrationSource, stage: .registration, outcome: .failure)
        onRemoteRegistrationFailure?()
    }
}

/// Legacy UIKit foreground callbacks kept for compatibility; SwiftUI apps
/// never receive them, so the scene wiring calls `liveSceneDidBecomeActive`.
extension AppDelegate {
    func applicationWillEnterForeground(_ application: UIApplication) {
        guard !liveActivitySuppressed else { return }
        clearBadge(application)
        registerIfEligible(application)
        scheduleBackgroundRefresh(source: .scene)
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        guard !liveActivitySuppressed else { return }
        clearBadge(application)
        scheduleBackgroundRefresh(source: .scene)
    }
}
