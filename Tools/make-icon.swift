#!/usr/bin/env swift
// Flotilla app icon generator.
//
// Draws the icon programmatically (no design-tool source): a macOS-26-style dark
// rounded square carrying the app's own motif — the 3×3 fleet grid, one tile lit blue
// (the "pick a lane" accent).
//
// Usage:  swift Tools/make-icon.swift
// Output: Resources/AppIcon.icns (via a temp .iconset + iconutil)

import AppKit

// MARK: Palette (mirrors Sources/Flotilla/Palette.swift)
func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}
let surfaceTop = rgb(0x1C2026)     // Palette.surfaceRaised
let surfaceBottom = rgb(0x101317)
let tileFill = rgb(0x262B31)
let hairline = NSColor.white.withAlphaComponent(0.10)
let googleBlue = rgb(0x1A73E8)     // Palette.googleBlue

/// Draw the icon into the current graphics context at `size` px (canvas is size×size).
/// All geometry scales off the Apple 1024-grid: an 824px squircle centered with 100px
/// margin, radius 185 — matching every other macOS app icon's footprint.
func draw(size: CGFloat) {
    let s = size / 1024

    // Plate with the standard soft drop shadow.
    let plate = NSBezierPath(
        roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
        xRadius: 185 * s, yRadius: 185 * s
    )
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.30)
    shadow.shadowOffset = NSSize(width: 0, height: -12 * s)
    shadow.shadowBlurRadius = 24 * s
    shadow.set()
    surfaceBottom.setFill()
    plate.fill()
    NSGraphicsContext.current?.restoreGraphicsState()

    NSGradient(starting: surfaceTop, ending: surfaceBottom)?.draw(in: plate, angle: -90)
    hairline.setStroke()
    plate.lineWidth = 4 * s
    plate.stroke()

    // 3×3 fleet grid. Tile 1 (top-left, "slot 1") carries the one accent.
    let inset: CGFloat = 128 * s
    let gap: CGFloat = 44 * s
    let tile = (824 * s - inset * 2 - gap * 2) / 3
    for row in 0..<3 {
        for col in 0..<3 {
            let x = 100 * s + inset + CGFloat(col) * (tile + gap)
            // AppKit y-up: row 0 is the TOP row.
            let y = 100 * s + inset + CGFloat(2 - row) * (tile + gap)
            let path = NSBezierPath(
                roundedRect: NSRect(x: x, y: y, width: tile, height: tile),
                xRadius: 44 * s, yRadius: 44 * s
            )
            let isAccent = (row == 0 && col == 0)
            if isAccent {
                NSGradient(
                    starting: rgb(0x4C96F5),
                    ending: googleBlue
                )?.draw(in: path, angle: -90)
                NSColor.white.withAlphaComponent(0.35).setStroke()
            } else {
                tileFill.setFill()
                path.fill()
                hairline.setStroke()
            }
            path.lineWidth = 3 * s
            path.stroke()
        }
    }
}

func render(px: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(size: CGFloat(px))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// MARK: Emit iconset → icns
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in sizes {
    try render(px: px).write(to: iconset.appendingPathComponent("\(name).png"))
}

let out = repoRoot.appendingPathComponent("Resources/AppIcon.icns")
try FileManager.default.createDirectory(
    at: out.deletingLastPathComponent(), withIntermediateDirectories: true
)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote \(out.path)")
