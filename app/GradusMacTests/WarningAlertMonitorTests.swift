import Foundation
import GradusKit
@testable import GradusMac
import Testing

@MainActor
private final class FakeWarningScheduler: WarningNotificationScheduling {
    var posted: [(provider: ProviderStatus, threshold: Double)] = []

    var names: [String] { posted.map(\.provider.providerName) }

    func scheduleWarningNotification(for provider: ProviderStatus, thresholdPercent: Double) {
        posted.append((provider, thresholdPercent))
    }
}

private final class WarningTestAgentService: BackgroundAgentServicing {
    var registration: BackgroundAgentRegistration = .notRegistered
    func register() throws {}
    func unregister() throws {}
}

private func warningEntry(
    _ name: String, warning: Bool, ok: Bool = true, error: String? = nil
) -> ProviderEntry {
    ProviderEntry(
        name: name,
        ok: ok,
        error: error,
        windows: [
            ProviderWindow(
                id: "five_hour", percentLeft: warning ? 20 : 80, resetISO: nil,
                windowHours: 5, paceDelta: warning ? -0.4 : 0.1
            )
        ],
        data: [:],
        observedAt: nil
    )
}

private func warningPayload(_ providers: ProviderEntry...) -> SnapshotPayload {
    SnapshotPayload(
        schemaVersion: supportedSchemaVersion, updatedAt: "2026-12-16T12:00:00-05:00",
        providers: providers
    )
}

@MainActor
private func makeMonitor(
    _ defaults: UserDefaults, _ scheduler: FakeWarningScheduler
) -> WarningAlertMonitor {
    WarningAlertMonitor(defaults: defaults, scheduler: scheduler)
}

@Suite("Warning alert monitor")
@MainActor
struct WarningAlertMonitorTests {
    private func defaults(_ test: String) throws -> UserDefaults {
        try #require(scratchDefaults("com.zerodelta.gradus.mac.tests.warning-alerts.\(test)"))
    }

    @Test func notWarningToWarningPostsOnceThenRearmsAfterClear() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("edges"), scheduler)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 10)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 7)
        #expect(scheduler.names == ["Codex"])
        #expect(scheduler.posted.first?.threshold == 7)
        #expect(scheduler.posted.first?.provider.providerDisplayName == "Codex")

        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(scheduler.names == ["Codex"])

        monitor.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 10)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(scheduler.names == ["Codex", "Codex"])
    }

    /// Regression: the alert must use the badge's rule, which unions the local
    /// threshold. Six points behind pace counts as "low" at a threshold of 5.
    @Test func localThresholdMatchesMenuBadge() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("threshold"), scheduler)
        let mild = ProviderEntry(
            name: "Codex", ok: true, error: nil,
            windows: [ProviderWindow(
                id: "weekly", percentLeft: 50, resetISO: nil, windowHours: 168, paceDelta: -0.06
            )],
            data: [:], observedAt: nil
        )
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 5)
        monitor.evaluate(warningPayload(mild), thresholdPercent: 10)
        #expect(scheduler.posted.isEmpty)
        #expect(!mild.rankingNeedsAttention(localThreshold: 10))
        monitor.evaluate(warningPayload(mild), thresholdPercent: 5)
        #expect(mild.rankingNeedsAttention(localThreshold: 5))
        #expect(scheduler.names == ["Codex"])
    }

    /// Regression: a model without a live scheduler (tests, fixtures) must not
    /// write warning state into its defaults domain.
    @Test func modelWithoutLiveSchedulerWritesNoWarningState() throws {
        let suiteDefaults = try defaults("not-live")
        let model = PublisherViewModel(
            defaults: suiteDefaults,
            backgroundAgent: BackgroundAgentManager(
                service: WarningTestAgentService(),
                statusFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("gradus-warning-test-absent-\(UUID().uuidString)")
            )
        )
        model.apply(warningPayload(warningEntry("Codex", warning: true)))
        #expect(suiteDefaults.object(forKey: WarningAlertMonitor.warningProvidersKey) == nil)
    }

    @Test func relaunchWithPersistedStateDoesNotRealertContinuingEpisode() throws {
        let suiteDefaults = try defaults("relaunch")
        let first = FakeWarningScheduler()
        let monitor = makeMonitor(suiteDefaults, first)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 10)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(first.names == ["Codex"])

        let second = FakeWarningScheduler()
        let relaunched = makeMonitor(suiteDefaults, second)
        relaunched.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(second.posted.isEmpty)

        relaunched.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 10)
        relaunched.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(second.names == ["Codex"])
    }

    @Test func firstRunRecordsBaselineSilently() throws {
        let suiteDefaults = try defaults("baseline")
        let scheduler = FakeWarningScheduler()
        let monitor = makeMonitor(suiteDefaults, scheduler)
        #expect(monitor.storedWarningProviders == nil)

        monitor.evaluate(
            warningPayload(warningEntry("Codex", warning: true), warningEntry("Claude", warning: false)),
            thresholdPercent: 10
        )
        #expect(scheduler.posted.isEmpty)
        #expect(monitor.storedWarningProviders == ["Codex"])

        monitor.evaluate(
            warningPayload(warningEntry("Codex", warning: true), warningEntry("Claude", warning: false)),
            thresholdPercent: 10
        )
        #expect(scheduler.posted.isEmpty)
    }

    @Test func emptyFirstSnapshotDoesNotConsumeTheBaseline() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("empty"), scheduler)
        monitor.evaluate(warningPayload(), thresholdPercent: 10)
        #expect(monitor.storedWarningProviders == nil)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(scheduler.posted.isEmpty)
        #expect(monitor.storedWarningProviders == ["Codex"])
    }

    @Test func disabledTracksEdgesButPostsNothingAndEnablingDoesNotBurst() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("toggle"), scheduler)
        #expect(monitor.isEnabled)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 10)

        monitor.isEnabled = false
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(scheduler.posted.isEmpty)
        #expect(monitor.storedWarningProviders == ["Codex"])

        monitor.isEnabled = true
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(scheduler.posted.isEmpty)

        monitor.evaluate(warningPayload(warningEntry("Codex", warning: false)), thresholdPercent: 10)
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        #expect(scheduler.names == ["Codex"])
    }

    @Test func absentProviderKeepsStoredState() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("absent"), scheduler)
        monitor.evaluate(
            warningPayload(warningEntry("Codex", warning: true), warningEntry("Claude", warning: false)),
            thresholdPercent: 10
        )
        // Codex is missing: no edge, state kept.
        monitor.evaluate(warningPayload(warningEntry("Claude", warning: false)), thresholdPercent: 10)
        #expect(monitor.storedWarningProviders == ["Codex"])
        // Reported again, still warning: compared to its stored state, no alert.
        monitor.evaluate(
            warningPayload(warningEntry("Codex", warning: true), warningEntry("Claude", warning: false)),
            thresholdPercent: 10
        )
        #expect(scheduler.posted.isEmpty)

        // A provider that was clear, goes missing, then returns warning, alerts.
        monitor.evaluate(warningPayload(warningEntry("Codex", warning: true)), thresholdPercent: 10)
        monitor.evaluate(
            warningPayload(warningEntry("Codex", warning: true), warningEntry("Claude", warning: true)),
            thresholdPercent: 10
        )
        #expect(scheduler.names == ["Claude"])
    }

    @Test func retryingAndCarriedFailuresDoNotAlert() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("carried"), scheduler)
        monitor.evaluate(warningPayload(warningEntry("Antigravity", warning: false)), thresholdPercent: 10)
        let retrying = warningEntry(
            "Antigravity", warning: true, ok: false, error: ProviderRetryAccessibility.retryingLabel
        )
        let staleClaude = warningEntry(
            "Claude", warning: true, ok: false, error: ProviderRetryAccessibility.claudeStaleCredentialLabel
        )
        monitor.evaluate(warningPayload(retrying, staleClaude), thresholdPercent: 10)
        #expect(scheduler.posted.isEmpty)
        #expect(monitor.storedWarningProviders == [])
    }

    @Test func failedProviderWithoutWindowsUsesGenericFallbackContent() throws {
        let scheduler = FakeWarningScheduler()
        let monitor = try makeMonitor(defaults("failed"), scheduler)
        monitor.evaluate(warningPayload(warningEntry("Copilot", warning: false)), thresholdPercent: 10)
        let failed = ProviderEntry(
            name: "Copilot", ok: false, error: "probe failed", windows: [], data: [:], observedAt: nil
        )
        monitor.evaluate(warningPayload(failed), thresholdPercent: 10)
        let status = try #require(scheduler.posted.first?.provider)
        let content = try #require(WarningNotificationContent.make(for: status, thresholdPercent: 10))
        #expect(content.title == "Copilot warning")
    }

    @Test func viewModelApplyDrivesMonitorAndToggleIsPersisted() async throws {
        let suiteDefaults = try defaults("viewmodel")
        let scheduler = FakeWarningScheduler()
        let model = PublisherViewModel(
            defaults: suiteDefaults,
            backgroundAgent: BackgroundAgentManager(
                service: WarningTestAgentService(),
                statusFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("gradus-warning-test-absent-\(UUID().uuidString)")
            ),
            warningNotificationScheduler: scheduler
        )
        #expect(model.warningAlertsEnabled)
        model.apply(warningPayload(warningEntry("Codex", warning: false)))
        model.apply(warningPayload(warningEntry("Codex", warning: true)))
        #expect(scheduler.names == ["Codex"])

        await model.setWarningAlertsEnabled(false)
        #expect(suiteDefaults.object(forKey: WarningAlertMonitor.enabledKey) as? Bool == false)
        model.apply(warningPayload(warningEntry("Codex", warning: false)))
        model.apply(warningPayload(warningEntry("Codex", warning: true)))
        #expect(scheduler.names == ["Codex"])
    }
}
