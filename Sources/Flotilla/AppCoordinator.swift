import AppKit
import ApplicationServices
import Combine
import Foundation
import os.log

/// Owns discovery, slot order, and the summon/reload lifecycle.
final class AppCoordinator: ObservableObject {
    /// The current fleet as a **flat live list** — every present window, no gaps.
    /// Enumeration mints these; the capture pass
    /// (`OverlayController.startCapturePass`) iterates this list, keyed by each
    /// window's preserved `id`. Both arrays are dense and in slot order.
    @Published var windows: [ChromeWindow] = []

    /// The **render truth**: the fleet in slot order, dense —
    /// SlotStore compacts remembered slots to 0…n-1 each assign, so there are never blank
    /// gap cells for closed lanes. `GridOverlayView` renders this directly and number keys /
    /// clicks address its index. Assigned by `slotStore` each summon. (Same content as
    /// `windows`; kept as the named render seam.)
    @Published var slots: [ChromeWindow] = []

    /// Durable, identity-keyed fixed-slot map. Owned here so its persisted
    /// `worktree → slotIndex` map survives across summons and app
    /// restarts, and its session pid-fallback map lives for the process lifetime.
    let slotStore = SlotStore()

    /// User-owned lane metadata: rename, note, and assigned status label,
    /// keyed by the same durable identity as `slotStore`. Owned here so the overlay,
    /// the menu bar, and the Manage Labels window all share one instance.
    let metadataStore = MetadataStore()

    /// The managed set of status labels. Shared owner (see `metadataStore`).
    let statusLabelStore = StatusLabelStore()

    /// Holds rename drafts through window-ID resets and new hosting views at summon.
    let overlayEditState = OverlayEditState()

    /// Tracks the most-recently-visited Chrome instance via app-activation events (idle-cheap,
    /// event-driven). Started/stopped by `AppDelegate`.
    let activationTracker = ActivationTracker()

    /// Remembers each Chrome instance's dev-server port between summons. Sampled here on
    /// activation as well as at summon, because a window only holds the connection that reveals
    /// its port while its page is live.
    let lanePortCache = LanePortCache()

    /// Snapshots a lane while the user has it frontmost, keeping the thumbnail cache warm.
    /// Necessary because a lane parked on another Space has no window-server surface and simply
    /// cannot be captured at summon time (see `LaneSnapshotter` for the measurement). Lazy so it
    /// shares the `overlayController`'s session-lived `ThumbnailStore`.
    @MainActor lazy var laneSnapshotter = LaneSnapshotter(
        store: overlayController.thumbnailStore,
        windowCount: { [weak self] pid, currentCount in
            let otherWindows = self?.windows.filter { $0.pid != pid }.count ?? 0
            return otherWindows + currentCount
        }
    )

    /// The `id` of the window in the current fleet whose lane was visited most recently — the grid
    /// highlights it ("most recently visited"). `nil` when no live lane has been seen active this
    /// session. Recomputed each refresh from `activationTracker`.
    @Published var mostRecentWindowID: ChromeWindow.ID?

    /// Accessibility trust gate. Injected by `AppDelegate` at construction. Nil
    /// only in isolated/test construction, in which case enumeration is skipped.
    weak var permission: PermissionModel?

    /// Owns the non-activating overlay panel + Esc monitor. Lazy so it is created on
    /// first summon (on the main thread — see `refreshWindows(then:)`). Strong ref;
    /// the controller holds only a `weak` back-reference (no cycle).
    lazy var overlayController = OverlayController(coordinator: self)

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "coordinator")

    /// The in-flight refresh, if any. Each `refreshWindows` chains after the previous one so
    /// overlapping summon/reload never run `SlotStore.assign()` — or the `@Published` state
    /// writes / `then` callbacks — concurrently. Chaining (rather than
    /// dropping the second call) guarantees every `then` (e.g. overlay show) still runs, in
    /// order. Touched only on the main actor.
    @MainActor private var refreshTask: Task<Void, Never>?
    @MainActor private var attributionTask: Task<Void, Never>?
    @MainActor private var attributionCache = LaneAttributionCache()
    @MainActor private var attributionPids: Set<pid_t> = []
    @MainActor private var attributionStarted: UInt64 = 0
    @MainActor private var registryEntries: [pid_t: RegistryEntry] = [:]
    private var summonSourcePid: pid_t?

    /// Summon the overlay for the given source app.
    ///
    /// `source` is the app that was frontmost at summon time — captured **before**
    /// the panel shows so raise can hand focus back to the right app. Gates on
    /// Accessibility trust, runs `ChromeEnumerator.enumerate()` off-main, assigns
    /// `windows`, then shows the overlay. It must NOT call `NSApp.activate()`
    /// (summon must never steal focus) — `OverlayController.show` makes the panel
    /// key non-activatingly.
    func summon(source: NSRunningApplication?, onShown: (@MainActor () -> Void)? = nil) {
        let started = DispatchTime.now().uptimeNanoseconds
        let bundle = source?.bundleIdentifier ?? "nil"
        let pid = source?.processIdentifier ?? -1
        summonSourcePid = source?.processIdentifier
        // Mark "opening" synchronously (before the async enumerate) so a toggle during the open
        // latency closes instead of double-summoning.
        let request = overlayController.beginOpen()
        log.info("summon reached — request=\(request.uuidString, privacy: .public) source=\(bundle, privacy: .public) pid=\(pid, privacy: .public)")
        refreshWindows { coordinator in
            let shown = coordinator.overlayController.show(source: source, request: request)
            if shown { onShown?() }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            let outcome = shown ? "ready" : "abandoned"
            coordinator.log.info("summon \(outcome, privacy: .public) — request=\(request.uuidString, privacy: .public) elapsed=\(elapsed, format: .fixed(precision: 1), privacy: .public)ms")
        }
    }

    /// Route Chrome activations into `laneSnapshotter` so every lane the user visits leaves a
    /// fresh frame in the cache. Call **before** `activationTracker.start()` so the seed
    /// activation (a Chrome already frontmost at launch) is snapshotted too.
    @MainActor
    func startLaneSnapshots() {
        let snapshotter = laneSnapshotter
        let portCache = lanePortCache
        activationTracker.onChromeActivated = { [weak self] pid in
            // The lane is live right now, so this is also the best moment to catch which port it
            // is serving. The cache owns the hop off-main and the throttling — a burst of
            // Cmd-Tabs through the fleet must not enqueue one full process scan per activation.
            portCache.scheduleObserve(pid: pid)
            MainActor.assumeIsolated {
                snapshotter.laneActivated(pid: pid)
                self?.refreshAttribution(force: false)
            }
        }
        refreshAttribution(force: false)
    }

    /// Toggle the overlay from its configured global shortcut: if it is already open, close it — a
    /// second press dismisses, just like Esc; otherwise summon it. Visibility is read on the main
    /// actor (`OverlayPanel` is main-only). Only the hotkey toggles; the menu's "Show Fleet" and the
    /// `flotilla://show` URL stay pure-show so an explicit "show" is never a surprise close.
    func toggle(source: NSRunningApplication?, onShown: (@MainActor () -> Void)? = nil) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Treat both "shown" and "opening" (summon mid-enumerate) as open, so a second press
            // during the open latency closes/cancels instead of stacking another summon.
            if self.overlayController.isVisible || self.overlayController.isOpening {
                self.log.info("hotkey toggle — overlay open/opening → dismiss")
                self.overlayController.dismiss()
            } else {
                self.summon(source: source, onShown: onShown)
            }
        }
    }

    /// Raise the most recently visited live Chrome window without opening the overlay.
    /// Recency comes from `ActivationTracker`'s event-driven pid history; within that
    /// Chrome instance the focused/main AX window wins, preserving its selected tab.
    /// Enumeration + raise stay off-main because both use synchronous AX IPC.
    func jumpToRecentChrome() {
        let source = NSWorkspace.shared.frontmostApplication
        guard AccessibilityPermission.isTrusted() else {
            log.info("jumpToRecentChrome skipped — accessibility not trusted")
            permission?.refresh()
            return
        }

        // This command bypasses the picker. If it is invoked while a picker open is
        // visible or still enumerating, close/abandon that picker before raising Chrome.
        if overlayController.isVisible || overlayController.isOpening {
            overlayController.dismiss()
        }

        let livePids = Set(
            NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
                guard ChromeEnumerator.isFleetBrowser(app.bundleIdentifier),
                      app.activationPolicy == .regular else { return nil }
                return app.processIdentifier
            }
        )
        let candidates = activationTracker.recentPids(among: livePids, excluding: source?.processIdentifier)
        guard !candidates.isEmpty else {
            log.info("jumpToRecentChrome skipped — no visited live Chrome instance")
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            for pid in candidates {
                guard let window = ChromeEnumerator.mostRelevantWindow(pid: pid) else {
                    self?.log.debug("jumpToRecentChrome — skipping windowless pid=\(pid, privacy: .public)")
                    continue
                }
                self?.log.info("jumpToRecentChrome — pid=\(pid, privacy: .public) source=\(source?.bundleIdentifier ?? "nil", privacy: .public)")
                let result = RaiseEngine.raise(window, handoffFrom: source)
                self?.log.info("jumpToRecentChrome done — success=\(result.success, privacy: .public) path=\(result.path.rawValue, privacy: .public) frontmostPid=\(result.verifiedFrontmostPid, privacy: .public)")
                return
            }
            self?.log.info("jumpToRecentChrome skipped — no visited lane has a standard window")
        }
    }

    func reload() {
        log.info("reload reached")
        refreshWindows { coordinator in
            coordinator.overlayController.refreshContent()
        }
    }

    /// Insert a window at `slot`, shifting the windows between its old and new positions.
    /// Main-thread; the store reads current mappings, then relayout preserves thumbnail IDs.
    func move(_ window: ChromeWindow, toSlot slot: Int) {
        // The SLOT key, not the lane key: a lane's second+ window holds its own slot, and
        // moving it by lane key would drag the lane's oldest window instead.
        slotStore.move(key: window.slotKey.isEmpty ? window.identityKey : window.slotKey, toSlot: slot)
        // A reorder is a slot-only change — re-place the EXISTING windows (preserving their ids, so
        // thumbnails stay valid) instead of a full reload (re-enumerate every window over AX +
        // recapture the whole fleet, which flashed every cell to a spinner). The menu's Reload keeps
        // full re-enumerate semantics. Trade-off: a reorder won't pick up a window opened/closed
        // since the last summon until the next summon/Reload — correct for a pure reorder action.
        let layout = slotStore.relayout(windows)
        slots = layout
        windows = layout
        overlayController.refreshContent(recapture: false)
    }

    /// Menu "Reset Grid Order": forget every remembered slot (persisted + session), then
    /// re-enumerate so the fleet lays out fresh in enumeration order. Lane metadata and
    /// status labels are untouched. If the overlay is open the grid updates live.
    func resetSlotOrder() {
        log.info("resetSlotOrder reached")
        slotStore.reset()
        reload()
    }

    /// Gate on Accessibility trust, then run `ChromeEnumerator.enumerate()` off the
    /// main thread (AX is synchronous cross-process IPC) and hop back to the
    /// main actor to assign the `@Published windows` and run `then` (overlay
    /// show/refresh — main-only AppKit work).
    ///
    /// `AccessibilityPermission.isTrusted()` gates enumeration: with no trust the AX
    /// reads would return nothing and (on first call) silently trigger no prompt, so
    /// we skip and log instead — the menu's "Grant Accessibility…" affordance drives
    /// the grant.
    func refreshWindows(then: (@MainActor (AppCoordinator) -> Void)? = nil) {
        // Coalesce on the main actor: chain this refresh after any in-flight one so two
        // overlapping summon/reload calls can never run `SlotStore.assign()` (or the
        // `@Published` writes) in parallel. `SlotStore.assign` is also internally
        // serialized by a lock, so this is belt-and-suspenders — but chaining keeps the
        // visible state writes and `then` callbacks strictly ordered too.
        Task { @MainActor [weak self] in
            guard let self else { return }
            let previous = self.refreshTask
            let task = Task { @MainActor [weak self] in
                _ = await previous?.value
                await self?.performRefresh(then: then)
            }
            self.refreshTask = task
        }
    }

    /// One serialized refresh: trust-gate, enumerate + assign off-main, then publish on the
    /// main actor. Never runs concurrently with itself — `refreshWindows` chains invocations
    /// through `refreshTask`.
    @MainActor
    private func performRefresh(then: (@MainActor (AppCoordinator) -> Void)?) async {
        guard AccessibilityPermission.isTrusted() else {
            // Mid-session Accessibility revocation (or a never-granted first summon):
            // degrade gracefully + re-guide instead of silently no-op'ing. A bare
            // early return here would leave a summon showing nothing — or, if the overlay
            // was already up from an earlier trusted summon, a stale/frozen grid of dead
            // cells. Instead: clear the fleet so no stale cells linger, `permission?.refresh()`
            // so the menu's "Grant Accessibility…" affordance reappears, then still run `then`
            // so a summon paints the overlay's empty state ("No windows"). No force-unwrap / `try!` on any AX path — the trust check is the
            // only AX touch and it can't throw.
            log.info("refreshWindows — accessibility not trusted; degrading to empty-state + re-guide")
            self.slots = []
            self.windows = []
            self.mostRecentWindowID = nil
            overlayEditState.reconcile(liveSlotKeys: [], liveLaneKeys: [])
            self.permission?.refresh()
            then?(self)
            return
        }
        // Capture the store so the off-main hop assigns slots without touching `self` off the
        // main thread. `slotStore` is a class ref; its `assign` is internally serialized so
        // it is safe even if an overlapping call were ever to reach it.
        let slotStore = self.slotStore
        // Enumerate the fleet + read the registry + assign slots off the main thread (AX is
        // synchronous cross-process IPC), then hop back to the main actor to publish.
        let (discovered, entriesByPid) = await Task.detached(priority: .userInitiated) {
            #if DEBUG
            // Widen the abandon/reopen window without suspending a real browser process.
            if let delay = Int(ProcessInfo.processInfo.environment["FLOTILLA_DISCOVERY_DELAY_MS"] ?? ""),
               (1...2000).contains(delay) {
                usleep(UInt32(delay) * 1000)
            }
            #endif
            var windows = ChromeEnumerator.enumerate()
            let entriesByPid = RegistryStore.entriesByPid()
            // The ONLY correlation is `entriesByPid[w.pid]` — strictly
            // pid-keyed. No `_AXUIElementGetWindow` / CGWindowID / title / bounds join.
            // A window with no matching entry gets `entry == nil` → inferred title
            // fallback; registry entries whose pid matches no live window are
            // simply never looked up (stale-ignored). `identityKey` is mutated in place
            // so each window's `id` is preserved (SwiftUI diffing intact).
            for index in windows.indices {
                let entry = entriesByPid[windows[index].pid]
                // Stamp the durable lane identity (same key SlotStore uses) so the
                // overlay's context-menu edits address the right lane. Set here, before assign,
                // so `rebuilt` carries it through onto every placed window.
                windows[index].identityKey = slotStore.identityKey(
                    for: windows[index].pid, entry: entry
                )
            }
            // A lane's SECOND+ window used to reach `SlotStore` under the lane key, get classed a
            // duplicate, and be placed unrecorded — `isSlotOwner == false`, so the grid hid its
            // drag grip and its "Move to" item. Stamp a per-window SLOT key instead, so every tile
            // owns a slot and is individually reorderable. LANE identity is untouched: both windows of a Chrome keep
            // one `identityKey`, so a rename/status still applies to the pair.
            //
            // The lane's OLDEST window (lowest `CGWindowID` — creation order) keeps the bare lane
            // key, so the lane's durable slot can't hop between tiles when Chrome reshuffles its AX
            // window list between summons. A window whose CGWindowID can't be read keeps the lane
            // key too and falls back to the old append-only duplicate placement.
            let windowIDs: [CGWindowID?] = windows.map { PrivateAPI.windowID(of: $0.axWindow) }
            var indicesByLane: [String: [Int]] = [:]
            for index in windows.indices {
                indicesByLane[windows[index].identityKey, default: []].append(index)
            }
            for indices in indicesByLane.values where indices.count > 1 {
                // Unreadable ids sort last (and tie-break on enumeration order) so they never
                // displace a real window from the lane key.
                let ordered = indices.sorted {
                    (windowIDs[$0] ?? .max, $0) < (windowIDs[$1] ?? .max, $1)
                }
                for (rank, index) in ordered.enumerated() {
                    guard rank > 0, let wid = windowIDs[index] else { continue }
                    windows[index].slotKey = SlotStore.duplicateSlotKey(
                        identity: windows[index].identityKey, windowID: wid
                    )
                }
            }
            // Assign ordered slots off-main, reusing the very `entriesByPid` just read (no
            // second registry read). Returns the dense, compacted slot array with each
            // placed window's `id` preserved.
            return (slotStore.assign(windows: windows, entriesByPid: entriesByPid), entriesByPid)
        }.value
        // `slots` is the slot-ordered render truth; `windows` stays the flat live list the
        // capture pass iterates (keyed by preserved `id`).
        registryEntries = entriesByPid
        // Attribution may have finished while AX discovery was running. Use its newest result.
        let layout = applyingKnownLanes(to: discovered)
        overlayEditState.reconcile(liveSlotKeys: Set(layout.map(\.editorKey)),
                                   liveLaneKeys: Set(layout.map(\.identityKey)))
        self.slots = layout
        self.windows = layout
        // Most-recently-visited marker: the live pid with the newest activation → its slot-owner
        // window (a lane's primary; fall back to any window of that pid). nil if none seen active.
        let livePids = Set(self.windows.map { $0.pid })
        if let pid = activationTracker.recentPids(among: livePids, excluding: summonSourcePid).first {
            self.mostRecentWindowID = self.windows.first { $0.pid == pid && $0.isSlotOwner }?.id
                ?? self.windows.first { $0.pid == pid }?.id
        } else {
            self.mostRecentWindowID = nil
        }
        then?(self)
        refreshAttribution()
    }

    /// Lane names and ports can arrive after the picker is usable. Keep the current window IDs
    /// and order so enrichment cannot undo a drag or invalidate thumbnails.
    @MainActor
    private func refreshAttribution(force: Bool = true) {
        let pids = Set(NSWorkspace.shared.runningApplications.filter {
            ChromeEnumerator.isFleetBrowser($0.bundleIdentifier) && $0.activationPolicy == .regular
        }.map(\.processIdentifier))
        attributionCache.update(nil, livePids: pids)
        guard attributionTask == nil, !pids.isEmpty else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if !force, pids == attributionPids, now - attributionStarted < 2_000_000_000 { return }
        attributionPids = pids
        attributionStarted = now
        let portCache = lanePortCache
        attributionTask = Task { [weak self] in
            let lanes = await Task.detached(priority: .utility) {
                #if DEBUG
                if let delay = Int(ProcessInfo.processInfo.environment["FLOTILLA_ATTRIBUTION_DELAY_MS"] ?? ""),
                   (1...5000).contains(delay) {
                    usleep(UInt32(delay) * 1000)
                }
                #endif
                return LaneAttribution.snapshot(chromePids: Array(pids), portCache: portCache)
            }.value
            guard let self else { return }
            self.attributionTask = nil
            let livePids = Set(NSWorkspace.shared.runningApplications.filter {
                ChromeEnumerator.isFleetBrowser($0.bundleIdentifier) && $0.activationPolicy == .regular
            }.map(\.processIdentifier))
            self.attributionCache.update(lanes, livePids: livePids)
            let enriched = self.applyingKnownLanes(to: self.windows)
            let changed = zip(enriched, self.windows).count { pair in pair.0.lane != pair.1.lane }
            if changed > 0 {
                self.windows = enriched
                self.slots = enriched
                self.log.info("lane enrichment applied — changed=\(changed, privacy: .public) modal=\(self.overlayEditState.isModal, privacy: .public) visible=\(self.overlayController.isVisible, privacy: .public)")
            }
            if !livePids.isSubset(of: pids) { self.refreshAttribution() }
        }
    }

    @MainActor
    private func applyingKnownLanes(to windows: [ChromeWindow]) -> [ChromeWindow] {
        windows.map { window in
            var enriched = window
            enriched.lane = attributionCache.lanes[window.pid]
            enriched.label = LabelResolver.resolve(
                window: enriched, entry: registryEntries[window.pid], lane: enriched.lane
            )
            return enriched
        }
    }

    /// Run the repeatable raise self-test. Bound to the hidden
    /// "Run Raise Self-Test" menu item. Gated on Accessibility trust, then dispatched
    /// off-main (raise + AX IPC must never block the main thread). Results go to
    /// stdout + Console (`subsystem com.timgailey.flotilla`, category `selftest`).
    func runRaiseSelfTest(trials: Int = 5, slpsOnly: Bool = false) {
        log.info("runRaiseSelfTest — trials=\(trials, privacy: .public) slpsOnly=\(slpsOnly, privacy: .public)")
        guard AccessibilityPermission.isTrusted() else {
            log.info("runRaiseSelfTest skipped — accessibility not trusted")
            return
        }
        Task.detached(priority: .userInitiated) {
            RaiseSelfTest.run(trials: trials, slpsOnly: slpsOnly)
        }
    }

    #if DEBUG
    func debugRaiseFirstWindow() {
        guard AccessibilityPermission.isTrusted() else {
            log.info("debugRaiseFirstWindow skipped — accessibility not trusted")
            return
        }
        Task.detached(priority: .userInitiated) {
            let windows = ChromeEnumerator.enumerate()
            guard let window = windows.first else {
                self.log.info("debugRaiseFirstWindow — no Chrome windows enumerated")
                return
            }
            let source = RaiseEngine.onMain { NSWorkspace.shared.frontmostApplication }
            RaiseEngine.raise(window, handoffFrom: source)
        }
    }
    #endif
}
