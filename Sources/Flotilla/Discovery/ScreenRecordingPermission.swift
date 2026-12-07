import CoreGraphics
import Foundation

/// Thin wrapper over the macOS Screen Recording TCC gate — the **second** grant
/// Flotilla needs, one layer down from Accessibility.
///
/// Accessibility (see `AccessibilityPermission`) covers discovery + raise; Screen
/// Recording is what ScreenCaptureKit requires to capture per-window thumbnails.
/// Without it, `SCShareableContent` comes back empty/limited and every capture is
/// blank — so the whole thumbnail path degrades to placeholders while labels and
/// raise keep working. No entitlement or Info.plist
/// key enables this; a directly-distributed (non-sandboxed) app just has to appear
/// in System Settings → Privacy & Security → Screen Recording and be toggled on.
///
/// Both C functions live in CoreGraphics — **no** `import ScreenCaptureKit` needed
/// here.
enum ScreenRecordingPermission {
    /// Non-prompting check — the analogue of `AXIsProcessTrusted()` for Screen
    /// Recording. Cheap; safe to call on every menu-open / activation to recognize
    /// the granted state after the user returns from System Settings or relaunches.
    static func isGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Prompting request — the analogue of `AXIsProcessTrustedWithOptions([prompt:true])`.
    /// Opens System Settings → Privacy & Security → Screen Recording and adds
    /// Flotilla to the list.
    ///
    /// **Relaunch gotcha (load-bearing):** unlike Accessibility, a Screen Recording
    /// grant does **not** take effect in the already-running process — the TCC
    /// change only applies after the app is **relaunched**. This is the exact
    /// behavior seen in the Hammerspoon prototype: the toggle flips, but captures
    /// stay blank until the next launch. The UI must therefore explicitly guide
    /// "grant, then relaunch Flotilla" rather than implying a live re-check will
    /// pick it up.
    ///
    /// Returns the current grant state at call time (usually `false` on first run,
    /// because the toggle — and the required relaunch — happen after this returns).
    @discardableResult
    static func request() -> Bool {
        CGRequestScreenCaptureAccess()
    }
}
