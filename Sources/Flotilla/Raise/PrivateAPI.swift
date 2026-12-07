import ApplicationServices
import CoreGraphics
import CoreServices  // ProcessSerialNumber, GetProcessForPID, noErr
import Foundation
import os.log

/// Private/undocumented symbols the `_SLPS` raise fallback needs, resolved at
/// runtime via `dlsym` so a **missing symbol degrades to "primary only"** instead of
/// failing to link or crashing.
///
/// ## Private-API acceptance
/// These are App-Store-unsafe but standard for direct/notarized distribution — the
/// same functions AltTab and yabai use. Flotilla ships directly (not MAS), so this
/// is acceptable. Every entry point here is
/// guarded: if `dlopen`/`dlsym` can't find a symbol on some future macOS, the
/// corresponding accessor returns `nil`/`false` and `RaiseEngine` stays on the
/// public-API primary path.
///
/// Symbols:
/// - `_AXUIElementGetWindow(AXUIElement, out CGWindowID) -> AXError` — the AltTab/yabai
///   path to obtain a window's `CGWindowID` from its `AXUIElement`. There is **no**
///   public AX→CGWindowID call; this is the named function the raise fallback requires.
///   Lives in HIServices (already loaded via ApplicationServices) → resolved against
///   the global handle.
/// - `_SLPSSetFrontProcessWithOptions(inout PSN, CGWindowID, UInt32) -> CGError` and
///   `SLPSPostEventRecordTo(inout PSN, UnsafePointer<UInt8>) -> CGError` — SkyLight;
///   resolved from `/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight`.
enum PrivateAPI {
    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "privateapi")

    // MARK: - C function-pointer shapes

    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias SetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private typealias PostEventFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> CGError
    // `GetProcessForPID` is annotated unavailable-in-Swift on modern SDKs, so we
    // resolve the still-present C symbol via dlsym instead of calling it directly.
    private typealias GetPSNFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    // MARK: - Handles & lazily-resolved symbols

    /// `RTLD_DEFAULT` — searches every image already loaded in the process. The app
    /// links ApplicationServices + CoreServices, so both are normally loaded and this
    /// alone resolves the AX/PSN symbols; the explicit framework handles below are a
    /// load-order-independent safety net (verified: with those images loaded,
    /// `_AXUIElementGetWindow` and `GetProcessForPID` resolve via RTLD_DEFAULT).
    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

    private static func open(_ path: String, _ label: String) -> UnsafeMutableRawPointer? {
        let handle = dlopen(path, RTLD_NOW)
        if handle == nil { log.error("dlopen \(label, privacy: .public) failed") }
        return handle
    }

    private static let skylight = open("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", "SkyLight")
    private static let applicationServices = open("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", "ApplicationServices")
    private static let hiServices = open("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", "HIServices")
    private static let coreServices = open("/System/Library/Frameworks/CoreServices.framework/CoreServices", "CoreServices")

    // C fn `_AXUIElementGetWindow` → Mach-O `__AXUIElementGetWindow` → dlsym name
    // "_AXUIElementGetWindow". The double-underscore variant is a belt-and-suspenders
    // second guess. Lives in HIServices (under the ApplicationServices umbrella).
    private static let getWindowFn: GetWindowFn? =
        resolve(["_AXUIElementGetWindow", "__AXUIElementGetWindow"], handles: [rtldDefault, hiServices, applicationServices], label: "_AXUIElementGetWindow")

    // C fns `_SLPS…` → dlsym names without the compiler underscore first (SkyLight).
    private static let setFrontFn: SetFrontFn? =
        resolve(["SLPSSetFrontProcessWithOptions", "_SLPSSetFrontProcessWithOptions"], handles: [skylight], label: "_SLPSSetFrontProcessWithOptions")

    private static let postEventFn: PostEventFn? =
        resolve(["SLPSPostEventRecordTo", "_SLPSPostEventRecordTo"], handles: [skylight], label: "SLPSPostEventRecordTo")

    // Deprecated Process Manager call in CoreServices.
    private static let getPSNFn: GetPSNFn? =
        resolve(["GetProcessForPID", "_GetProcessForPID"], handles: [rtldDefault, coreServices], label: "GetProcessForPID")

    /// Human-readable resolution report for logging on first fallback.
    static var availabilityReport: String {
        "getWindow=\(getWindowFn != nil) setFront=\(setFrontFn != nil) postEvent=\(postEventFn != nil)"
    }

    private static func resolve<T>(_ names: [String], handles: [UnsafeMutableRawPointer?], label: String) -> T? {
        for handle in handles {
            for name in names {
                if let sym = dlsym(handle, name) {
                    return unsafeBitCast(sym, to: T.self)
                }
            }
        }
        log.error("private symbol not resolved: \(label, privacy: .public) — fallback degrades")
        return nil
    }

    // MARK: - Guarded entry points

    /// Resolve the target window's `CGWindowID` from its `AXUIElement`.
    /// Returns `nil` if the symbol is missing, the call errors, or the id is 0.
    static func windowID(of axWindow: AXUIElement) -> CGWindowID? {
        guard let getWindowFn else { return nil }
        var wid: CGWindowID = 0
        let err = getWindowFn(axWindow, &wid)
        guard err == .success, wid != 0 else {
            log.error("_AXUIElementGetWindow err=\(err.rawValue, privacy: .public) wid=\(wid, privacy: .public)")
            return nil
        }
        return wid
    }

    /// `kCPSUserGenerated`, the `mode` yabai and AltTab pass: the switch counts as user-initiated.
    static let userGeneratedMode: UInt32 = 0x200

    /// `_SLPSSetFrontProcessWithOptions` — mark the given process+window front.
    /// Returns `false` if the symbol is missing or the call errors.
    @discardableResult
    static func setFrontProcess(_ psn: inout ProcessSerialNumber, windowID wid: CGWindowID, mode: UInt32) -> Bool {
        guard let setFrontFn else { return false }
        let err = setFrontFn(&psn, wid, mode)
        if err != .success { log.error("_SLPSSetFrontProcessWithOptions err=\(err.rawValue, privacy: .public)") }
        return err == .success
    }

    /// Post the two synthetic activation events AltTab uses to make a window key
    /// (`makeKeyWindow`). No-op if `SLPSPostEventRecordTo` is missing.
    ///
    /// Byte layout (248-byte record, per AltTab): `[0x04]=0xf8`, `[0x08]=event type`
    /// (0x01 then 0x02), `[0x3a]=0x10`, the `CGWindowID` at `[0x3c]`, and `0xff`×16 at
    /// `[0x20]`. The buffer is 0x100 bytes, zeroed past the record: WindowServer on
    /// macOS 14.7.4+ reads beyond 0xf8 (karinushka/paneru#123).
    static func makeKeyWindow(_ psn: inout ProcessSerialNumber, windowID wid: CGWindowID) {
        guard let postEventFn else { return }
        var widLE = wid
        func send(eventType: UInt8) {
            var bytes = [UInt8](repeating: 0, count: 0x100)
            bytes[0x04] = 0xf8
            bytes[0x08] = eventType
            bytes[0x3a] = 0x10
            withUnsafeBytes(of: &widLE) { widBytes in
                for i in 0..<MemoryLayout<CGWindowID>.size { bytes[0x3c + i] = widBytes[i] }
            }
            for i in 0..<0x10 { bytes[0x20 + i] = 0xff }
            bytes.withUnsafeBufferPointer { buf in
                _ = postEventFn(&psn, buf.baseAddress!)
            }
        }
        send(eventType: 0x01)
        send(eventType: 0x02)
    }

    /// Get the `ProcessSerialNumber` for a pid (deprecated Process Manager call, still
    /// the only route the private path uses). Returns `nil` on failure.
    static func processSerialNumber(forPID pid: pid_t) -> ProcessSerialNumber? {
        guard let getPSNFn else { return nil }
        var psn = ProcessSerialNumber()
        let status = getPSNFn(pid, &psn)
        guard status == noErr else {
            log.error("GetProcessForPID(\(pid, privacy: .public)) status=\(status, privacy: .public)")
            return nil
        }
        return psn
    }
}
