import GradusKit
import SwiftUI

/// The age comes from the Mac publication even during a phone refresh.
/// Keep one compact line so the provider cards retain their full height.
/// Sample data and legacy publications without a source keep their usual text.
struct SyncStatusLine: View {
    let source: SyncSource?
    let publishedAt: Date?
    /// The Mac snapshot time when present; publication time only fills legacy
    /// records that never carried or failed to parse `snapshotUpdatedAt`.
    var snapshotUpdatedAt: Date?
    let now: Date
    var refreshFailed = false
    var isSyncing = false
    var accountAvailability: ICloudAvailabilityState = .available
    var isSampleMode = false

    private var ageReferenceDate: Date? {
        snapshotUpdatedAt ?? publishedAt
    }

    var body: some View {
        if let renderedText {
            let label = Text(renderedText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel(accessibilityDescription)
                .accessibilityIdentifier("sync-status-line")
            if usesCompactStatusLayout {
                label.minimumScaleFactor(0.75).allowsTightening(true)
            } else {
                label
            }
        }
    }

    private var usesCompactStatusLayout: Bool {
        guard !isSampleMode else { return false }
        if isSyncing || refreshFailed || isPublicationStale { return true }
        return switch accountAvailability {
        case .noAccount, .restricted, .tryAgain:
            true
        case .checkingICloud, .available:
            false
        }
    }

    var renderedText: String? {
        if !isSampleMode {
            if isSyncing {
                return ageAwareStatus("refreshing")
            }
            if refreshFailed {
                return ageAwareStatus("couldn't refresh")
            }
            switch accountAvailability {
            case .noAccount:
                return ageAwareStatus("iCloud sign-in")
            case .restricted:
                return ageAwareStatus("iCloud restricted")
            case .tryAgain:
                return ageAwareStatus("iCloud unavailable")
            case .checkingICloud, .available:
                break
            }
            if isPublicationStale, let referenceDate = ageReferenceDate {
                return staleStatus(ageLabel(since: referenceDate, now: now))
            }
        }
        return healthyText
    }

    private var healthyText: String? {
        switch (ageReferenceDate, source?.computerName) {
        case let (referenceDate?, computerName?):
            "synced \(ageLabel(since: referenceDate, now: now)) ago · \(computerName)"
        case let (referenceDate?, nil):
            "synced \(ageLabel(since: referenceDate, now: now)) ago"
        case let (nil, computerName?):
            computerName
        case (nil, nil):
            nil
        }
    }

    private var isPublicationStale: Bool {
        guard !isSampleMode, source != nil, let referenceDate = ageReferenceDate else { return false }
        return now.timeIntervalSince(referenceDate) >= staleThresholdSeconds
    }

    private func ageAwareStatus(_ prefix: String) -> String {
        guard let referenceDate = ageReferenceDate else { return prefix }
        let age = ageLabel(since: referenceDate, now: now)
        return isPublicationStale ? staleStatus(age, detail: prefix) : "\(prefix) · \(age) ago"
    }

    private func staleStatus(_ age: String, detail: String? = nil) -> String {
        let sourceName = source?.computerName
        let sourceSuffix = sourceName.flatMap { $0.count <= 10 ? " · \($0)" : nil } ?? ""
        let detailSuffix = detail.map { " · \($0)" } ?? sourceSuffix
        return "Stale · \(age)\(detailSuffix)"
    }

    private var accessibilityDescription: String {
        let sourceDescription = source.map { " from \($0.computerName)" } ?? ""
        guard let referenceDate = ageReferenceDate else { return renderedText ?? "" }
        let age = ageLabel(since: referenceDate, now: now)
        let ageDescription = isPublicationStale ? "is stale and \(age) old" : "was \(age) ago"
        let publication = "The publication\(sourceDescription) \(ageDescription)."
        if !isSampleMode, isSyncing {
            return "Refreshing. \(publication)"
        }
        if !isSampleMode, refreshFailed {
            return "Couldn't refresh. \(publication)"
        }
        if !isSampleMode {
            switch accountAvailability {
            case .noAccount:
                return "iCloud sign-in is needed. \(publication)"
            case .restricted:
                return "iCloud is restricted. \(publication)"
            case .tryAgain:
                return "iCloud is unavailable. \(publication)"
            case .checkingICloud, .available:
                break
            }
            if isPublicationStale {
                return publication
            }
        }
        return "Synced \(age) ago\(sourceDescription)."
    }
}

extension SyncStatusLine {
    static func providerRetryAccessibilityLabel(for provider: ProviderStatus) -> String? {
        IOSProviderRetryAccessibility.label(for: provider)
    }
}
