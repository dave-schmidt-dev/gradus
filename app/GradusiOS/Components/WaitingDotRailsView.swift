import SwiftUI

/// Selects whether an animated motif renders a static settled frame, a
/// caller-injected deterministic frame, or a live `TimelineView(.animation)`.
enum MotifTimelineMode: Equatable, Sendable {
    case settled
    case fixed(Date)
    case live

    static func resolve(
        reduceMotion: Bool,
        scenePhase: ScenePhase,
        fixedDate: Date?
    ) -> MotifTimelineMode {
        if reduceMotion {
            return .settled
        }
        if let fixedDate {
            return .fixed(fixedDate)
        }
        guard scenePhase == .active else {
            return .settled
        }
        return .live
    }
}

/// Three static empty rails with a dot that travels left-to-right along the
/// top, middle, and bottom rail in turn (`docs/motifs/2026-10-12`,
/// `waiting-dot-rails`).
///
/// Indeterminate activity only: never shows or announces a percentage.
struct WaitingDotRailsView: View {
    nonisolated static let viewBoxSize: CGFloat = 64
    nonisolated static let railStartX: CGFloat = 10
    nonisolated static let railEndX: CGFloat = 54
    nonisolated static let railTravelX: CGFloat = 44
    nonisolated static let railYs: [CGFloat] = [17, 32, 47]
    nonisolated static let trackStrokeWidth: CGFloat = 3
    nonisolated static let trackOpacity: Double = 0.72
    nonisolated static let dotRadius: CGFloat = 3

    nonisolated static let cycleDurationMs: Double = 5400
    nonisolated static let phaseDurationMs: Double = 1800

    nonisolated static let standaloneAccessibilityLabel =
        "Waiting for first Mac update; three empty rails and a dot that travels left to right "
            + "along the top, middle, then bottom rail in turn"

    struct FrameState: Equatable, Sendable {
        let railIndex: Int
        let dotCenter: CGPoint

        nonisolated static let settled = FrameState(
            railIndex: 0,
            dotCenter: CGPoint(x: WaitingDotRailsView.railStartX, y: WaitingDotRailsView.railYs[0])
        )
    }

    let fixedDate: Date?
    let origin: Date
    let reduceMotionOverride: Bool?
    let accessibilityLabelText: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var environmentReduceMotion
    @Environment(\.scenePhase) private var scenePhase

    init(
        date: Date? = nil,
        origin: Date = Date(timeIntervalSince1970: 0),
        reduceMotion: Bool? = nil,
        accessibilityLabel: String? = nil
    ) {
        fixedDate = date
        self.origin = origin
        reduceMotionOverride = reduceMotion
        accessibilityLabelText = accessibilityLabel
    }

    nonisolated static func frameState(atElapsedSeconds elapsedSeconds: TimeInterval) -> FrameState {
        let elapsedMs = elapsedSeconds * 1000
        let remainder = elapsedMs.truncatingRemainder(dividingBy: cycleDurationMs)
        let cycleMs = remainder < 0 ? remainder + cycleDurationMs : remainder
        let rawPhase = Int(floor(cycleMs / phaseDurationMs))
        let railIndex = min(railYs.count - 1, max(0, rawPhase))
        let phaseFraction = (cycleMs - Double(railIndex) * phaseDurationMs) / phaseDurationMs
        let x = railStartX + railTravelX * phaseFraction
        let y = railYs[railIndex]
        return FrameState(railIndex: railIndex, dotCenter: CGPoint(x: x, y: y))
    }

    nonisolated static func frameState(
        at date: Date,
        origin: Date = Date(timeIntervalSince1970: 0)
    ) -> FrameState {
        frameState(atElapsedSeconds: date.timeIntervalSince(origin))
    }

    static func trackColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(hex: 0x808080) : Color(hex: 0xB7BDC2)
    }

    static func dotColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? SignalColor.forLevel(.green) : Color(hex: 0x0F7B3F)
    }

    var body: some View {
        let mode = MotifTimelineMode.resolve(
            reduceMotion: reduceMotionOverride ?? environmentReduceMotion,
            scenePhase: scenePhase,
            fixedDate: fixedDate
        )
        let visual = GeometryReader { geometry in
            let scale = min(geometry.size.width, geometry.size.height) / Self.viewBoxSize
            ZStack {
                WaitingTrackShape()
                    .stroke(
                        Self.trackColor(for: colorScheme),
                        style: StrokeStyle(lineWidth: Self.trackStrokeWidth * scale, lineCap: .round)
                    )
                    .opacity(Self.trackOpacity)
                dotLayer(mode: mode)
            }
        }
        .aspectRatio(1, contentMode: .fit)

        if let accessibilityLabelText {
            visual
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabelText)
        } else {
            visual
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func dotLayer(mode: MotifTimelineMode) -> some View {
        let fillColor = Self.dotColor(for: colorScheme)
        switch mode {
        case .settled:
            WaitingDotShape(center: FrameState.settled.dotCenter)
                .fill(fillColor)
        case let .fixed(date):
            WaitingDotShape(center: Self.frameState(at: date, origin: origin).dotCenter)
                .fill(fillColor)
        case .live:
            TimelineView(.animation) { context in
                WaitingDotShape(center: Self.frameState(at: context.date, origin: origin).dotCenter)
                    .fill(fillColor)
            }
        }
    }
}

private struct WaitingTrackShape: Shape {
    func path(in rect: CGRect) -> Path {
        let scaleX = rect.width / WaitingDotRailsView.viewBoxSize
        let scaleY = rect.height / WaitingDotRailsView.viewBoxSize
        var path = Path()
        for y in WaitingDotRailsView.railYs {
            path.move(
                to: CGPoint(
                    x: rect.minX + WaitingDotRailsView.railStartX * scaleX,
                    y: rect.minY + y * scaleY
                )
            )
            path.addLine(
                to: CGPoint(
                    x: rect.minX + WaitingDotRailsView.railEndX * scaleX,
                    y: rect.minY + y * scaleY
                )
            )
        }
        return path
    }
}

private struct WaitingDotShape: Shape {
    let center: CGPoint

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / WaitingDotRailsView.viewBoxSize
        let scaleX = rect.width / WaitingDotRailsView.viewBoxSize
        let scaleY = rect.height / WaitingDotRailsView.viewBoxSize
        let radius = WaitingDotRailsView.dotRadius * scale
        let centerX = rect.minX + center.x * scaleX
        let centerY = rect.minY + center.y * scaleY
        return Path(
            ellipseIn: CGRect(
                x: centerX - radius,
                y: centerY - radius,
                width: radius * 2,
                height: radius * 2
            )
        )
    }
}
