import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os.log

/// Per-pid Accessibility enumeration of every standard Chrome browser window.
///
/// The fleet case works in our favor: each `--user-data-dir` Chrome launch is a
/// **separate OS process with the same bundle id**. So we
/// iterate *all* matching `NSRunningApplication`s (never dedupe by bundle id),
/// and per pid walk `kAXWindowsAttribute`. The result feeds `AppCoordinator.windows`.
///
/// AX is synchronous cross-process IPC — a busy/hung Chrome will block the caller.
/// Two defenses live here: the caller runs `enumerate()` off the main thread,
/// and this code sets `AXUIElementSetMessagingTimeout` on every per-pid app element
/// **before** reading its attributes, so one stuck instance bounds (rather than
/// hangs) the whole pass.
enum ChromeEnumerator {
    /// Per-pid AX messaging timeout. One frozen Chrome then costs at most ~this
    /// (times the number of attribute reads for that pid), not an unbounded hang.
    static let messagingTimeout: Float = 0.25

    /// Bundle-id prefixes of the browsers the fleet runs on. Prefix match catches
    /// stable/canary/beta/dev and app-mode (`com.google.Chrome.app.<hash>`) variants;
    /// exact equality would miss `--app=` / PWA windows. Chrome for Testing —
    /// what chrome-devtools-mcp launches lanes in — spells its id in lowercase, so it
    /// needs its own entry.
    private static let bundlePrefixes = ["com.google.Chrome", "com.google.chrome.for.testing"]

    static func isFleetBrowser(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return bundlePrefixes.contains { bundleIdentifier.hasPrefix($0) }
    }

    private static func fallbackBrowserName(for bundleIdentifier: String?) -> String {
        guard let bundleIdentifier else { return "" }
        if bundleIdentifier.hasPrefix("com.google.chrome.for.testing") { return "Google Chrome for Testing" }
        if bundleIdentifier.hasPrefix("com.google.Chrome.canary") { return "Google Chrome Canary" }
        if bundleIdentifier.hasPrefix("com.google.Chrome.beta") { return "Google Chrome Beta" }
        if bundleIdentifier.hasPrefix("com.google.Chrome.dev") { return "Google Chrome Dev" }
        if bundleIdentifier.hasPrefix("com.google.Chrome") { return "Google Chrome" }
        return ""
    }

    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "enumerator")

    /// Enumerate every standard Chrome window across all Chrome pids.
    ///
    /// Synchronous and blocking — **call off the main thread** (the caller uses
    /// `Task.detached`). Trust is assumed to have been checked by the caller;
    /// without Accessibility the AX reads simply return nothing.
    ///
    /// - Returns: one `ChromeWindow` per standard (`kAXStandardWindowSubrole`)
    ///   window, each carrying its per-pid `appElement` (reused by RaiseEngine)
    ///   and `axWindow`, in a session-stable order (pid, then AX window
    ///   order) with a 0-based `slotIndex`.
    /// - Parameter pid: when non-nil, enumerate only that Chrome instance (used by
    ///   `LaneSnapshotter`, which snapshots one lane on activation and must not walk the
    ///   whole fleet's AX trees to do it).
    static func enumerate(pid pidFilter: pid_t? = nil) -> [ChromeWindow] {
        let start = DispatchTime.now()

        let chromeApps = NSWorkspace.shared.runningApplications.filter {
            isFleetBrowser($0.bundleIdentifier)
                && $0.activationPolicy == .regular
                && (pidFilter == nil || $0.processIdentifier == pidFilter)
        }

        var windows: [ChromeWindow] = []
        var slot = 0

        for app in chromeApps {
            let pid = app.processIdentifier
            let browserName = app.localizedName?.trimmedNonEmpty
                ?? fallbackBrowserName(for: app.bundleIdentifier)
            let appEl = AXUIElementCreateApplication(pid)

            // Bound this pid's IPC BEFORE any attribute read.
            AXUIElementSetMessagingTimeout(appEl, messagingTimeout)

            guard let axWindows = copyWindows(appEl) else { continue }

            for axWindow in axWindows {
                // Bound THIS window ref's IPC before any attribute read. `axWindow` is a
                // freshly-created element (pulled from kAXWindowsAttribute), distinct from
                // `appEl`; the per-pid timeout above does not transfer to it. The process-wide
                // system-wide default (RaiseEngine.installProcessWideMessagingTimeout) also
                // covers it, but set it explicitly so the role/subrole/title/position/size/
                // minimized reads stay bounded even without the startup install.
                AXUIElementSetMessagingTimeout(axWindow, messagingTimeout)

                // Keep only real browser windows: standard role + subrole. This
                // drops panels, popovers, sheets, and other non-window AX elements.
                guard copyString(axWindow, kAXRoleAttribute) == (kAXWindowRole as String),
                      copyString(axWindow, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String)
                else { continue }

                let title = copyString(axWindow, kAXTitleAttribute) ?? ""
                let position = copyPoint(axWindow, kAXPositionAttribute) ?? .zero
                let size = copySize(axWindow, kAXSizeAttribute) ?? .zero
                let isMinimized = copyBool(axWindow, kAXMinimizedAttribute) ?? false

                windows.append(
                    ChromeWindow(
                        pid: pid,
                        appElement: appEl,
                        axWindow: axWindow,
                        title: title,
                        browserName: browserName,
                        frame: CGRect(origin: position, size: size),
                        isMinimized: isMinimized,
                        slotIndex: slot
                    )
                )
                slot += 1
            }
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        let scope = pidFilter == nil ? "fleet" : "pid"
        log.info("enumerate — scope=\(scope, privacy: .public) pids=\(chromeApps.count, privacy: .public) windows=\(windows.count, privacy: .public) elapsed=\(elapsedMs, format: .fixed(precision: 1), privacy: .public)ms")

        return windows
    }

    /// Return the focused (then main) standard window for one Chrome instance.
    /// Falls back to the first enumerated browser window when Chrome exposes neither
    /// attribute. This is the direct-jump counterpart to the overlay's user selection.
    /// Synchronous AX IPC — call off the main thread.
    static func mostRelevantWindow(pid: pid_t) -> ChromeWindow? {
        let windows = enumerate(pid: pid)
        guard let first = windows.first else { return nil }

        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard let preferred = copyElement(first.appElement, attribute) else { continue }
            if let match = windows.first(where: { CFEqual($0.axWindow, preferred) }) {
                return match
            }
        }
        return first
    }

    // MARK: - AX attribute helpers

    /// Copy `kAXWindowsAttribute` as `[AXUIElement]`.
    private static func copyWindows(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? [AXUIElement]
    }

    private static func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func copyBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return (value as? Bool)
    }

    private static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Extract a `CGPoint` from an `AXValue` of type `kAXValueCGPointType`
    /// (top-left origin, global coordinates).
    private static func copyPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let axValue = value, CFGetTypeID(axValue) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    /// Extract a `CGSize` from an `AXValue` of type `kAXValueCGSizeType`.
    private static func copySize(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let axValue = value, CFGetTypeID(axValue) == AXValueGetTypeID()
        else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue as! AXValue, .cgSize, &size) else { return nil }
        return size
    }
}
