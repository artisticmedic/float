import AppKit
import ApplicationServices
import Foundation
import os.log

/// Which path brought the target window to the front.
enum RaisePath: String {
    /// Public-API sequence (`kAXRaise` → `kAXMain` → `kAXFrontmost` → pid-matched
    /// `NSRunningApplication.activate()`).
    case primary
    /// Private SkyLight `_SLPS` escalation (macOS 14 declined cooperative
    /// activation).
    case slps
}

/// Outcome of a raise attempt.
///
/// `success` is decided by an **independent re-read** of
/// `NSWorkspace.shared.frontmostApplication.processIdentifier`, not by the return
/// codes of the individual AX calls — the only thing that matters is whether the
/// *target pid* actually became frontmost.
struct RaiseResult {
    let success: Bool
    let path: RaisePath
    /// The pid that was frontmost when we verified, post-raise. Equals `window.pid`
    /// on success; on failure it exposes *which* app won instead (diagnostic).
    let verifiedFrontmostPid: pid_t
}

/// Brings a specific Chrome window — identified strictly by **pid + AX window
/// element**, never by bundle id — to the front. macOS 14 turned activation into a
/// *request* the system may decline; this engine leads with the AX sequence (whose
/// `kAXFrontmost` cross-process request largely sidesteps that policy) and, when the
/// post-raise check shows the target did NOT come forward, escalates to the private
/// `_SLPS` path.
///
/// AX is synchronous cross-process IPC: **call `raise(_:handoffFrom:)` off the
/// main thread.** The engine sets `AXUIElementSetMessagingTimeout` on the target's
/// app element so one hung Chrome bounds — rather than freezes — the raise. AppKit
/// touchpoints (`activate()`, reading `frontmostApplication`) are marshalled to the
/// main thread via `onMain`.
enum RaiseEngine {
    /// Per-raise AX messaging timeout (seconds). Matches the enumerator's bound.
    static let messagingTimeout: Float = 0.25

    /// Install a **process-wide** AX messaging timeout on the system-wide element,
    /// once at startup (AltTab's model). Setting the timeout on
    /// `AXUIElementCreateSystemWide()` makes it the default for *every* `AXUIElement`
    /// in this process — including freshly-created refs (`AXUIElementCreateApplication`,
    /// windows pulled from `kAXWindowsAttribute`) that never had a per-element timeout
    /// set. Without this, any AX call on such a ref sits at the ~6s system default; one
    /// wedged/`STOP`'d Chrome would then freeze a raise or an enumeration pass. Per-element
    /// timeouts set on individual `axWindow`s (below) still additionally bound those refs.
    ///
    /// Idempotent and cheap; call from `applicationDidFinishLaunching`.
    static func installProcessWideMessagingTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), messagingTimeout)
    }

    /// Time to let the window server / activation settle before re-reading
    /// `frontmostApplication`. Activation is asynchronous; reading immediately can
    /// observe the previous frontmost app and produce a false negative.
    private static let settleMicros: UInt32 = 60_000  // 60 ms

    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "raise")

    /// Raise `window` to the front and verify by re-reading the frontmost pid.
    ///
    /// - Parameters:
    ///   - window: the target (carries `pid`, `appElement`, `axWindow`).
    ///   - source: the app that was frontmost at summon time (captured by the overlay).
    ///     The non-activating overlay means Flotilla is never itself
    ///     the active app, so it can't `yieldActivation` on `source`'s behalf; `source`
    ///     is therefore recorded as the deactivation reference + logging + a hook the
    ///     `_SLPS` path can use. Declaring it here makes the overlay's "passed in from
    ///     the summon" contract line up with this consuming API.
    ///   - slpsOnly: skip the public-API sequence and go straight to `_SLPS`. The self-test
    ///     uses it to exercise the fallback, which a healthy system rarely reaches.
    /// - Returns: a `RaiseResult` whose `success` reflects a verified frontmost-pid match.
    /// - Important: call **off the main thread** (AX IPC).
    @discardableResult
    static func raise(_ window: ChromeWindow, handoffFrom source: NSRunningApplication?, slpsOnly: Bool = false) -> RaiseResult {
        let sourceBundle = source?.bundleIdentifier ?? "nil"
        let sourcePid = source?.processIdentifier ?? -1
        log.info("raise begin — target pid=\(window.pid, privacy: .public) title=\(window.title, privacy: .public) handoffFrom=\(sourceBundle, privacy: .public)/\(sourcePid, privacy: .public)")

        // Bound this pid's IPC before touching it. The raise messages target BOTH
        // `appElement` (kAXFrontmost) and `axWindow` (kAXRaise, kAXMain, the _SLPS re-raise),
        // so bound each element explicitly — the process-wide system-wide default
        // (`installProcessWideMessagingTimeout`) already covers freshly-created refs, but a
        // per-element timeout guarantees the bound even if startup install were skipped.
        AXUIElementSetMessagingTimeout(window.appElement, messagingTimeout)
        AXUIElementSetMessagingTimeout(window.axWindow, messagingTimeout)

        if !slpsOnly {
            performPrimarySequence(window)

            // Verify against reality, not AX return codes.
            usleep(settleMicros)
            let verifiedPid = frontmostPid()
            if verifiedPid == window.pid {
                log.info("raise ok via primary — frontmost pid=\(verifiedPid, privacy: .public)")
                return RaiseResult(success: true, path: .primary, verifiedFrontmostPid: verifiedPid)
            }

            // macOS 14 declined cooperative activation — the target did not come
            // forward. Escalate to the private `_SLPS` path (AltTab's approach).
            log.info("primary did not front target — frontmost pid=\(verifiedPid, privacy: .public) wanted=\(window.pid, privacy: .public); escalating to _SLPS")
        }

        let attempted = slpsFallback(window)
        if !attempted {
            // A private symbol was absent — degrade to primary-only rather than crash.
            log.info("_SLPS fallback unavailable (\(PrivateAPI.availabilityReport, privacy: .public)) — staying primary-only")
            return RaiseResult(success: false, path: .primary, verifiedFrontmostPid: frontmostPid())
        }

        usleep(settleMicros)
        let verifiedAfterSlps = frontmostPid()
        let ok = verifiedAfterSlps == window.pid
        log.info("_SLPS fallback \(ok ? "ok" : "did not front target", privacy: .public) — frontmost pid=\(verifiedAfterSlps, privacy: .public)")
        return RaiseResult(success: ok, path: .slps, verifiedFrontmostPid: verifiedAfterSlps)
    }

    /// Private SkyLight escalation: obtain the target's PSN + `CGWindowID`, mark
    /// it front via `_SLPSSetFrontProcessWithOptions`, post AltTab's two synthetic
    /// activation events, then re-issue `kAXRaise`. Every private symbol is nil-guarded
    /// inside `PrivateAPI`; this returns `false` (→ safe degrade to primary-only) if any
    /// required symbol is missing or a prerequisite call fails.
    ///
    /// - Returns: whether the fallback was actually attempted (all symbols present and
    ///   the PSN + `CGWindowID` resolved).
    private static func slpsFallback(_ window: ChromeWindow) -> Bool {
        guard var psn = PrivateAPI.processSerialNumber(forPID: window.pid) else { return false }
        // CGWindowID via the named _AXUIElementGetWindow — the fallback's foundation.
        guard let wid = PrivateAPI.windowID(of: window.axWindow) else { return false }
        log.info("_SLPS: resolved wid=\(wid, privacy: .public) for pid=\(window.pid, privacy: .public)")

        guard PrivateAPI.setFrontProcess(&psn, windowID: wid, mode: PrivateAPI.userGeneratedMode) else { return false }
        PrivateAPI.makeKeyWindow(&psn, windowID: wid)
        // Re-assert window order after fronting the process.
        AXUIElementPerformAction(window.axWindow, kAXRaiseAction as CFString)
        return true
    }

    private static func performPrimarySequence(_ window: ChromeWindow) {
        // 1. Reorder this specific window to the front *within its app*.
        AXUIElementPerformAction(window.axWindow, kAXRaiseAction as CFString)
        // 2. Mark it the app's main window ("this is the window to show").
        AXUIElementSetAttributeValue(window.axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
        // 3. Bring the process forward — cross-process AX request that predates and
        //    largely sidesteps cooperative activation; the most reliable single lever.
        AXUIElementSetAttributeValue(window.appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        // 4. Belt-and-suspenders: activate the EXACT pid's NSRunningApplication.
        //    Matched strictly by pid — NEVER by bundle id (all fleet members share
        //    one bundle id, so a bundle-id activate hits an arbitrary member).
        onMain { _ = NSRunningApplication(processIdentifier: window.pid)?.activate(options: []) }
    }

    /// Read the current frontmost app's pid on the main thread.
    static func frontmostPid() -> pid_t {
        onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1 }
    }

    /// Run `body` on the main thread and return its result. Safe to call from either
    /// thread: executes inline when already on main, else a `main.sync` hop. The
    /// engine's callers (self-test / debug raise) run off-main, so `main.sync` never
    /// deadlocks.
    static func onMain<T>(_ body: @escaping () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }
}
