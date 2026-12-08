import AppKit

/// Flotilla's mark: three sails on a waterline, the middle one filled. It's drawn on an 18 pt
/// canvas with 1.5 pt round strokes so it sits with SF Symbols in the menu bar.
/// Tools/make-icon.swift compiles this file to draw the app icon from the same paths.
enum FleetMark {
    static let canvas: CGFloat = 18

    /// A template image: the menu bar and SwiftUI tint it.
    static func image(pointSize: CGFloat = canvas) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: true) { _ in
            NSColor.black.set()
            draw(scale: pointSize / canvas)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Flotilla"
        return image
    }

    /// Draws in the current color. Coordinates are y-down, so the context must be flipped.
    static func draw(scale: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.scale(by: scale)
        transform.concat()

        let water = NSBezierPath()
        water.move(to: NSPoint(x: 1.4, y: 14.9))
        water.line(to: NSPoint(x: 16.6, y: 14.9))
        stroke(water)

        stroke(sail(mast: 4.9, head: 6.4, clew: 2.2))
        let lead = sail(mast: 10.4, head: 2.6, clew: 6.6)
        lead.fill()
        stroke(lead)
        stroke(sail(mast: 15.8, head: 6.4, clew: 13.1))
    }

    private static func sail(mast: CGFloat, head: CGFloat, clew: CGFloat) -> NSBezierPath {
        let boom: CGFloat = 12.4
        let path = NSBezierPath()
        path.move(to: NSPoint(x: mast, y: head))
        path.line(to: NSPoint(x: mast, y: boom))
        path.line(to: NSPoint(x: clew, y: boom))
        path.close()
        return path
    }

    private static func stroke(_ path: NSBezierPath) {
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }
}
