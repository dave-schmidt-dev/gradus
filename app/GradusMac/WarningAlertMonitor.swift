import Foundation
import GradusKit

/// Posts one local notification when a provider enters a warning episode.
///
/// "Warning" is exactly the menu's predicate (`rankingNeedsAttention`, with the
/// local threshold), so a notification can never disagree with the "N low" badge. The set of
/// providers currently in warning is persisted in the injected defaults. That
/// is what makes an episode alert once across app relaunches and reboots: a
/// fresh monitor reads the same set and sees no new edge.
///
/// Rules:
/// - First run (no stored set): record the current warning set silently.
/// - A provider missing from a snapshot keeps its stored state.
/// - While disabled, edges are still tracked, so enabling never bursts.
@MainActor
final class WarningAlertMonitor {
    static let enabledKey = "warningAlertsEnabled"
    static let warningProvidersKey = "warningAlertProviders"

    private let defaults: UserDefaults
    private let scheduler: WarningNotificationScheduling

    init(defaults: UserDefaults, scheduler: WarningNotificationScheduling) {
        self.defaults = defaults
        self.scheduler = scheduler
    }

    /// Defaults to on. `object(forKey:)` because `bool(forKey:)` reads a
    /// missing key as false, which would silently disable a fresh install.
    var isEnabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    /// The providers observed in warning at the last evaluation, or `nil`
    /// before the first baseline has been recorded.
    var storedWarningProviders: Set<String>? {
        (defaults.object(forKey: Self.warningProvidersKey) as? [String]).map(Set.init)
    }

    func evaluate(_ payload: SnapshotPayload, thresholdPercent: Double) {
        // An empty snapshot (loading, or every provider filtered) must not
        // become the baseline: the next real snapshot would then look like a
        // burst of new warnings.
        guard !payload.providers.isEmpty else { return }

        let stored = storedWarningProviders
        var current = stored ?? []
        var newlyWarning: [ProviderEntry] = []
        for provider in payload.providers {
            if provider.rankingNeedsAttention(localThreshold: thresholdPercent) {
                if current.insert(provider.name).inserted {
                    newlyWarning.append(provider)
                }
            } else {
                current.remove(provider.name)
            }
        }
        if current != stored {
            defaults.set(current.sorted(), forKey: Self.warningProvidersKey)
        }

        // First run is a silent baseline, and a disabled monitor only tracks.
        guard stored != nil, isEnabled else { return }
        for provider in newlyWarning {
            let status = Self.makeStatus(for: provider, payload: payload)
            scheduler.scheduleWarningNotification(for: status, thresholdPercent: thresholdPercent)
        }
    }

    /// Same mapping the publisher uses. If publish-time validation rejects the
    /// entry's extra data (the alert does not need it), fall back to the same
    /// fields without it rather than losing the alert.
    private static func makeStatus(for provider: ProviderEntry, payload: SnapshotPayload) -> ProviderStatus {
        let publishedAt = Date()
        if let status = try? makeProviderStatus(
            from: provider, snapshotUpdatedAt: payload.updatedAt, publishedAt: publishedAt
        ) {
            return status
        }
        return ProviderStatus(
            providerName: provider.name,
            providerDisplayName: provider.name,
            ok: provider.ok,
            errorMessage: provider.error,
            windows: provider.windows,
            data: [:],
            observedAt: provider.observedAt,
            snapshotUpdatedAt: payload.updatedAt,
            publishedAt: publishedAt
        )
    }
}

/// Default for every view model that is not the running app (tests, fixtures,
/// previews): tracks state but can never reach Notification Center.
@MainActor
struct NoopWarningNotificationScheduler: WarningNotificationScheduling {
    func scheduleWarningNotification(for _: ProviderStatus, thresholdPercent _: Double) {}
}
