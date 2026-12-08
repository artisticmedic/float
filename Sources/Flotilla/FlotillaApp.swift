import AppKit
import Carbon.HIToolbox
import os.log
import SwiftUI

/// Application delegate — owns the single `AppCoordinator` + `PermissionModel` and
/// routes the `flotilla://` URL scheme into the live process.
///
/// `application(_:open:)` is the reliable URL entry point for an `LSUIElement`
/// menu-bar app: unlike SwiftUI's `.onOpenURL` (which needs an instantiated view
/// in the hierarchy — the MenuBarExtra menu only exists while open), the delegate
/// callback fires whenever the running process receives a `flotilla://…` open.
/// It must NOT call `NSApp.activate()` — summon is non-activating.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator: AppCoordinator
    let permission = PermissionModel()
    let hotKeySettings = HotKeySettings()
    @MainActor private lazy var firstRun = FirstRunController(permission: permission, hotKeys: hotKeySettings)

    /// Native global commands, configured from persisted user preferences.
    private lazy var showFleetHotKey = GlobalHotKey(
        command: .showFleet,
        shortcut: hotKeySettings.shortcut(for: .showFleet)
    )
    private lazy var recentChromeHotKey = GlobalHotKey(
        command: .jumpToRecentChrome,
        shortcut: hotKeySettings.shortcut(for: .jumpToRecentChrome)
    )

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "app")

    override init() {
        self.coordinator = AppCoordinator()
        super.init()
        coordinator.permission = permission
    }

    /// Register both configurable native commands once the app has launched.
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Bound EVERY AX cross-process call for this process up front (AltTab's model):
        // set the messaging timeout on the system-wide element so freshly-created element
        // refs inherit the bound and one wedged/STOP'd Chrome can never sit at the ~6s
        // system default. Per-element timeouts in RaiseEngine/ChromeEnumerator add to this.
        RaiseEngine.installProcessWideMessagingTimeout()

        showFleetHotKey.onFire = { [weak self] in
            guard let self else { return }
            let source = NSWorkspace.shared.frontmostApplication
            self.log.info("show-fleet command — source=\(source?.bundleIdentifier ?? "nil", privacy: .public)")
            MainActor.assumeIsolated { self.firstRun.shortcutFired() }
            self.coordinator.toggle(source: source)
        }
        recentChromeHotKey.onFire = { [weak self] in
            self?.coordinator.jumpToRecentChrome()
        }
        _ = showFleetHotKey.register()
        _ = recentChromeHotKey.register()

        // A settings edit updates the live Carbon registration first. `GlobalHotKey`
        // restores its previous chord when macOS rejects the replacement.
        hotKeySettings.onShortcutChange = { [weak self] command, shortcut in
            guard let self else { return false }
            switch command {
            case .showFleet: return self.showFleetHotKey.updateShortcut(shortcut)
            case .jumpToRecentChrome: return self.recentChromeHotKey.updateShortcut(shortcut)
            }
        }

        // Begin tracking most-recently-visited Chrome (event-driven app-activation observer;
        // idle-cheap — wakes only on app switches). The snapshot hook is installed FIRST so the
        // seed activation (a Chrome already frontmost at launch) also leaves a cached frame.
        coordinator.startLaneSnapshots()
        coordinator.activationTracker.start()

        // Rehydrate last session's thumbnails from disk (off-main). Without this a restart shows a
        // grid of empty wells until every lane has been visited again — lanes can only be captured
        // while frontmost, so there is no way to rebuild the grid on demand.
        let thumbnailStore = coordinator.overlayController.thumbnailStore
        Task { await thumbnailStore.loadFromDisk() }

        firstRun.showIfNeeded()

        #if DEBUG
        // One-shot proof of the fixed-slot invariants (reuse / lowest-free / gap-gc /
        // restart-persistence) against isolated UserDefaults suites — see Console/stdout
        // category `slots`. Never touches real user state.
        SlotStore.debugSelfCheck()

        // The menu-bar menu can't be scripted, so FLOTILLA_SELFTEST=normal|slps at launch
        // runs the raise self-test instead.
        if let mode = ProcessInfo.processInfo.environment["FLOTILLA_SELFTEST"] {
            coordinator.runRaiseSelfTest(trials: 5, slpsOnly: mode == "slps")
        }
        #endif
    }

    /// Tear down both Carbon registrations explicitly on quit.
    func applicationWillTerminate(_ notification: Notification) {
        showFleetHotKey.unregister()
        recentChromeHotKey.unregister()
        coordinator.activationTracker.stop()
        coordinator.laneSnapshotter.stop()
    }

    /// Re-check Accessibility trust whenever Flotilla becomes active. For an
    /// `LSUIElement` app "becoming active" is exactly clicking the menu-bar icon /
    /// returning from System Settings, so this is the natural place to recognize a
    /// freshly-granted state and refresh the "Grant Accessibility…" affordance.
    func applicationDidBecomeActive(_ notification: Notification) {
        permission.refresh()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            log.info("onOpenURL reached — url=\(url.absoluteString, privacy: .public)")
            // Capture who was frontmost BEFORE showing anything — that app is the
            // raise handoff target consumed downstream.
            let source = NSWorkspace.shared.frontmostApplication
            if url.host == "show" {
                coordinator.summon(source: source)
            } else if url.host == "recent" {
                coordinator.jumpToRecentChrome()
            }
        }
    }
}

/// The MenuBarExtra menu content, split into its own `View` so it observes
/// `PermissionModel` and rebuilds when trust changes (adding/removing the
/// "Grant Accessibility…" affordance in step with the real TCC state).
private struct FleetMenu: View {
    let coordinator: AppCoordinator
    @ObservedObject var permission: PermissionModel
    @ObservedObject var hotKeys: HotKeySettings

    var body: some View {
        if !permission.isTrusted {
            Text("Accessibility not granted — Flotilla can't see Chrome windows.")
            Button("Grant Accessibility…") {
                permission.requestTrust()
            }
            Text("Grant in System Settings. Flotilla picks it up without a relaunch.")
            Divider()
        }

        // Independent of the Accessibility block above so each affordance appears /
        // disappears on its own grant. Screen Recording only gates thumbnails: with
        // it denied, discovery + labels + raise still work and every cell falls back
        // to the placeholder. Unlike Accessibility, the grant takes effect
        // only after a relaunch — hence the explicit relaunch guidance.
        if !permission.screenRecordingGranted {
            Text("Screen Recording not granted — cells show placeholders, raise still works.")
            Button("Grant Screen Recording…") {
                permission.requestScreenRecording()
            }
            Text("Grant in System Settings, then relaunch Flotilla.")
            Divider()
        }

        // The key equivalents mirror the user's global chords so the menu documents them;
        // the Carbon hot keys, not these, are what fire outside the menu.
        Button("Show Fleet") {
            coordinator.summon(source: NSWorkspace.shared.frontmostApplication)
        }
        .keyboardShortcut(hotKeys.shortcut(for: .showFleet).menuShortcut)

        Button("Jump to Recent Chrome") {
            coordinator.jumpToRecentChrome()
        }
        .keyboardShortcut(hotKeys.shortcut(for: .jumpToRecentChrome).menuShortcut)

        Button("Reload") {
            coordinator.reload()
        }

        // Forget every remembered slot position (persisted worktree + session pid maps) and
        // lay the fleet out fresh. Renames/notes/status labels are NOT touched.
        Button("Reset Grid Order") {
            coordinator.resetSlotOrder()
        }

        SettingsLink {
            Text("Keyboard Shortcuts…")
        }

        #if DEBUG
        Divider()

        // Raise-reliability harness: raises every Chrome window five times (un-minimizing
        // and switching Spaces) and logs a per-window success rate.
        Button("Run Raise Self-Test") {
            coordinator.runRaiseSelfTest(trials: 5)
        }

        Button("Run Raise Self-Test (SLPS Only)") {
            coordinator.runRaiseSelfTest(trials: 5, slpsOnly: true)
        }

        Button("Raise First Window (debug)") {
            coordinator.debugRaiseFirstWindow()
        }
        #endif

        Divider()

        Button("About Flotilla") {
            NSApplication.shared.activate()
            NSApplication.shared.orderFrontStandardAboutPanel(options: [
                .applicationName: "Tim's Fantastically Fabulous Fleet Flotilla",
            ])
        }

        Button("Quit Flotilla") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

enum MenuBarIcon {
    static let systemName = "square.grid.3x3"
}

/// Menu-bar-only (`LSUIElement`) entry point. Provides the permission affordance
/// (when untrusted) plus Show Fleet / Reload / Quit.
@main
struct FlotillaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Flotilla", systemImage: MenuBarIcon.systemName) {
            FleetMenu(
                coordinator: appDelegate.coordinator,
                permission: appDelegate.permission,
                hotKeys: appDelegate.hotKeySettings
            )
        }

        Settings {
            KeyboardShortcutSettingsView(settings: appDelegate.hotKeySettings)
        }
    }
}

private extension HotKeyShortcut {
    /// The chord as a SwiftUI key equivalent, for display in the menu. Nil for keys a menu
    /// can't show as a single character (arrows, F-keys, Space), which then show no hint.
    var menuShortcut: KeyboardShortcut? {
        guard keyLabel.count == 1, let character = keyLabel.lowercased().first else { return nil }
        var flags: SwiftUI.EventModifiers = []
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: flags)
    }
}
