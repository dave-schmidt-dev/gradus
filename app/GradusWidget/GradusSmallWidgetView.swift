import GradusKit
import SwiftUI
import WidgetKit

public struct GradusWidgetView: View {
    private let entry: GradusWidgetEntry
    @Environment(\.widgetFamily) private var family

    public init(entry: GradusWidgetEntry) {
        self.entry = entry
    }

    public var body: some View {
        switch family {
        case .systemMedium:
            GradusMediumWidgetView(entry: entry)
        default:
            GradusSmallWidgetView(entry: entry)
        }
    }
}

public struct GradusSmallWidgetView: View {
    static let railHeight: CGFloat = 12
    private let entry: GradusWidgetEntry
    private let syncAgeOverride: String?
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    public init(entry: GradusWidgetEntry) {
        self.entry = entry
        syncAgeOverride = nil
    }

    init(entry: GradusWidgetEntry, syncAgeOverride: String) {
        self.entry = entry
        self.syncAgeOverride = syncAgeOverride
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color(red: 0.09, green: 0.16, blue: 0.25))
                .frame(width: 3)
            content
                .padding(.leading, 10)
        }
        .containerBackground(.background, for: .widget)
    }

    @ViewBuilder
    private var content: some View {
        switch entry.state {
        case .placeholder:
            placeholder
        case .empty:
            message(title: "Open Gradus", detail: "Sync once to add usage here.")
        case .unavailable:
            message(title: "Usage unavailable", detail: "Open Gradus to refresh.")
        case let .current(snapshot):
            current(snapshot, now: entry.date)
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Gradus")
                .font(.headline)
            RoundedRectangle(cornerRadius: 3)
                .fill(.secondary.opacity(0.22))
                .frame(width: 86, height: Self.railHeight)
            RoundedRectangle(cornerRadius: 3)
                .fill(.secondary.opacity(0.16))
                .frame(height: Self.railHeight)
            Spacer(minLength: 0)
            Text("updated <1m ago")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Gradus usage loading")
    }

    private func message(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(title)
                .font(.headline)
                .lineLimit(2)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). \(detail)")
    }

    @ViewBuilder
    private func current(_ snapshot: WidgetSnapshot, now: Date) -> some View {
        if let provider = WidgetFormatting.primaryProvider(in: snapshot),
           let window = provider.selectedWindow {
            providerContent(provider, window: window, snapshot: snapshot, now: now)
        } else {
            message(title: "Usage unavailable", detail: "Open Gradus to refresh.")
        }
    }

    private func providerContent(
        _ provider: WidgetProviderSnapshot,
        window: WidgetWindowSnapshot,
        snapshot: WidgetSnapshot,
        now: Date
    ) -> some View {
        let resetPassed = WidgetFormatting.resetPassed(window, now: now)
        let signalColor = Color(signalLevel: window.signalLevel)
        return VStack(alignment: .leading, spacing: 5) {
            Text(provider.providerDisplayName)
                .font(.headline)
                .lineLimit(1)
            Text(window.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if resetPassed {
                Text(resetPassedMessage)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(WidgetFormatting.percent(window.percentLeft))
                    .font(.system(.title, design: .monospaced, weight: .bold))
                    .foregroundStyle(signalColor)
                    .minimumScaleFactor(0.75)
                usageRail(percentLeft: window.percentLeft, color: signalColor)
            }
            Spacer(minLength: 0)
            if !resetPassed,
               let reset = WidgetFormatting.reset(
                   window.resetDate,
                   locale: locale,
                   timeZone: timeZone,
                   calendar: calendar
               ) {
                Text(reset)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            updatedAgeText(provider.observationDate ?? snapshot.phoneSyncDate)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WidgetFormatting.accessibilityLabel(
            snapshot: snapshot,
            now: now,
            locale: locale,
            timeZone: timeZone,
            calendar: calendar
        ))
    }

    @ViewBuilder
    private func updatedAgeText(_ date: Date) -> some View {
        if let syncAgeOverride {
            Text(syncAgeOverride)
        } else {
            Text("updated \(date, style: .relative) ago")
        }
    }

    private func usageRail(percentLeft: Double, color: Color) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.18))
                Capsule()
                    .fill(color)
                    .frame(width: geometry.size.width * max(0, min(1, percentLeft / 100)))
            }
        }
        .frame(height: Self.railHeight)
        .accessibilityHidden(true)
    }
}

public struct GradusMediumWidgetView: View {
    private let entry: GradusWidgetEntry
    private let syncAgeOverride: String?
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    public init(entry: GradusWidgetEntry) {
        self.entry = entry
        syncAgeOverride = nil
    }

    init(entry: GradusWidgetEntry, syncAgeOverride: String) {
        self.entry = entry
        self.syncAgeOverride = syncAgeOverride
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color(red: 0.09, green: 0.16, blue: 0.25))
                .frame(width: 3)
            content
                .padding(.leading, 10)
        }
        .containerBackground(.background, for: .widget)
    }

    @ViewBuilder
    private var content: some View {
        switch entry.state {
        case .placeholder:
            placeholder
        case .empty:
            message(title: "Open Gradus", detail: "Sync once to add usage here.")
        case .unavailable:
            message(title: "Usage unavailable", detail: "Open Gradus to refresh.")
        case let .current(snapshot):
            current(snapshot, now: entry.date)
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Gradus")
                .font(.headline)
            ForEach(0 ..< WidgetSnapshot.maximumProviderCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 3)
                    .fill(.secondary.opacity(0.18))
                    .frame(height: 24)
            }
        }
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Gradus usage loading")
    }

    private func message(title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). \(detail)")
    }

    private func current(_ snapshot: WidgetSnapshot, now: Date) -> some View {
        let updatedProvider = WidgetFormatting.primaryProvider(in: snapshot)
            ?? snapshot.providers.first
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Gradus")
                    .font(.headline)
                Spacer()
                updatedAgeText(WidgetFormatting.updatedReferenceDate(
                    provider: updatedProvider, phoneSyncDate: snapshot.phoneSyncDate
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            ForEach(snapshot.providers.prefix(WidgetSnapshot.maximumProviderCount), id: \.providerName) { provider in
                providerRow(provider, now: now)
            }
        }
    }

    private func providerRow(
        _ provider: WidgetProviderSnapshot,
        now: Date
    ) -> some View {
        let window = provider.selectedWindow
        let resetPassed = window.map { WidgetFormatting.resetPassed($0, now: now) } ?? false
        let color = window.map { Color(signalLevel: $0.signalLevel) } ?? .secondary
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(provider.providerDisplayName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if let window {
                    Text(window.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if resetPassed {
                    Text(resetPassedMessage)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                } else {
                    Text(window.map { WidgetFormatting.percent($0.percentLeft) } ?? "n/a")
                        .font(.system(.caption, design: .monospaced, weight: .bold))
                        .foregroundStyle(color)
                }
            }
            if !resetPassed {
                usageRail(percentLeft: window?.percentLeft, color: color)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WidgetFormatting.accessibilityLabel(
            provider: provider,
            now: now,
            locale: locale,
            timeZone: timeZone,
            calendar: calendar
        ))
    }

    @ViewBuilder
    private func updatedAgeText(_ date: Date) -> some View {
        if let syncAgeOverride {
            Text(syncAgeOverride)
        } else {
            Text("updated \(date, style: .relative) ago")
        }
    }

    private func usageRail(percentLeft: Double?, color: Color) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.18))
                Capsule()
                    .fill(color)
                    .frame(
                        width: geometry.size.width * max(0, min(1, (percentLeft ?? 0) / 100))
                    )
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

private extension Color {
    init(signalLevel: SignalLevel) {
        guard let hex = signalLevel.rgbHex else {
            self = .secondary
            return
        }
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
