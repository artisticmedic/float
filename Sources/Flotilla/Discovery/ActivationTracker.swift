import AppKit
import os.log

/// Tracks which Chrome instance (by pid) the user visited most recently, so the overlay can mark
/// the "most recently visited" lane.
///
/// Each per-worktree Chrome launch is its own process (`--user-data-dir`), so switching to one
/// posts an `NSWorkspace.didActivateApplicationNotification` for that pid. We record a monotonic
/// sequence per Chrome pid; the highest sequence among the live fleet is the most-recent lane.
///
/// **Idle-cheap:** purely event-driven — no timer, no polling. The observer fires only
/// when the user switches apps (infrequent, user-driven), doing microseconds of work, so idle CPU
/// stays flat. In-memory + session-scoped: recency is about recent behavior, so it need not persist
/// across launches (and pids are not stable across restarts anyway).
final class ActivationTracker {
    private var history = ActivationHistory()
    private var observer: NSObjectProtocol?

    /// Called on the main thread whenever a Chrome instance becomes frontmost. `LaneSnapshotter`
    /// hangs its capture off this — a lane only has a live window-server surface while the user is
    /// actually looking at it, so activation is the one reliable moment to snapshot it.
    var onChromeActivated: ((pid_t) -> Void)?

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "activation")

    /// Begin observing app activations. Seeds with the currently-frontmost app (so a Chrome that is
    /// already active at launch is counted). Idempotent.
    func start() {
        guard observer == nil else { return }
        if let front = NSWorkspace.shared.frontmostApplication { record(front) }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            self?.record(app)
        }
        log.info("activation tracker started")
    }

    /// Stop observing (on app terminate).
    func stop() {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
    }

    /// Record an activation, keeping only Chrome instances. Called on the main thread by the
    /// notification (queue: .main) and the seed.
    private func record(_ app: NSRunningApplication) {
        guard ChromeEnumerator.isFleetBrowser(app.bundleIdentifier) else { return }
        let sequence = history.record(app.processIdentifier)
        log.info("chrome activated pid=\(app.processIdentifier, privacy: .public) seq=\(sequence, privacy: .public)")
        onChromeActivated?(app.processIdentifier)
    }

    /// Newest-first, excluding the source. Main-thread only.
    func recentPids(among livePids: Set<pid_t>, excluding sourcePid: pid_t? = nil) -> [pid_t] {
        history.recentPids(among: livePids, excluding: sourcePid)
    }
}
