// Flotilla app icon generator. The mark comes from Sources/Flotilla/FleetMark.swift, so the
// app icon and the menu-bar glyph are drawn from the same paths.
//
// Usage:  Tools/make-icon.sh
// Output: Resources/AppIcon.icns, plus a 1024 px master at .build/make-icon/AppIcon-1024.png

import AppKit

@main
enum MakeIcon {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let iconset = root.appendingPathComponent(".build/AppIcon.iconset", isDirectory: true)
        try? FileManager.default.removeItem(at: iconset)
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let pixels = points * scale
                let suffix = scale == 2 ? "@2x" : ""
                let png = try render(pixels: pixels)
                try png.write(to: iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
                if pixels == 1024 {
                    try png.write(to: root.appendingPathComponent(".build/make-icon/AppIcon-1024.png"))
                }
            }
        }

        let out = root.appendingPathComponent("Resources/AppIcon.icns")
        let iconutil = Process()
        iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        iconutil.arguments = ["-c", "icns", iconset.path, "-o", out.path]
        try iconutil.run()
        iconutil.waitUntilExit()
        guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        print("wrote \(out.path)")
    }

    private static func render(pixels: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels,
            pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { throw CocoaError(.coderInvalidValue) }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.imageInterpolation = .high
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(pixels) / 1024)
        transform.concat()

        let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
            xRadius: 184, yRadius: 184)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -14)
        shadow.set()
        NSColor(srgbRed: 0.078, green: 0.09, blue: 0.11, alpha: 1).setFill()
        tile.fill()
        NSGraphicsContext.restoreGraphicsState()

        guard let graphite = NSGradient(
            starting: NSColor(srgbRed: 0x36 / 255, green: 0x3B / 255, blue: 0x42 / 255, alpha: 1),
            ending: NSColor(srgbRed: 0x13 / 255, green: 0x16 / 255, blue: 0x1B / 255, alpha: 1))
        else { throw CocoaError(.coderInvalidValue) }
        graphite.draw(in: tile, angle: -90)

        NSColor.white.withAlphaComponent(0.12).setStroke()
        let rim = NSBezierPath(roundedRect: NSRect(x: 101, y: 101, width: 822, height: 822),
            xRadius: 183, yRadius: 183)
        rim.lineWidth = 2
        rim.stroke()

        let scale: CGFloat = 33
        let side = FleetMark.canvas * scale
        let mark = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            NSColor(srgbRed: 0xF1 / 255, green: 0xF3 / 255, blue: 0xF7 / 255, alpha: 1).set()
            FleetMark.draw(scale: scale)
            return true
        }
        mark.draw(in: NSRect(x: (1024 - side) / 2, y: (1024 - side) / 2, width: side, height: side))

        guard let png = bitmap.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        return png
    }
}
