import SwiftUI

/// Flotilla design tokens. Dark and near-monochrome: the thumbnails and the status dots are the
/// only color. Each card has exactly one depth cue — a 1pt inner edge — and the one floating
/// object (a card being dragged) has the one shadow. Corners are continuous and concentric:
/// anything inset `inset` from the card edge uses `cardRadius - inset`.
enum Palette {
    // MARK: Backdrop
    static let scrim = Color(hex: 0x07090B)
    static let scrimOpacity = 0.78

    // MARK: Surfaces
    static let surface = Color(hex: 0x14171B)        // card, at rest
    static let surfaceRaised = Color(hex: 0x1C2026)  // hovered card, rename field, panels
    static let edge = Color.white.opacity(0.08)      // the card's inner edge
    static let edgeStrong = Color.white.opacity(0.15) // keycap outline, hovered card, panel edge
    static let edgeFocus = Color.white.opacity(0.45)  // focused text field
    static let liftShadow = Color.black.opacity(0.34)

    // MARK: Ink
    static let ink = Color(hex: 0xF4F6F8)            // 16.6:1 on `surface`, 15.1:1 raised
    static let inkDim = Color(hex: 0xAEB6BF)         // 8.8:1 on `surface`, 8.0:1 raised

    // MARK: Geometry
    static let cardRadius: CGFloat = 12
    static let inset: CGFloat = 6
    static let innerRadius: CGFloat = cardRadius - inset
    static let keycapSize: CGFloat = 22
    static let headerHeight: CGFloat = inset + keycapSize + inset
    static let gutter: CGFloat = 12
    static let margin: CGFloat = 40
    static let panelRadius: CGFloat = 16
}

extension Color {
    /// 24-bit RGB hex literal, e.g. `Color(hex: 0x37C7B8)`.
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}
