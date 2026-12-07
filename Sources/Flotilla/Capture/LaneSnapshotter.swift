import AppKit
import CoreGraphics
import Foundation
import os.log

/// Keeps the thumbnail cache warm by snapshotting a lane **when the user visits it**.
///
/// ## Why this exists
/// The v1 premise was "ScreenCaptureKit captures occluded windows crisply, so a summon can
/// always capture the whole fleet fresh". That is no longer true for a scattered fleet: a
/// Chrome window sitting on another Space (or long-occluded) has its window-server surface
/// purged, and the server then reports a *shrunken proxy* for it — an AX-measured 1728×1084
/// window comes back as a 175×152 `SCWindow`, and `SCScreenshotManager.captureImage` fails
/// with "Failed to start stream due to audio/video capture failure". Verified from an
/// independent process (so it is not a Flotilla bug) and verified to flip the moment the
/// window is raised:
///
///     before-raise: FAILED  (scFrame 175x152)
///     after-raise : CAPTURED 1200x1040
///
/// Nothing Flotilla does at summon time can conjure a surface, and raising each lane to
/// capture it would yank the user across Spaces. So the only way to have a recent frame for
/// every lane is to take it **while the lane is frontmost** — which is exactly when the user
/// visits it. `ActivationTracker` already observes that event for the "most recently visited"
/// marker; this type hangs the capture off the same notification.
///
/// ## Cost
/// Purely event-driven — no timer, no polling. Work happens only when the user switches to a
/// Chrome instance, is debounced (so flicking through apps captures nothing), and runs
/// entirely off the main thread. Each snapshot uses a **throwaway** `WindowCaptureEngine`, so
/// no `SCShareableContent` is retained afterwards — the same teardown discipline the overlay's
/// own pass follows.
@MainActor
final class LaneSnapshotter {
    /// Grace period after activation before capturing: lets the window finish coming forward and
    /// painting, and means a fast app-switch flurry only captures the app the user lands on.
    private static let settleDelay: Duration = .milliseconds(700)

    /// Where snapshots land. Weak: the controller owns the store and outlives nothing here.
    private weak var store: ThumbnailStore?
    private let windowCount: (pid_t, Int) -> Int

    /// The armed snapshot, cancelled and replaced by the next Chrome activation.
    ///
    /// Deliberately **one** task, not one per pid: a per-pid map only coalesced repeat visits to
    /// the same lane, so Cmd-Tabbing across eight lanes inside the settle window armed eight
    /// passes that then ran together — eight AX walks and eight system-wide `SCShareableContent`
    /// fetches, seven of them for lanes that were no longer frontmost and could only fail. One
    /// task makes the class doc's promise true: a flurry captures the lane the user lands on.
    private var pending: Task<Void, Never>?

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "snapshot")

    init(store: ThumbnailStore, windowCount: @escaping (pid_t, Int) -> Int) {
        self.store = store
        self.windowCount = windowCount
    }

    /// A Chrome instance became frontmost — schedule its snapshot. Debounced per pid.
    ///
    /// Gated on Screen Recording **here**, before any work is scheduled: this path runs without the
    /// user asking for anything, so an ungated `SCShareableContent` would pop the TCC prompt out of
    /// nowhere (e.g. 700ms after launch, from the seed activation) — and keep paying an AX walk per
    /// activation after a denial. Every other SCK path gates the same way (`OverlayController`).
    func laneActivated(pid: pid_t) {
        guard Self.canCapture else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            await self?.snapshot(pid: pid)
        }
    }

    /// Cancel the pending snapshot (app teardown).
    func stop() {
        pending?.cancel()
        pending = nil
    }

    /// Screen Recording, resolved once. A grant does not take effect in an already-running
    /// process (see `ScreenRecordingPermission`), so this cannot change under us — and querying
    /// TCC on every app switch would put a window-server round-trip on the activation path.
    private static let canCapture = ScreenRecordingPermission.isGranted()

    /// Capture this pid's standard windows and fold the frames into the session cache.
    ///
    /// The window must still be frontmost-ish for this to succeed; if the user has already moved
    /// on and the surface is gone again, the capture simply fails and the cache keeps whatever it
    /// had (the same degrade the summon pass uses). Nothing here touches the overlay's own engine.
    private func snapshot(pid: pid_t) async {
        let engine = WindowCaptureEngine()
        // AX + `_AXUIElementGetWindow` are synchronous cross-process IPC — never on main.
        let (targets, currentCount) = await Task.detached(priority: .utility) {
            let windows = ChromeEnumerator.enumerate(pid: pid)
            let targets = windows.compactMap { window in
                PrivateAPI.windowID(of: window.axWindow).map { (window, $0) }
            }
            return (targets, windows.count)
        }.value
        // A superseding activation for this pid cancels us — bail before the system-wide
        // `SCShareableContent` fetch rather than after it.
        guard !targets.isEmpty, !Task.isCancelled else { return }

        do {
            try await engine.refreshShareableContent()
        } catch {
            guard !Task.isCancelled else { return }
            log.debug("snapshot: shareable content failed pid=\(pid, privacy: .public)")
            return
        }

        // Use last enumerated windows, replacing this pid's count with the fresh AX result.
        // Before the first fleet enumeration, its own count is a conservative lower bound.
        let targetSize = OverlayController.captureTargetSize(count: max(windowCount(pid, currentCount), 1))
        var captured = 0
        for (window, wid) in targets {
            if Task.isCancelled { break }
            guard let cgImage = await engine.capture(window, windowID: wid, targetSize: targetSize)
            else { continue }
            captured += 1
            store?.cacheFrame(WindowKey(pid: pid, windowID: wid), cgImage: cgImage)
        }
        await engine.teardown()
        log.info("snapshot pid=\(pid, privacy: .public) windows=\(targets.count, privacy: .public) captured=\(captured, privacy: .public)")
    }
}
