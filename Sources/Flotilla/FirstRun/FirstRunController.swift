import AppKit
import Combine
import os.log
import SwiftUI

@MainActor
final class FirstRunModel: ObservableObject {
    enum Page { case checklist, tryIt }

    @Published var page: Page = .checklist
    /// Set once Open Settings was clicked for Screen Recording. The running process can't see
    /// that grant, so from then on the row offers a relaunch instead.
    @Published var screenRecordingRequested = false
    @Published var shortcutWorked = false
}

/// The setup window. It opens at launch while Accessibility is off, and at every launch
/// after that until it is closed, so a relaunch for Screen Recording (ours, or the one
/// System Settings offers) brings it back.
@MainActor
final class FirstRunController: NSObject, NSWindowDelegate {
    private static let unfinishedKey = "FirstRun.unfinished"

    private let permission: PermissionModel
    private let hotKeys: HotKeySettings
    private var model = FirstRunModel()
    private var window: NSWindow?
    private var poll: Timer?
    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "first-run")

    init(permission: PermissionModel, hotKeys: HotKeySettings) {
        self.permission = permission
        self.hotKeys = hotKeys
    }

    func showIfNeeded() {
        let unfinished = UserDefaults.standard.bool(forKey: Self.unfinishedKey)
        guard !permission.isTrusted || unfinished else { return }
        show()
    }

    func show() {
        UserDefaults.standard.set(true, forKey: Self.unfinishedKey)
        let window = self.window ?? makeWindow()
        self.window = window
        // A menu-bar app has no Dock icon or ⌘-Tab entry, so the window would be lost behind
        // System Settings. It gets both for as long as it is open.
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        // A menu-bar app isn't activated at launch, and `activate()` is refused even after a
        // double-click (checked on macOS 27.2). Only the deprecated form brings the window forward.
        DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
        startPolling()
    }

    /// The show-fleet shortcut fired. On the last page that is the user trying it, which
    /// finishes setup even if they never come back to click Done.
    func shortcutFired() {
        guard window?.isVisible == true, model.page == .tryIt else { return }
        model.shortcutWorked = true
        UserDefaults.standard.set(false, forKey: Self.unfinishedKey)
    }

    /// Quitting closes the window too, so only a close the user asks for (the close button,
    /// ⌘W, Later, Done) counts as finishing.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        UserDefaults.standard.set(false, forKey: Self.unfinishedKey)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        poll?.invalidate()
        poll = nil
        window = nil
        model = FirstRunModel()
        NSApp.setActivationPolicy(.accessory)
    }

    private func makeWindow() -> NSWindow {
        let view = FirstRunView(
            model: model,
            permission: permission,
            hotKeys: hotKeys,
            actions: FirstRunActions(
                openAccessibility: { [weak self] in self?.permission.requestTrust() },
                openScreenRecording: { [weak self] in self?.openScreenRecording() },
                relaunch: { [weak self] in self?.relaunch() },
                close: { [weak self] in self?.window?.performClose(nil) }
            )
        )
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Set Up Flotilla"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(host.view.fittingSize)
        window.center()
        return window
    }

    /// Accessibility flips live, so the rows follow System Settings while the window is open.
    private func startPolling() {
        guard poll == nil else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.permission.refresh() }
        }
    }

    private func openScreenRecording() {
        permission.requestScreenRecording()
        model.screenRecordingRequested = true
    }

    private func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [
            "-c",
            "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open \"$0\"",
            Bundle.main.bundlePath,
        ]
        do {
            try task.run()
        } catch {
            log.error("relaunch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        NSApp.terminate(nil)
    }
}
