import AppKit
import Foundation
import GradusKit
import SwiftUI

func parseSnapshotISOTimestamp(_ value: String?) -> Date? {
    guard let value else { return nil }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
}

/// The device-local choice for the menu-bar item. Provider and window names
/// are the snapshot's stable identity; list position is deliberately absent.
enum MenuBarDisplaySelection: Hashable {
    case gauge
    case bucket(providerName: String, windowID: String)

    private struct StoredBucket: Codable {
        let providerName: String
        let windowID: String
    }

    var storedValue: String {
        switch self {
        case .gauge:
            return "gauge"
        case let .bucket(providerName, windowID):
            let bucket = StoredBucket(providerName: providerName, windowID: windowID)
            guard let data = try? JSONEncoder().encode(bucket) else { return "gauge" }
            return "bucket:" + data.base64EncodedString()
        }
    }

    init(storedValue: String?) {
        guard let storedValue, storedValue.hasPrefix("bucket:"),
              let data = Data(base64Encoded: String(storedValue.dropFirst("bucket:".count))),
              let bucket = try? JSONDecoder().decode(StoredBucket.self, from: data),
              !bucket.providerName.isEmpty, !bucket.windowID.isEmpty
        else {
            self = .gauge
            return
        }
        self = .bucket(providerName: bucket.providerName, windowID: bucket.windowID)
    }
}

struct MenuBarBucketChoice: Identifiable, Hashable {
    let selection: MenuBarDisplaySelection
    let title: String
    let available: Bool

    var id: MenuBarDisplaySelection {
        selection
    }
}

struct MenuBarBucketPresentation: Equatable {
    let title: String?
    let accessibilityLabel: String
    /// The data is out of date, or sync is failing or paused.
    let isDimmed: Bool
}

extension PublisherViewModel {
    var menuBarBucketChoices: [MenuBarBucketChoice] {
        var choices = providers.flatMap { provider in
            provider.windows.map { window in
                MenuBarBucketChoice(
                    selection: .bucket(providerName: provider.name, windowID: window.id),
                    title: "\(provider.name) / \(ProviderWindowLabel.label(for: window.id))",
                    available: true
                )
            }
        }
        if case let .bucket(providerName, windowID) = menuBarDisplaySelection,
           !choices.contains(where: { $0.selection == menuBarDisplaySelection }) {
            choices.append(
                MenuBarBucketChoice(
                    selection: menuBarDisplaySelection,
                    title: "\(providerName) / \(ProviderWindowLabel.label(for: windowID)) (Unavailable)",
                    available: false
                )
            )
        }
        return choices
    }
}

enum MenuBarBucketPresenter {
    static let unavailableMarker = "—"
    static let staleMarker = "*"

    static func presentation(
        selection: MenuBarDisplaySelection,
        providers: [ProviderEntry],
        snapshotUpdatedAt: String?,
        syncState: CloudSyncState = .idle,
        now: Date = Date()
    ) -> MenuBarBucketPresentation {
        let sync = syncDetail(syncState)
        let timestampFresh = isFresh(snapshotUpdatedAt, now: now)
        // No timestamp means nothing has loaded yet, not that it went stale.
        let outOfDate = snapshotUpdatedAt != nil && !timestampFresh
        let syncSuffix = sync.map { ", \($0)" } ?? ""

        guard case let .bucket(providerName, windowID) = selection else {
            return MenuBarBucketPresentation(
                title: nil,
                accessibilityLabel: "Gradus usage gauge\(outOfDate ? ", out of date" : "")\(syncSuffix)",
                isDimmed: outOfDate || sync != nil
            )
        }

        let compact = "\(compactProvider(providerName)) \(compactWindow(windowID))"
        let spoken = "\(providerName) \(ProviderWindowLabel.label(for: windowID).lowercased())"
        guard let provider = providers.first(where: { $0.name == providerName }),
              let window = provider.windows.first(where: { $0.id == windowID }),
              window.percentLeft.isFinite,
              (0 ... 100).contains(window.percentLeft),
              provider.ok || ProviderRetryAccessibility.isCarriedFailure(provider)
        else {
            return MenuBarBucketPresentation(
                title: "\(compact) \(unavailableMarker)",
                accessibilityLabel: "\(spoken), unavailable\(syncSuffix)",
                isDimmed: outOfDate || sync != nil
            )
        }

        let stale = ProviderRetryAccessibility.isCarriedFailure(provider)
            || !timestampFresh
        let value = percentDisplay(window.percentLeft)
        let staleSuffix = stale ? ", stale" : ""
        return MenuBarBucketPresentation(
            title: "\(compact) \(value)\(stale ? staleMarker : "")",
            accessibilityLabel: "\(spoken), \(percentText(window.percentLeft)) percent remaining\(staleSuffix)"
                + syncSuffix,
            isDimmed: stale || sync != nil
        )
    }

    private static func syncDetail(_ syncState: CloudSyncState) -> String? {
        switch syncState {
        case .failed: "sync failed"
        case .paused: MenuContentView.syncPausedText
        case .idle, .publishing, .synced: nil
        }
    }

    private static func isFresh(_ timestamp: String?, now: Date) -> Bool {
        guard let date = parseSnapshotISOTimestamp(timestamp) else { return false }
        let age = now.timeIntervalSince(date)
        return age >= 0 && age <= BackgroundAgentStatusResolver.staleAfter
    }

    private static func compactProvider(_ name: String) -> String {
        switch name {
        case "OpenCode Go": "OpenCode"
        default: name
        }
    }

    private static func compactWindow(_ id: String) -> String {
        switch id {
        case "five_hour": "5h"
        case "weekly": "W"
        case "monthly", "premium", "billing_cycle": "M"
        case "api_billing": "API"
        case "vibe_billing": "Vibe"
        case "cg5", "cg_five_hour": "CG5"
        case "cg1w", "cg_weekly": "CGW"
        default: id.uppercased()
        }
    }
}

/// Loads the 20 px gauge template asset for Mac menu-bar and settings surfaces,
/// preserving template rendering and scaling cleanly to 18 pt in the menu bar.
@MainActor
enum MenuBarGaugeIcon {
    /// The full dial, for Settings.
    static let assetName = "gauge-classic-dial-20-template"
    /// The same dial without tick marks, which merge into the rim at 18 pt.
    static let menuBarAssetName = "gauge-menu-bar-template"
    static let menuBarHeight: CGFloat = 18
    static let dimmedAlpha: CGFloat = 0.45

    /// Dimming is drawn into the image because the menu bar flattens the label
    /// and does not promise to keep SwiftUI effects such as `opacity`.
    static func makeMenuBarNSImage(dimmed: Bool = false, bundle: Bundle = .main) -> NSImage? {
        guard let source = bundle.image(forResource: NSImage.Name(menuBarAssetName)),
              let copy = source.copy() as? NSImage
        else {
            return nil
        }
        copy.size = NSSize(width: menuBarHeight, height: menuBarHeight)
        copy.isTemplate = true
        guard dimmed else { return copy }
        let faded = NSImage(size: copy.size, flipped: false) { rect in
            copy.draw(in: rect, from: .zero, operation: .sourceOver, fraction: dimmedAlpha)
            return true
        }
        faded.isTemplate = true
        return faded
    }

    static func menuBarImage(dimmed: Bool = false, bundle: Bundle = .main) -> Image {
        if let nsImage = makeMenuBarNSImage(dimmed: dimmed, bundle: bundle) {
            return Image(nsImage: nsImage).renderingMode(.template)
        }
        return Image(menuBarAssetName).renderingMode(.template)
    }
}

/// Observes the process-lifetime model so snapshots and preference changes
/// update the status item even while the menu window is closed.
struct MenuBarBucketLabel: View {
    @ObservedObject var viewModel: PublisherViewModel

    var body: some View {
        let presentation = MenuBarBucketPresenter.presentation(
            selection: viewModel.menuBarDisplaySelection,
            providers: viewModel.providers,
            snapshotUpdatedAt: viewModel.updatedAt,
            syncState: viewModel.syncState
        )
        if let title = presentation.title {
            HStack(spacing: 4) {
                MenuBarGaugeIcon.menuBarImage(dimmed: presentation.isDimmed)
                Text(title).monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.accessibilityLabel)
            .accessibilityIdentifier("menu-bar-bucket-label")
        } else {
            MenuBarGaugeIcon.menuBarImage(dimmed: presentation.isDimmed)
                .accessibilityLabel(presentation.accessibilityLabel)
                .accessibilityIdentifier("menu-bar-bucket-label")
        }
    }
}
