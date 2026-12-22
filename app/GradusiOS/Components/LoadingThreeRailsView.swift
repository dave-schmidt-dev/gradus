import SwiftUI

/// Three fixed-length usage rails (100%, 2/3, 1/3) with a moving highlight
/// sheen (`docs/motifs/2026-10-12`, `loading-three-rails`).
///
/// Indeterminate activity only: rail lengths never change and no percentage is
/// shown or announced.
struct LoadingThreeRailsView: View {
    nonisolated static let viewBoxSize: CGFloat = 64
    nonisolated static let railStartX: CGFloat = 10
    nonisolated static let railFullLength: CGFloat = 44
    nonisolated static let railYs: [CGFloat] = [17, 32, 47]
    nonisolated static let railFractions: [CGFloat] = [1, 2.0 / 3.0, 1.0 / 3.0]
    nonisolated static let trackStrokeWidth: CGFloat = 3
    nonisolated static let baseStrokeWidth: CGFloat = 3
    nonisolated static let sheenStrokeWidth: CGFloat = 4
    nonisolated static let sheenDashOn: CGFloat = 4
    nonisolated static let sheenDashOff: CGFloat = 48
    nonisolated static let sheenDashPeriod: CGFloat = 52
    nonisolated static let settledSheenOpacity: Double = 0.56
    nonisolated static let endSheenOpacity: Double = 0.4
    nonisolated static let cycleDurationMs: Double = 1600

    nonisolated static let standaloneAccessibilityLabel =
        "Three fixed Gradus usage rails, full, two-thirds, and one-third length; "
            + "a highlight moves without changing their lengths"

    struct FrameState: Equatable, Sendable {
        /// SVG `stroke-dashoffset` in viewBox units (`0` down to `-52`).
        let dashOffset: CGFloat
        /// Non-negative CoreGraphics `StrokeStyle.dashPhase` in viewBox units (`[0, 52)`).
        let dashPhase: CGFloat
        /// Linear opacity from `0.56` down to `0.4`.
        let opacity: Double

        nonisolated static let settled = FrameState(
            dashOffset: 0,
            dashPhase: 0,
            opacity: LoadingThreeRailsView.settledSheenOpacity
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
        let progress = cycleMs / cycleDurationMs
        let dashOffset = -sheenDashPeriod * progress
        let rawPhase = (sheenDashPeriod + dashOffset).truncatingRemainder(dividingBy: sheenDashPeriod)
        let dashPhase = rawPhase < 0 ? rawPhase + sheenDashPeriod : rawPhase
        let opacity = settledSheenOpacity + (endSheenOpacity - settledSheenOpacity) * progress
        return FrameState(dashOffset: dashOffset, dashPhase: dashPhase, opacity: opacity)
    }

    nonisolated static func frameState(
        at date: Date,
        origin: Date = Date(timeIntervalSince1970: 0)
    ) -> FrameState {
        frameState(atElapsedSeconds: date.timeIntervalSince(origin))
    }

    static func trackColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(hex: 0x4E4E4E) : Color(hex: 0xDFE3E6)
    }

    static func baseColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? SignalColor.forLevel(.green) : Color(hex: 0x0F7B3F)
    }

    static func sheenColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(hex: 0xE4E4E4) : Color(hex: 0x141419)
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
                ForEach(0 ..< Self.railYs.count, id: \.self) { index in
                    LoadingRailShape(y: Self.railYs[index], fraction: 1)
                        .stroke(
                            Self.trackColor(for: colorScheme),
                            style: StrokeStyle(lineWidth: Self.trackStrokeWidth * scale, lineCap: .round)
                        )
                }
                ForEach(0 ..< Self.railYs.count, id: \.self) { index in
                    LoadingRailShape(y: Self.railYs[index], fraction: Self.railFractions[index])
                        .stroke(
                            Self.baseColor(for: colorScheme),
                            style: StrokeStyle(lineWidth: Self.baseStrokeWidth * scale, lineCap: .round)
                        )
                }
                sheenLayer(mode: mode, scale: scale)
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
    private func sheenLayer(mode: MotifTimelineMode, scale: CGFloat) -> some View {
        switch mode {
        case .settled:
            sheenRails(state: .settled, scale: scale)
        case let .fixed(date):
            sheenRails(state: Self.frameState(at: date, origin: origin), scale: scale)
        case .live:
            TimelineView(.animation) { context in
                sheenRails(state: Self.frameState(at: context.date, origin: origin), scale: scale)
            }
        }
    }

    private func sheenRails(state: FrameState, scale: CGFloat) -> some View {
        let strokeColor = Self.sheenColor(for: colorScheme)
        let style = StrokeStyle(
            lineWidth: Self.sheenStrokeWidth * scale,
            lineCap: .round,
            dash: [Self.sheenDashOn * scale, Self.sheenDashOff * scale],
            dashPhase: state.dashPhase * scale
        )
        return ZStack {
            ForEach(0 ..< Self.railYs.count, id: \.self) { index in
                LoadingRailShape(y: Self.railYs[index], fraction: Self.railFractions[index])
                    .stroke(strokeColor, style: style)
                    .opacity(state.opacity)
            }
        }
    }
}

private struct LoadingRailShape: Shape {
    let y: CGFloat
    let fraction: CGFloat

    func path(in rect: CGRect) -> Path {
        let scaleX = rect.width / LoadingThreeRailsView.viewBoxSize
        let scaleY = rect.height / LoadingThreeRailsView.viewBoxSize
        let startX = rect.minX + LoadingThreeRailsView.railStartX * scaleX
        let endX = rect.minX + (LoadingThreeRailsView.railStartX + LoadingThreeRailsView.railFullLength * fraction)
            * scaleX
        let lineY = rect.minY + y * scaleY
        var path = Path()
        path.move(to: CGPoint(x: startX, y: lineY))
        path.addLine(to: CGPoint(x: endX, y: lineY))
        return path
    }
}
