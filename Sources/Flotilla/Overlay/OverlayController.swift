import AppKit
import Combine
import os.log
import SwiftUI

/// Owns the single `OverlayPanel`, drives its content from the coordinator's current
/// fleet, and manages the summon/dismiss lifecycle + the Esc key monitor.
///
/// All methods here touch AppKit (`NSPanel`, `NSHostingView`, `NSEvent` monitor) and
/// therefore must run on the **main thread**. `AppCoordinator` calls them from inside
/// its `MainActor.run` hop after off-main enumeration, so that invariant holds.
final class OverlayController {
    /// The app that was frontmost when the overlay was summoned. Captured before the
    /// panel takes key focus so raise can hand focus to the correct app.
    private(set) var capturedFrontmost: NSRunningApplication?

    /// Back-reference to read the current `windows` when (re)building the grid. Weak:
    /// the coordinator owns this controller.
    private weak var coordinator: AppCoordinator?

    private var panel: OverlayPanel?
    private var escMonitor: Any?
    private var appFocusObserver: NSObjectProtocol?
    private var workspaceFocusObserver: NSObjectProtocol?
    private var keyFocusObserver: NSObjectProtocol?

    /// Session-lived thumbnail store. Owned **here** (not in the SwiftUI view) so
    /// its pid+CGWindowID frame cache survives across summons: `reset()` clears the
    /// view-facing states each summon but preserves cached frames, so a window that is
    /// minimized / on another Space degrades to its last-known frame instead of a bare
    /// placeholder. Holding `NSImage`s in RAM costs no CPU while idle.
    let thumbnailStore = ThumbnailStore()

    /// Each pass owns its engine so a previous dismiss cannot tear down a new pass's map.
    private var captureTask: Task<Void, Never>?

    private var session = OverlaySession()
    var isOpening: Bool { session.isOpening }

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "overlay")

    var isVisible: Bool { panel?.isVisible ?? false }

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    /// Mark that a summon has started (before the async enumeration). Called by
    /// `AppCoordinator.summon` so `isOpening` is true across the open latency.
    func beginOpen() -> UUID { session.begin() }

    /// Summon the overlay for the given handoff source. Stores `source`, sizes the
    /// panel to the main screen, hosts a fresh `GridOverlayView`, installs the Esc
    /// monitor, and makes the panel key **without** activating the app (never
    /// call `NSApp.activate()` here).
    @discardableResult
    func show(source: NSRunningApplication?, request: UUID) -> Bool {
        guard session.present(request) else {
            log.info("overlay show skipped — request=\(request.uuidString, privacy: .public) open abandoned during enumerate")
            return false
        }
        capturedFrontmost = source

        let panel = ensurePanel()
        if let frame = NSScreen.main?.frame {
            panel.setFrame(frame, display: true)
        }
        panel.contentView = NSHostingView(rootView: makeRootView())
        installEscMonitor()
        installFocusObservers()
        panel.makeKeyAndOrderFront(nil)

        log.info("overlay shown — request=\(request.uuidString, privacy: .public) source=\(source?.bundleIdentifier ?? "nil", privacy: .public) windows=\(self.coordinator?.windows.count ?? 0, privacy: .public) key=\(panel.isKeyWindow, privacy: .public)")

        // Captures fill the visible grid progressively; dismiss cancels this pass.
        startCapturePass(coordinator?.windows ?? [])
        return true
    }

    /// A reload gives windows fresh IDs and needs new thumbnail states; a reorder does not.
    func refreshContent(recapture: Bool = true) {
        guard isVisible else { return }
        log.info("overlay content refreshed — windows=\(self.coordinator?.windows.count ?? 0, privacy: .public) recapture=\(recapture, privacy: .public)")
        // Re-enumeration mints fresh `ChromeWindow.id`s, so the new cells have no state yet
        // (`states[id] ?? .loading` → perpetual spinner). Start a fresh capture pass so a
        // live reload fills thumbnails exactly like a summon does; the cache (keyed by the
        // stable pid+CGWindowID, not `id`) still lets unchanged windows resolve instantly.
        // A reorder (recapture:false) preserves window ids, so `states[id]` is still valid — skip
        // the capture pass entirely so cells don't flash to spinners (perf).
        if recapture {
            startCapturePass(coordinator?.windows ?? [])
        }
    }

    /// Dismiss the overlay with no side effects: order the panel out and remove the
    /// Esc monitor. Because the panel was only ever *key* (never activated the app),
    /// the previously-active app remains active — no focus is stolen.
    func dismiss(preservingDrafts: Bool = false) {
        removeEscMonitor()
        removeFocusObservers()
        captureTask?.cancel()
        captureTask = nil
        session.dismiss()
        // Only an unrequested app switch keeps drafts; explicit exits discard them.
        coordinator?.overlayEditState.dismiss(preservingDrafts: preservingDrafts)
        panel?.orderOut(nil)
        log.info("overlay dismissed — capture pass cancelled")
    }

    // MARK: - Raise

    /// Raise `window` to the front, then dismiss the overlay. This is the single seam
    /// both input methods funnel through — the number-key monitor and the cell
    /// click closure.
    ///
    /// - Passes `capturedFrontmost` (the summon-time frontmost app) as the
    ///   `handoffFrom:` source.
    /// - Runs `RaiseEngine.raise(_:handoffFrom:)` **off the main thread** (AX is
    ///   synchronous cross-process IPC; a hung Chrome must not freeze the overlay).
    /// - On the returned `RaiseResult`, hops back to the main actor and calls `dismiss()`
    ///   so focus lands on the raised window (the overlay was only ever *key*, never
    ///   activating).
    ///
    /// Must be called on the main thread.
    func raiseAndDismiss(_ window: ChromeWindow) {
        guard isVisible, let request = session.beginRaise(targetPid: window.pid) else { return }
        coordinator?.overlayEditState.dismiss(preservingDrafts: false)

        let source = capturedFrontmost
        log.info("raise picked — pid=\(window.pid, privacy: .public) title=\(window.title, privacy: .public) handoffFrom=\(source?.bundleIdentifier ?? "nil", privacy: .public)")

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = RaiseEngine.raise(window, handoffFrom: source)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.log.info("raise done — success=\(result.success, privacy: .public) path=\(result.path.rawValue, privacy: .public) frontmostPid=\(result.verifiedFrontmostPid, privacy: .public)")
                if self.session.completeRaise(request) {
                    self.log.info("overlay raise dismissal — request=\(request.uuidString, privacy: .public) targetPid=\(window.pid, privacy: .public)")
                    self.dismiss()
                } else if self.session.isPresented, self.isVisible, self.panel?.isKeyWindow == false,
                          NSApp.keyWindow == nil,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid {
                    // An older raise must not take keyboard focus from a newer explicit opening.
                    self.panel?.makeKey()
                }
            }
        }
    }

    // MARK: - Capture pass


    /// Start the one-shot progressive capture pass for `windows`.
    ///
    /// **Denied-permission degrade:** if Screen Recording is not granted, do **not**
    /// touch SCK. Instead `reset()` the store and explicitly resolve **every** window — a bare
    /// early-return would leave each cell at the default `.loading` and spin forever (the grid
    /// renders `states[id] ?? .loading`). `resolveUncapturable` shows the process's last saved
    /// frame when there is one, else `.placeholder`; labels + raise still work.
    ///
    /// **Granted path:** `reset()` (keeps the cache) then `setLoading` per window for an
    /// instant paint, then run the SCK work off the main thread, filling each cell on the
    /// `MainActor` as its capture completes. `Task.isCancelled` is checked between windows so
    /// a dismiss mid-pass stops promptly. Capture is per-summon only — no timer, no loop.
    private func startCapturePass(_ windows: [ChromeWindow]) {
        // Cancel any pass still running from a previous summon/reload before starting a new one.
        captureTask?.cancel()
        captureTask = nil

        guard ScreenRecordingPermission.isGranted() else {
            thumbnailStore.reset()
            for window in windows {
                // Resolve by **pid**: without Screen Recording we can't capture, and we must not
                // do the AX IPC that yields a CGWindowID on the main thread. The store
                // falls back to any frame it holds for that pid, so a revoked permission still
                // shows last-known snapshots rather than a grid of "No preview".
                thumbnailStore.resolveUncapturable(window.id, pid: window.pid)
            }
            log.info("capture pass skipped — Screen Recording not granted; \(windows.count, privacy: .public) cells → placeholder")
            return
        }

        thumbnailStore.reset()
        for window in windows {
            thumbnailStore.setLoading(window.id)
        }

        let targetSize = Self.captureTargetSize(count: windows.count)
        let engine = WindowCaptureEngine()
        let store = thumbnailStore
        let started = DispatchTime.now().uptimeNanoseconds

        captureTask = Task { [weak self] in
            var outcome = "failed"
            defer {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                let status = Task.isCancelled ? "cancelled" : outcome
                self?.log.info("thumbnail pass \(status, privacy: .public) — windows=\(windows.count, privacy: .public) elapsed=\(elapsed, format: .fixed(precision: 1), privacy: .public)ms")
                Task { await engine.teardown() }
            }
            // PHASE 1 — instant cache paint (parallel). Resolve each window's CGWindowID once and
            // immediately paint its last-known cached frame, so the grid populates from cache at once
            // (no serial left-to-right stagger) WITHOUT waiting on ScreenCaptureKit. A window with no
            // AX id can't correlate to an SCWindow → resolve it now (cache-or-placeholder). Collect
            // (window, wid) so Phase 2 reuses the AX id rather than resolving it a second time.
            let widPairs: [(ChromeWindow, CGWindowID)] = await withTaskGroup(
                of: (ChromeWindow, CGWindowID)?.self
            ) { group in
                for window in windows {
                    group.addTask {
                        if Task.isCancelled { return nil }
                        guard let wid = PrivateAPI.windowID(of: window.axWindow) else {
                            await MainActor.run {
                                guard !Task.isCancelled else { return }
                                store.resolveUncapturable(window.id, key: WindowKey(pid: window.pid, windowID: 0))
                            }
                            return nil
                        }
                        await MainActor.run {
                            guard !Task.isCancelled else { return }
                            store.applyCachedFrame(window.id, key: WindowKey(pid: window.pid, windowID: wid))
                        }
                        return (window, wid)
                    }
                }
                var out: [(ChromeWindow, CGWindowID)] = []
                for await pair in group { if let pair { out.append(pair) } }
                return out
            }
            if Task.isCancelled { return }
            let cachedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            self?.log.info("thumbnail cache ready — windows=\(windows.count, privacy: .public) elapsed=\(cachedMs, format: .fixed(precision: 1), privacy: .public)ms")

            // PHASE 2 — fresh captures (parallel) to upgrade cells whose window has a live surface.
            // The engine actor serializes the sync parts but lets the `SCScreenshotManager` awaits
            // overlap, so the fleet fills together instead of one-by-one. A shareable-content throw
            // means no fresh captures — every cell simply stays on its Phase-1 cache/placeholder.
            do {
                try await engine.refreshShareableContent()
            } catch {
                guard !Task.isCancelled else { return }
                self?.log.error("refreshShareableContent failed — cells stay on cache/placeholder: \(error.localizedDescription, privacy: .public)")
                for (window, wid) in widPairs {
                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        store.resolveUncapturable(window.id, key: WindowKey(pid: window.pid, windowID: wid))
                    }
                }
                return
            }

            await withTaskGroup(of: Void.self) { group in
                for (window, wid) in widPairs {
                    group.addTask {
                        if Task.isCancelled { return }
                        let key = WindowKey(pid: window.pid, windowID: wid)
                        let cgImage = await engine.capture(window, windowID: wid, targetSize: targetSize)
                        if Task.isCancelled { return }
                        if let cgImage {
                            await MainActor.run {
                                guard !Task.isCancelled else { return }
                                store.setImage(window.id, key: key, cgImage: cgImage)
                            }
                        } else {
                            // No live surface (minimized / other-Space / blank) → keep the Phase-1
                            // cached frame, or placeholder if none.
                            await MainActor.run {
                                guard !Task.isCancelled else { return }
                                store.resolveUncapturable(window.id, key: key)
                            }
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            outcome = "finished"
        }
    }

    /// Minimum pixels for the thumbnail tile, with 12% headroom. Main-thread only (NSScreen).
    static func captureTargetSize(count: Int) -> CGSize {
        let screen = NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2.0
        let frame = screen?.frame.size ?? CGSize(width: 1440, height: 900)
        let size = CGSize(width: frame.width, height: max(1, frame.height - GridOverlayView.menuBarHeight))
        let metrics = GridOverlayView.layout(count: max(count, 1), in: size)
        let tile = metrics.thumbnailSize
        return CGSize(
            width: ceil(tile.width * scale * 1.12),
            height: ceil(tile.height * scale * 1.12)
        )
    }

    // MARK: - Content

    @ViewBuilder
    private func makeRootView() -> some View {
        if let coordinator {
            OverlayContentView(
                content: ContentObserver(coordinator),
                store: thumbnailStore,
                onRaise: { [weak self] in self?.raiseAndDismiss($0) },
                onDismiss: { [weak self] in self?.dismiss() }
            )
        }
    }

    /// Observing the coordinator updates labels and slots without replacing the hosting view,
    /// preserving an in-progress drag or the editor's focus when attribution arrives.
    private struct OverlayContentView: View {
        @ObservedObject var content: ContentObserver
        let store: ThumbnailStore
        let onRaise: (ChromeWindow) -> Void
        let onDismiss: () -> Void

        var body: some View {
            if let coordinator = content.coordinator {
                GridOverlayView(
                    slots: coordinator.slots,
                    onRaise: onRaise,
                    onDismiss: onDismiss,
                    store: store,
                    metaStore: coordinator.metadataStore,
                    labelStore: coordinator.statusLabelStore,
                    editState: coordinator.overlayEditState,
                    onMove: { [weak coordinator] in coordinator?.move($0, toSlot: $1) },
                    mostRecentID: coordinator.mostRecentWindowID
                )
            }
        }
    }

    /// The panel observes its owner's changes without retaining the coordinator through the view.
    private final class ContentObserver: ObservableObject {
        weak var coordinator: AppCoordinator?
        let objectWillChange: ObservableObjectPublisher

        init(_ coordinator: AppCoordinator) {
            self.coordinator = coordinator
            objectWillChange = coordinator.objectWillChange
        }
    }

    private func ensurePanel() -> OverlayPanel {
        if let panel { return panel }
        let panel = OverlayPanel()
        self.panel = panel
        return panel
    }

    private func installFocusObservers() {
        guard appFocusObserver == nil else { return }
        appFocusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            self?.scheduleFocusCheck(event: .appResigned, activatedPid: nil)
        }
        workspaceFocusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            self?.scheduleFocusCheck(event: .workspaceActivated, activatedPid: app.processIdentifier)
        }
        // Diagnostics only: a panel's responder transition must not revive the rename regression.
        keyFocusObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            self?.scheduleFocusCheck(event: .panelResignedKey, activatedPid: nil)
        }
    }

    private func scheduleFocusCheck(event: OverlayFocusEvent, activatedPid: pid_t?) {
        guard let request = session.presentedID else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, let panel = self.panel else { return }
            self.log.info("overlay focus check — trigger=\(event.rawValue, privacy: .public) request=\(request.uuidString, privacy: .public) isActive=\(NSApp.isActive, privacy: .public) isKey=\(panel.isKeyWindow, privacy: .public) keyWindow=\(NSApp.keyWindow?.windowNumber ?? -1, privacy: .public) activatedPid=\(activatedPid ?? -1, privacy: .public)")
            guard self.session.dismissIfFocusLost(request, event: event, isKey: panel.isKeyWindow,
                      applicationHasKeyWindow: NSApp.keyWindow != nil, activatedPid: activatedPid)
            else { return }
            self.log.info("overlay focus dismissal — trigger=\(event.rawValue, privacy: .public) request=\(request.uuidString, privacy: .public) modal=\(self.coordinator?.overlayEditState.isModal ?? false, privacy: .public)")
            self.dismiss(preservingDrafts: true)
        }
    }

    private func removeFocusObservers() {
        if let appFocusObserver {
            NotificationCenter.default.removeObserver(appFocusObserver)
            self.appFocusObserver = nil
        }
        if let workspaceFocusObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceFocusObserver)
            self.workspaceFocusObserver = nil
        }
        if let keyFocusObserver {
            NotificationCenter.default.removeObserver(keyFocusObserver)
            self.keyFocusObserver = nil
        }
    }

    // MARK: - Esc key monitor

    /// Install a local `.keyDown` monitor. The monitor fires because the panel is key.
    ///
    /// - **Esc** (keyCode 53) → `dismiss()`, swallowed.
    /// - **Digits `1`-`9`** → raise the window at slot index `digit - 1` (the grid badges
    ///   each cell `number: slotIndex + 1`, so a digit maps 1:1 to its slot — slots are
    ///   dense). An out-of-range digit is a swallowed, logged no-op — it never
    ///   beeps, leaks through, or raises anything. The `1`-`9` range covers the first nine
    ///   slots; slots ≥ 9 are click-only.
    /// - Every other key passes through unchanged.
    ///
    /// Digits are read from `charactersIgnoringModifiers` (layout-independent, and also
    /// catches the numeric keypad) rather than raw keyCodes.
    private func installEscMonitor() {
        guard escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }

            // While an in-overlay modal (Edit Lane OR New Status) is open, defer to it. Digits must
            // reach the TextField (not raise a window), and Esc cancels the panel
            // rather than dismissing the overlay. Every other key passes straight through to the field.
            if let editState = self.coordinator?.overlayEditState, editState.isModal {
                if event.keyCode == 53 { // Esc → close whichever panel is open, keep the overlay up
                    editState.cancelTopmostModal()
                    return nil
                }
                return event
            }

            if event.keyCode == 53 { // Esc
                self.dismiss()
                return nil
            }

            // Digit 1-9 → raise the window at the corresponding slot index.
            if let chars = event.charactersIgnoringModifiers,
               chars.count == 1,
               let digit = Int(chars),
               (1...9).contains(digit) {
                let index = digit - 1
                let slots = self.coordinator?.slots ?? []
                if index < slots.count {
                    self.raiseAndDismiss(slots[index])
                } else {
                    // Out-of-range digit — inert, no raise.
                    self.log.info("digit \(digit, privacy: .public) — out-of-range no-op (slots=\(slots.count, privacy: .public))")
                }
                return nil // swallow the digit whether or not it mapped to a slot
            }

            return event
        }
    }

    private func removeEscMonitor() {
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
            self.escMonitor = nil
        }
    }
}
