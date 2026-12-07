import AppKit

/// The borderless, non-activating full-screen overlay window.
///
/// An `NSPanel` (not `NSWindow`) because panels can become **key** — and therefore
/// receive mouse/keyboard events — *without activating the app*.
/// Flotilla is `LSUIElement` and must never become the Dock-frontmost app: the app
/// the user was in stays *active* while this panel is merely *key*, so the raise
/// handoff can front the picked Chrome window from the right source.
///
/// Config:
///   - `styleMask` `.nonactivatingPanel` + `.borderless`
///   - `level` `.screenSaver` (above normal app windows; safe — escalate toward
///     `CGShieldingWindowLevel()` only if something covers it)
///   - `collectionBehavior` join-all-Spaces + full-screen-auxiliary + stationary
///     (shows on the active Space, including over full-screen apps; not dragged
///     between Spaces)
///   - clear / non-opaque / no shadow, floating panel
final class OverlayPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )

        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isFloatingPanel = true

        // The panel hosts a dimmed full-screen background + interactive cells; it must
        // capture events, so it needs to be able to become key (nonactivating means it
        // does so without activating the app).
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        // The overlay is a dark UI (glass over a near-black scrim) regardless of system theme, so pin
        // it to the dark appearance. Without this, AppKit-backed controls in the overlay (the
        // rename/note TextField) follow the SYSTEM appearance and render black text/caret on the dark
        // field in Light Mode. (Full light/dark theme-awareness, if wanted, would revisit this.)
        appearance = NSAppearance(named: .darkAqua)
    }

    /// A borderless panel returns `false` by default; override so the panel can receive
    /// key events (1-9 / Esc) while staying non-activating.
    override var canBecomeKey: Bool { true }

    /// Never becomes *main* — that is reserved for real app windows; the panel is a
    /// transient overlay.
    override var canBecomeMain: Bool { false }

}
