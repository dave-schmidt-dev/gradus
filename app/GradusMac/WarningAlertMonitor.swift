import Foundation
import GradusKit

/// Posts one local notification when a provider enters a warning episode.
///
/// "Warning" is exactly the menu's usage-window predicate
/// (`rankingNeedsAttention`, with the local threshold) on an `ok` reading. A
/// failed probe neither adds a warning nor clears one: transient network
/// failures must not alert or re-arm the episode. Two consecutive clear
/// readings re-arm a provider; the warning set and clear streak are persisted
/// in the injected defaults so an episode alerts once across app relaunches
/// and reboots.
///
/// Rules:
/// - First run (no stored set): record the current warning set silently.
/// - A provider missing from a snapshot keeps its stored state.
/// - A failed (`ok == false`) probe is ignored: it neither adds nor clears.
/// - While disabled, edges are still tracked, so enabling never bursts.
@MainActor
final class WarningAlertMonitor {
    static let enabledKey = "warningAlertsEnabled"
    static let warningProvidersKey = "warningAlertProviders"
    static let clearCountsKey = "warningAlertClearCounts"
    static let clearsToRearm = 2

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

    private var storedClearCounts: [String: Int] {
        guard let data = defaults.data(forKey: Self.clearCountsKey),
              let counts = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return [:] }
        return counts
    }

    private func persistClearCounts(_ counts: [String: Int]) {
        guard !counts.isEmpty else {
            defaults.removeObject(forKey: Self.clearCountsKey)
            return
        }
        guard let data = try? JSONEncoder().encode(counts) else { return }
        defaults.set(data, forKey: Self.clearCountsKey)
    }

    func evaluate(_ payload: SnapshotPayload, thresholdPercent: Double) {
        // An empty snapshot (loading, or every provider filtered) must not
        // become the baseline: the next real snapshot would then look like a
        // burst of new warnings.
        guard !payload.providers.isEmpty else { return }

        let stored = storedWarningProviders
        let storedCounts = storedClearCounts
        var current = stored ?? []
        var clearCounts = storedCounts
        var newlyWarning: [ProviderEntry] = []
        for provider in payload.providers {
            update(
                provider,
                thresholdPercent: thresholdPercent,
                current: &current,
                clearCounts: &clearCounts,
                newlyWarning: &newlyWarning
            )
        }
        clearCounts = clearCounts.filter { current.contains($0.key) }
        if current != stored {
            defaults.set(current.sorted(), forKey: Self.warningProvidersKey)
        }
        if clearCounts != storedCounts {
            persistClearCounts(clearCounts)
        }

        // First run is a silent baseline, and a disabled monitor only tracks.
        guard stored != nil, isEnabled else { return }
        for provider in newlyWarning {
            let status = Self.makeStatus(for: provider, payload: payload)
            scheduler.scheduleWarningNotification(for: status, thresholdPercent: thresholdPercent)
        }
    }

    private func update(
        _ provider: ProviderEntry,
        thresholdPercent: Double,
        current: inout Set<String>,
        clearCounts: inout [String: Int],
        newlyWarning: inout [ProviderEntry]
    ) {
        // A failed probe is not a usage reading: it neither raises a new
        // warning nor counts toward clearing one that is already active.
        guard provider.ok else { return }
        if provider.rankingNeedsAttention(localThreshold: thresholdPercent) {
            clearCounts.removeValue(forKey: provider.name)
            if current.insert(provider.name).inserted {
                newlyWarning.append(provider)
            }
        } else if current.contains(provider.name) {
            let clears = (clearCounts[provider.name] ?? 0) + 1
            if clears >= Self.clearsToRearm {
                current.remove(provider.name)
                clearCounts.removeValue(forKey: provider.name)
            } else {
                clearCounts[provider.name] = clears
            }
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
