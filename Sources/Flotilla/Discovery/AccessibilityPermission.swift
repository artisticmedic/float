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

/// Both grants, observed by the menu and the setup window. `refresh()` runs on every
/// activation (clicking the menu-bar icon, coming back from System Settings). Accessibility
/// shows up live; Screen Recording only after a relaunch.
final class PermissionModel: ObservableObject {
    enum ScreenRecordingRequest { case notAsked, asking, asked }

    @Published private(set) var isTrusted: Bool
    @Published private(set) var screenRecordingGranted: Bool
    /// Once asked, the switch may already be on in System Settings, but this process can't
    /// see it, so the UI offers Settings and a relaunch from then on.
    @Published private(set) var screenRecordingRequest = ScreenRecordingRequest.notAsked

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

    /// Asks for Screen Recording without opening System Settings, so a system prompt isn't
    /// buried under it. Settings stays one click away in the UI the whole time.
    @MainActor
    func requestScreenRecording() {
        guard !screenRecordingGranted, screenRecordingRequest != .asking else { return }
        screenRecordingRequest = .asking
        log.info("requesting screen recording")
        Task { @MainActor in
            let outcome = await ScreenRecordingPermission.request()
            log.info("screen recording request: \(outcome, privacy: .public)")
            refresh()
            screenRecordingRequest = .asked
        }
    }

    /// Someone who switches Flotilla on from here still needs the relaunch, so this counts
    /// as asking too.
    @MainActor
    func openScreenRecordingSettings() {
        if screenRecordingRequest == .notAsked { screenRecordingRequest = .asked }
        Self.openPrivacyPane("Privacy_ScreenCapture")
    }

    private static func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }
}
