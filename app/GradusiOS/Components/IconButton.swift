import SwiftUI

/// Tappable icon wrapper (P2/T2.4): the rendered tap target is always
/// >= 44x44pt -- the design system's own "44px iOS tap targets" layout
/// metric -- regardless of the icon glyph's intrinsic size. The glyph
/// itself can be (and usually is) smaller; it's centered inside the
/// enclosing frame, and `.contentShape` extends hit-testing to the full
/// frame rather than just the glyph's drawn bounds.
struct IconButton: View {
    let icon: Image
    let glyphSize: CGFloat?
    /// Grows a fixed-size glyph with the text size, as SF Symbols do on their own.
    @ScaledMetric private var textScale: CGFloat = 1
    let action: () -> Void

    init(_ icon: Image, glyphSize: CGFloat? = nil, action: @escaping () -> Void) {
        self.icon = icon
        self.glyphSize = glyphSize
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            glyph
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private var glyph: some View {
        if let glyphSize {
            icon
                .resizable()
                .scaledToFit()
                .frame(width: glyphSize * textScale, height: glyphSize * textScale)
        } else {
            icon
        }
    }
}
