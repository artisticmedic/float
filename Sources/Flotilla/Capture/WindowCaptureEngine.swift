import CoreGraphics
import Foundation
import ScreenCaptureKit
import os.log

/// Captures available window surfaces, matching AX and SCK by CGWindowID. Other-Space windows
/// may have no live surface; callers keep a cached frame when capture returns nil.
actor WindowCaptureEngine {
    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "capture")

    /// Chrome `SCWindow`s from the most recent `refreshShareableContent()`, indexed by
    /// `CGWindowID` for the exact AX→SC join. Emptied by `teardown()` (nothing retained).
    /// Each overlay or activation pass owns and tears down its own engine.
    private var windowsByID: [CGWindowID: SCWindow] = [:]

    init() {}

    // MARK: - Shareable content + CGWindowID correlation

    /// Fetch the shareable content **once per summon** and index Chrome windows by
    /// `CGWindowID`, including off-screen windows that may still have a live surface.
    func refreshShareableContent() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false
        )
        try Task.checkCancellation()
        var map: [CGWindowID: SCWindow] = [:]
        for window in content.windows {
            guard ChromeEnumerator.isFleetBrowser(window.owningApplication?.bundleIdentifier)
            else { continue }
            map[window.windowID] = window
        }
        windowsByID = map
        Self.log.debug(
            "refreshShareableContent: \(content.windows.count, privacy: .public) total windows, \(map.count, privacy: .public) chrome windows indexed"
        )
    }

    func teardown() {
        windowsByID.removeAll(keepingCapacity: false)
        Self.log.debug("teardown: shareable content released")
    }

    // MARK: - One-shot capture + blank/degenerate-frame guard

    /// Capture a crisp, downscaled `CGImage` for one window, or `nil` for **every** "no
    /// valid image" case so the placeholder seam always fires. Four gates, in order:
    ///
    /// 1. **Minimized short-circuit** — reuse the `isMinimized` flag; minimized windows
    ///    have no live window-server surface. Cheap, before any SCK work.
    /// 2. **Absent correlation** — no matching `SCWindow` (other-Space / not shareable).
    /// 3. **Capture** — `SCScreenshotManager.captureImage`; a throw is treated as "no surface".
    /// 4. **Degenerate-frame guard** — minimized/other-Space windows can return a *non-nil*
    ///    blank/black `CGImage`, not merely throw. A conservative
    ///    uniform-frame check rejects only truly all-black / fully-transparent frames, so a
    ///    genuinely occluded window (real, non-uniform content) always passes.
    ///
    /// `targetSize` is the tile's minimum pixel size. Cover it without shrinking either axis
    /// below the rendered tile; the view crops excess content from the top-leading edge.
    /// `windowID` is resolved ONCE by the caller (for the cache key) and threaded in here, so we
    /// don't call the `_AXUIElementGetWindow` AX IPC a second time per window per pass (perf).
    func capture(_ window: ChromeWindow, windowID wid: CGWindowID, targetSize: CGSize) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        // Gate 1 — minimized (no SCK work needed).
        if window.isMinimized {
            Self.log.debug("capture: skip minimized pid=\(window.pid, privacy: .public)")
            return nil
        }

        // Gate 2 — absent correlation (no matching SCWindow: other-Space / not shareable / no surface).
        guard let scWindow = windowsByID[wid] else {
            Self.log.debug("capture: no SCWindow pid=\(window.pid, privacy: .public)")
            return nil
        }

        // Gate 3 — capture.
        let (pixelWidth, pixelHeight) = Self.coveringPixelSize(
            source: scWindow.frame.size, target: targetSize
        )
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.showsCursor = false

        // Gate 3 — capture. `SCScreenshotManager.captureImage` throws "Failed to start stream due to
        // audio/video capture failure" for a window with no live window-server surface (minimized /
        // on another Space / not currently composited) — a retry can't conjure a surface, so we treat
        // a throw as "no surface" and fall back to the last-known cached frame (the "Last seen"
        // state). Windows on the active Space with a live surface capture fresh.
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config
            )
        } catch {
            Self.log.debug(
                "capture: SCK threw for pid=\(window.pid, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
        // Gate 4 — degenerate-frame guard.
        if Self.isUniformFrame(image) {
            Self.log.debug(
                "capture: rejected blank/uniform frame for pid=\(window.pid, privacy: .public) (treat as no surface)"
            )
            return nil
        }

        Self.log.debug(
            "capture: ok pid=\(window.pid, privacy: .public) \(image.width, privacy: .public)x\(image.height, privacy: .public)"
        )
        return image
    }

    // MARK: - Helpers

    /// Aspect-fill coverage prevents narrow or wide windows being upscaled after capture.
    static func coveringPixelSize(source: CGSize, target: CGSize) -> (Int, Int) {
        guard source.width > 0, source.height > 0, target.width > 0, target.height > 0 else {
            return (max(1, Int(target.width.rounded())), max(1, Int(target.height.rounded())))
        }
        let scale = max(target.width / source.width, target.height / source.height)
        let w = max(1, Int(ceil(source.width * scale)))
        let h = max(1, Int(ceil(source.height * scale)))
        return (w, h)
    }

    /// Conservative blank-frame detector. Downsamples the
    /// image into an 8×8 RGBA buffer and reports `true` only when the frame is effectively
    /// **fully transparent** or **uniformly near-black with near-zero luminance variance** —
    /// the signatures of a minimized / other-Space window that returned a non-nil black
    /// `CGImage`. A real occluded capture has genuine UI content (non-zero variance and/or a
    /// non-black mean), so it is never rejected. A uniformly *white* or colored page is also
    /// left alone — only the black/transparent "no surface" case is dropped.
    static func isUniformFrame(_ image: CGImage) -> Bool {
        let side = 8
        let bytesPerPixel = 4
        let bytesPerRow = side * bytesPerPixel
        var buffer = [UInt8](repeating: 0, count: side * side * bytesPerPixel)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: colorSpace, bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        // If we can't even inspect it, do NOT reject (conservative — keep the frame).
        guard drawn else { return false }

        var maxAlpha: UInt8 = 0
        var lumas = [Double]()
        lumas.reserveCapacity(side * side)
        for i in stride(from: 0, to: buffer.count, by: bytesPerPixel) {
            let r = Double(buffer[i])
            let g = Double(buffer[i + 1])
            let b = Double(buffer[i + 2])
            maxAlpha = max(maxAlpha, buffer[i + 3])
            lumas.append(0.299 * r + 0.587 * g + 0.114 * b)
        }

        // Fully transparent → no surface.
        if maxAlpha < 4 { return true }

        let mean = lumas.reduce(0, +) / Double(lumas.count)
        let variance = lumas.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(lumas.count)
        let nearBlack = mean < 4.0
        let lowVariance = variance < 2.0
        return nearBlack && lowVariance
    }
}
