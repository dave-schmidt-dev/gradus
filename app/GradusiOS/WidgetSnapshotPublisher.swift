import Foundation
import GradusKit
import OSLog
import WidgetKit

@MainActor
protocol WidgetTimelineReloading {
    func reloadGradusWidget()
}

struct SystemWidgetTimelineReloader: WidgetTimelineReloading {
    func reloadGradusWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotPublisher.widgetKind)
    }
}

/// Projects live cached dashboard state into the reduced App Group contract.
/// The widget never reads CloudKit or the app's full cache directly.
@MainActor
final class WidgetSnapshotPublisher {
    static let appGroupIdentifier = "group.com.zerodelta.gradus"
    static let widgetKind = "GradusWidget"

    enum Diagnostic: Equatable, Sendable {
        case containerUnavailable
        case saveFailed
        case clearFailed
    }

    private static let logger = Logger(subsystem: "com.zerodelta.gradus", category: "WidgetSnapshotPublisher")

    private let store: any WidgetSnapshotStore
    private let timelineReloader: any WidgetTimelineReloading
    private let diagnosticHandler: ((Diagnostic) -> Void)?
    /// Sync date shown by the last timeline reload this process requested.
    private var lastReloadSyncDate: Date?
    private static let minimumReloadInterval: TimeInterval = 15 * 60

    init(
        store: any WidgetSnapshotStore,
        timelineReloader: any WidgetTimelineReloading,
        diagnosticHandler: ((Diagnostic) -> Void)? = nil
    ) {
        self.store = store
        self.timelineReloader = timelineReloader
        self.diagnosticHandler = diagnosticHandler
    }

    static func live(
        fileManager: FileManager = .default,
        diagnosticHandler: ((Diagnostic) -> Void)? = nil,
        appGroupContainerLookup: ((String) -> URL?)? = nil
    ) -> WidgetSnapshotPublisher? {
        live(
            fileManager: fileManager,
            timelineReloader: SystemWidgetTimelineReloader(),
            diagnosticHandler: diagnosticHandler,
            appGroupContainerLookup: appGroupContainerLookup
        )
    }

    static func live(
        fileManager: FileManager,
        timelineReloader: any WidgetTimelineReloading,
        diagnosticHandler: ((Diagnostic) -> Void)? = nil,
        appGroupContainerLookup: ((String) -> URL?)? = nil
    ) -> WidgetSnapshotPublisher? {
        let directory: URL? = if let appGroupContainerLookup {
            appGroupContainerLookup(appGroupIdentifier)
        } else {
            fileManager.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupIdentifier
            )
        }
        guard let directory else {
            recordDiagnostic(.containerUnavailable, handler: diagnosticHandler)
            return nil
        }
        return WidgetSnapshotPublisher(
            store: FileWidgetSnapshotStore(directory: directory),
            timelineReloader: timelineReloader,
            diagnosticHandler: diagnosticHandler
        )
    }

    /// Writes every changed snapshot, but spends the widget's limited reload
    /// budget only when a reading changes or fifteen minutes have passed. New
    /// observation times alone would otherwise reload it on every sync.
    func synchronize(
        providers: [ProviderStatus],
        phoneSyncDate: Date?,
        localWarningThreshold: Double
    ) {
        guard let phoneSyncDate else {
            clear()
            return
        }
        let selectedProviders = selectProviders(
            from: providers,
            localWarningThreshold: localWarningThreshold
        )
        guard !selectedProviders.isEmpty else {
            clear()
            return
        }

        let snapshot = WidgetSnapshot(
            phoneSyncDate: phoneSyncDate,
            providers: selectedProviders.map { provider in
                WidgetProviderSnapshot(
                    providerName: provider.providerName,
                    providerDisplayName: provider.providerDisplayName,
                    status: status(for: provider, localWarningThreshold: localWarningThreshold),
                    selectedWindow: selectWidgetWindowSnapshot(from: provider.windows),
                    observationDate: provider.observedAt.flatMap(ResetAlertDetector.parseInstant)
                )
            }
        )
        let existing = store.loadSnapshot()
        guard existing != snapshot else { return }
        let reference = lastReloadSyncDate ?? existing?.phoneSyncDate ?? .distantPast
        let reloads = existing?.schemaVersion != snapshot.schemaVersion
            || existing.map(Self.readings) != Self.readings(snapshot)
            || phoneSyncDate.timeIntervalSince(reference) >= Self.minimumReloadInterval
        do {
            try store.saveSnapshot(snapshot)
            lastReloadSyncDate = reloads ? phoneSyncDate : reference
            if reloads {
                timelineReloader.reloadGradusWidget()
            }
        } catch {
            Self.recordDiagnostic(.saveFailed, handler: diagnosticHandler)
            // The prior atomic snapshot remains authoritative. A later live
            // cache commit or preference change will retry publication.
        }
    }

    /// The snapshot's providers without the observation times.
    private static func readings(_ snapshot: WidgetSnapshot) -> [WidgetProviderSnapshot] {
        snapshot.providers.map {
            WidgetProviderSnapshot(
                providerName: $0.providerName, providerDisplayName: $0.providerDisplayName,
                status: $0.status, selectedWindow: $0.selectedWindow
            )
        }
    }

    func clear() {
        guard store.loadSnapshot() != nil else { return }
        do {
            try store.clear()
            timelineReloader.reloadGradusWidget()
        } catch {
            Self.recordDiagnostic(.clearFailed, handler: diagnosticHandler)
            // Do not reload while the prior snapshot may still be present.
        }
    }

    private static func recordDiagnostic(
        _ diagnostic: Diagnostic,
        handler: ((Diagnostic) -> Void)?
    ) {
        handler?(diagnostic)
        switch diagnostic {
        case .containerUnavailable:
            logger.error("Gradus widget App Group container is unavailable")
        case .saveFailed:
            logger.error("Gradus widget snapshot save failed")
        case .clearFailed:
            logger.error("Gradus widget snapshot clear failed")
        }
    }

    private func selectProviders(
        from providers: [ProviderStatus],
        localWarningThreshold: Double
    ) -> [ProviderStatus] {
        let ranked = fixedMostUrgentRankedProviders(
            providers,
            localThreshold: localWarningThreshold
        )
        let withValidWindow = ranked.filter { selectWidgetWindow(from: $0.windows) != nil }
        let withoutValidWindow = ranked.filter { selectWidgetWindow(from: $0.windows) == nil }
        return Array((withValidWindow + withoutValidWindow).prefix(WidgetSnapshot.maximumProviderCount))
    }

    private func status(
        for provider: ProviderStatus,
        localWarningThreshold: Double
    ) -> WidgetProviderStatus {
        guard provider.rankingIsOK else { return .error }
        if provider.rankingIsDepleted {
            return .depleted
        }
        guard provider.rankingNeedsAttention(localThreshold: localWarningThreshold) else {
            return .ok
        }
        return provider.isWarning ? .warning : .attention
    }
}
