import AppKit
import ApplicationServices
import Combine
import Foundation
import os.log

/// Thin wrapper over the macOS Accessibility (AX) TCC gate.
///
/// Flotilla's entire discovery + raise floor is cross-process AX IPC, which the
/// system refuses until the app is trusted in
/// System Settings → Privacy & Security → Accessibility. No entitlement or
/// Info.plist key enables this — a directly-distributed (non-sandboxed) app simply
/// has to appear in that list and be toggled on by the user. The grant persists
/// across rebuilds only because the app is signed with one stable identity;
/// an ad-hoc/unsigned build would re-prompt every launch.
enum AccessibilityPermission {
    /// Non-prompting check. Cheap; safe to call on every menu-open / activation to
    /// recognize the granted state after the user returns from System Settings or
    /// relaunches.
    static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Prompting check. Passing `kAXTrustedCheckOptionPrompt = true` adds Flotilla to
    /// System Settings → Privacy & Security → Accessibility. On macOS 27.2 it shows no
    /// prompt and opens nothing, so `PermissionModel` opens the pane itself.
    ///
    /// Returns the current trust state at call time (usually `false` on first run,
    /// because the toggle happens after this returns).
    @discardableResult
    static func requestTrust() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}

/// Observable trust state for the menu bar UI — the single source of truth for
/// **both** TCC grants Flotilla needs (Accessibility + Screen Recording).
///
/// There is exactly one `PermissionModel` (owned by `AppDelegate`, observed by
/// `FleetMenu`); it publishes both grants so the menu can show each affordance
/// independently. The `MenuBarExtra` menu content rebuilds whenever either
/// `@Published` value changes, so the "Grant Accessibility…" / "Grant Screen
/// Recording…" affordances appear/disappear in step with the real TCC state.
/// `refresh()` is invoked on app activation (which, for an `LSUIElement` app, is
/// what happens when the user clicks the menu-bar icon) and after the user returns
/// from System Settings, so a freshly-granted state is recognized without a manual
/// poll.
///
/// Note the asymmetry: an Accessibility grant is picked up live by `refresh()`,
/// but a Screen Recording grant only takes effect after a **relaunch** (see
/// `ScreenRecordingPermission.request()`), so `screenRecordingGranted` typically
/// stays `false` until the next launch even after the user toggles it.
final class PermissionModel: ObservableObject {
    @Published private(set) var isTrusted: Bool
    @Published private(set) var screenRecordingGranted: Bool

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "permission")

    init() {
        self.isTrusted = AccessibilityPermission.isTrusted()
        self.screenRecordingGranted = ScreenRecordingPermission.isGranted()
    }

    /// Re-read the live TCC state for **both** grants and publish each if it changed.
    func refresh() {
        let currentTrust = AccessibilityPermission.isTrusted()
        if currentTrust != isTrusted {
            log.info("accessibility trust changed — trusted=\(currentTrust, privacy: .public)")
            isTrusted = currentTrust
        }

        let currentScreen = ScreenRecordingPermission.isGranted()
        if currentScreen != screenRecordingGranted {
            log.info("screen recording grant changed — granted=\(currentScreen, privacy: .public)")
            screenRecordingGranted = currentScreen
        }
    }

    /// Open the System Settings Accessibility pane and add Flotilla to the list.
    func requestTrust() {
        log.info("requesting accessibility trust (opens System Settings)")
        AccessibilityPermission.requestTrust()
        Self.openPrivacyPane("Privacy_Accessibility")
        // Re-check immediately; the user usually toggles the switch a moment later,
        // at which point `refresh()` on the next activation picks it up.
        refresh()
    }

    /// Open the System Settings Screen Recording pane and add Flotilla to the list.
    ///
    /// Mirrors `requestTrust()`, but note the grant will **not** apply until the app
    /// is relaunched — the menu copy guides the user to relaunch, and `refresh()`
    /// here only re-reads the (still-`false`) state for consistency.
    func requestScreenRecording() {
        log.info("requesting screen recording grant (opens System Settings; takes effect after relaunch)")
        ScreenRecordingPermission.request()
        Self.openPrivacyPane("Privacy_ScreenCapture")
        refresh()
    }

    private static func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }
}
