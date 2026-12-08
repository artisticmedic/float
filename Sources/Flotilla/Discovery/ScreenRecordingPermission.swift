import CoreGraphics
import ScreenCaptureKit

/// The Screen Recording grant, which ScreenCaptureKit needs for thumbnails. Without it the
/// cards are text only; listing and raising windows keep working.
///
/// A grant only reaches a process that starts after it, so the running app has to be
/// relaunched once the switch is on.
enum ScreenRecordingPermission {
    /// Doesn't prompt, so it's safe to call on every activation.
    static func isGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Asks macOS to add Flotilla to the Screen & System Audio Recording list and, the first
    /// time, to show its prompt. On macOS 27.2 `CGRequestScreenCaptureAccess` alone left
    /// Flotilla out of the list, so a ScreenCaptureKit request follows it. Call this only from
    /// a click: ScreenCaptureKit can show the system prompt. Returns what happened, for the log.
    static func request() async -> String {
        if CGRequestScreenCaptureAccess() { return "Core Graphics reports access" }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return "Core Graphics refused; ScreenCaptureKit listed \(content.windows.count) windows"
        } catch {
            let failure = error as NSError
            return "Core Graphics refused; ScreenCaptureKit returned \(failure.domain) \(failure.code)"
        }
    }
}
