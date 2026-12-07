import AppKit
import ApplicationServices
import Foundation
import os.log

/// Repeatable raise-reliability harness.
///
/// Drives `RaiseEngine.raise(_:handoffFrom:)` `N` times against **every** enumerated
/// Chrome window and reports, per window and overall: success rate, the winning path
/// (`.primary` vs `.slps`), and — the load-bearing assertion — whether every trial
/// landed on the **target pid** (never an arbitrary fleet member). It explicitly
/// exercises the three required cases:
///   (a) **occluded** windows — raise still succeeds and verifies the right pid;
///   (b) **minimized-then-restored** — un-minimize via `kAXMinimized = false`, then raise;
///   (c) **8–10 look-alike pids** — with many same-bundle-id windows, assert the
///       verified-frontmost-pid equals the *specific* target on every trial.
///
/// **Fleet-scale hardening:** the harness measures the wall-clock of
/// `ChromeEnumerator.enumerate()` and of every individual `RaiseEngine.raise`, then
/// asserts `NO-HANG: PASS` — proof that a deliberately hung (`kill -STOP`'d) Chrome is
/// bounded by the `0.25s` `AXUIElementSetMessagingTimeout` rather than freezing the pass.
/// Windows are laid out through `SlotStore` first so each line reports the window's
/// **identity-keyed fixed slot**, tying every raise to its grid slot.
///
/// Run it from the menu-bar "Run Raise Self-Test" item. It is synchronous/blocking
/// (AX IPC + activation settle) — **call off the main thread** (the menu wiring uses
/// `Task.detached`). Results go to both stdout (`print`) and Console (`os_log`).
enum RaiseSelfTest {
    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "selftest")

    /// Un-minimize settle (a genie'd window needs a beat to acquire a live surface
    /// before it can be fronted).
    private static let unminimizeSettleMicros: UInt32 = 250_000  // 250 ms

    /// Proxy for `RaiseEngine`'s (private) per-raise activation settle, used only to size
    /// the NO-HANG bounds below. Kept slightly generous vs the engine's real ~60ms.
    private static let settleProxyMs = 60.0

    /// - Parameter slpsOnly: raise through `_SLPS` alone, skipping the public-API sequence.
    static func run(trials: Int, slpsOnly: Bool = false) {
        // Overall enumerate wall-clock: a STOP'd Chrome's `copyWindows` read must time out
        // at the messaging timeout (then skip that pid), so enumeration stays bounded.
        let enumStart = DispatchTime.now()
        let enumerated = ChromeEnumerator.enumerate()
        let enumerateMs = elapsedMs(since: enumStart)

        guard !enumerated.isEmpty else {
            emit("Raise self-test: no Chrome windows enumerated — open some Chrome windows and retry.")
            return
        }

        // Lay the live fleet into identity-keyed fixed slots so each reported
        // `slot=` is the durable grid slot, not the enumeration order. This joins the
        // registry exactly as a summon does; `assign` preserves each window's `id`,
        // `appElement`, and `axWindow`, so the raised windows are fully functional.
        let slotStore = SlotStore()
        let entriesByPid = RegistryStore.entriesByPid()
        let windows = slotStore.assign(windows: enumerated, entriesByPid: entriesByPid).compactMap { $0 }

        let pidCount = Set(windows.map { $0.pid }).count
        emit("=== Raise self-test START — mode=\(slpsOnly ? "slps-only" : "normal") windows=\(windows.count) pids=\(pidCount) trials/window=\(trials) enumerate=\(fmt(enumerateMs))ms ===")
        emit("case (c) look-alike-pid coverage: \(windows.count) windows across \(pidCount) pids (target 8–10 windows for a meaningful run).")

        var totalTrials = 0
        var totalSuccess = 0
        var totalPrimary = 0
        var totalSlps = 0
        var totalWrongPid = 0
        var minimizedRestoredCount = 0
        var occludedCount = 0

        var maxRaiseMs = 0.0
        var totalRaiseMs = 0.0

        for window in windows {
            // (b) minimized-then-restored: un-minimize, then treat like any other raise.
            var restored = false
            if window.isMinimized {
                AXUIElementSetAttributeValue(window.axWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                usleep(unminimizeSettleMicros)
                restored = true
                minimizedRestoredCount += 1
            }

            // (a) occlusion proxy: does any other window's frame overlap this one?
            // True z-order occlusion is arranged by the human running the test; the
            // harness's job is to prove the raise still lands regardless. This flag is
            // a reporting hint, not a gate.
            let overlapsOther = windows.contains { $0.id != window.id && $0.frame.intersects(window.frame) }
            if overlapsOther { occludedCount += 1 }

            var success = 0, primary = 0, slps = 0, wrongPid = 0
            var winMaxRaiseMs = 0.0
            for _ in 0..<trials {
                // "Varied frontmost apps": the source is whatever is frontmost right
                // now — after the previous window's raise that is a *different* app,
                // so successive windows hand off from varied sources. Captured fresh
                // each trial, exactly as the overlay will pass it in.
                let source = RaiseEngine.onMain { NSWorkspace.shared.frontmostApplication }
                let raiseStart = DispatchTime.now()
                let result = RaiseEngine.raise(window, handoffFrom: source, slpsOnly: slpsOnly)
                let raiseMs = elapsedMs(since: raiseStart)
                winMaxRaiseMs = max(winMaxRaiseMs, raiseMs)
                maxRaiseMs = max(maxRaiseMs, raiseMs)
                totalRaiseMs += raiseMs

                totalTrials += 1
                if result.success { success += 1; totalSuccess += 1 }
                switch result.path {
                case .primary: primary += 1; totalPrimary += 1
                case .slps: slps += 1; totalSlps += 1
                }
                if result.verifiedFrontmostPid != window.pid {
                    wrongPid += 1
                    totalWrongPid += 1
                }
            }

            let titleShort = String(window.title.prefix(40))
            emit("win pid=\(window.pid) slot=\(window.slotIndex) '\(titleShort)' minimizedRestored=\(restored) overlapsOther=\(overlapsOther) → success \(success)/\(trials) (primary=\(primary) slps=\(slps)) wrongPid=\(wrongPid) maxRaise=\(fmt(winMaxRaiseMs))ms")
        }

        let correctPidEveryTrial = totalWrongPid == 0
        let avgRaiseMs = totalTrials > 0 ? totalRaiseMs / Double(totalTrials) : 0.0
        emit("=== Raise self-test DONE — windows=\(windows.count) totalTrials=\(totalTrials) success=\(totalSuccess)/\(totalTrials) primary=\(totalPrimary) slps=\(totalSlps) ===")
        emit("coverage: minimizedRestored=\(minimizedRestoredCount) occluded(overlap)=\(occludedCount) look-alike-pids=\(pidCount)")
        emit("CORRECT-PID ON EVERY TRIAL: \(correctPidEveryTrial ? "PASS ✓" : "FAIL ✗ — \(totalWrongPid) trial(s) raised a wrong pid")")
        if !correctPidEveryTrial {
            emit("NOTE: any wrongPid>0 means a raise landed on a non-target fleet member — investigate before shipping.")
        }

        // NO-HANG assertion: every AX read is bounded by
        // `RaiseEngine.messagingTimeout` (0.25s). A single raise issues a bounded number
        // of AX IPCs (primary sequence + optional _SLPS escalation) plus two activation
        // settles; enumeration issues per-pid reads, each individually bounded (a hung pid
        // simply times out and is skipped). If the timeout weren't applied, one STOP'd read
        // would sit at the ~6s system default — far above these bounds — so a genuine hang
        // trips the assertion while a healthy or timeout-bounded fleet passes comfortably.
        let timeoutMs = Double(RaiseEngine.messagingTimeout) * 1000.0                    // 250 ms
        let perRaiseBoundMs = 8.0 * timeoutMs + 500.0                                    // ~2.5 s
        let enumerateBoundMs = Double(max(pidCount, 1)) * (2.0 * timeoutMs) + 1000.0      // per-pid × ~0.5s + slack
        let raiseInBound = maxRaiseMs <= perRaiseBoundMs
        let enumInBound = enumerateMs <= enumerateBoundMs
        let noHang = raiseInBound && enumInBound
        emit("timing: enumerate=\(fmt(enumerateMs))ms (bound \(fmt(enumerateBoundMs))ms) maxSingleRaise=\(fmt(maxRaiseMs))ms (bound \(fmt(perRaiseBoundMs))ms) avgRaise=\(fmt(avgRaiseMs))ms")
        emit("NO-HANG: \(noHang ? "PASS ✓" : "FAIL ✗ — \(enumInBound ? "" : "enumerate ")\(raiseInBound ? "" : "raise ")exceeded its timeout-derived bound")")
        if !noHang {
            emit("NOTE: an over-bound elapsed means an AX read was NOT bounded by the messaging timeout — a hung Chrome could freeze the overlay; investigate before shipping.")
        }
    }

    /// Milliseconds elapsed since `start`.
    private static func elapsedMs(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func fmt(_ ms: Double) -> String {
        String(format: "%.1f", ms)
    }

    /// Mirror one line to stdout (visible when launched from a terminal) and Console.
    private static func emit(_ line: String) {
        print("[Flotilla self-test] \(line)")
        log.info("\(line, privacy: .public)")
    }
}
