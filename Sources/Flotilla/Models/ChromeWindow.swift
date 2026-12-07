import ApplicationServices
import CoreGraphics
import Foundation

/// A single standard Chrome browser window discovered via the Accessibility API.
struct ChromeWindow: Identifiable {
    /// Stable per-session identity for SwiftUI diffing. Enumeration mints this.
    let id: UUID

    /// The owning process. Raise matches `NSRunningApplication` by this pid and
    /// **never** by bundle id (all fleet members share one bundle id).
    let pid: pid_t

    /// `AXUIElementCreateApplication(pid)` — the app-level AX element. Used to set
    /// `kAXFrontmost` during raise.
    let appElement: AXUIElement

    /// The AX element for this specific window. Target of `kAXRaiseAction` /
    /// `kAXMain`.
    let axWindow: AXUIElement

    let title: String

    /// Resolved display label for the cell. The coordinator sets this in place
    /// after enumeration by joining the registry entry for `pid` through
    /// `LabelResolver.resolve(window:entry:)`. A `var` — not a
    /// fresh `id` — so the coordinator mutates it while preserving `id` (SwiftUI
    /// diffing depends on `id` stability). Defaults to `""`; `GridCellView` guards
    /// empty → "Untitled window".
    var label: String

    /// Window frame in AX coordinates: **top-left origin, global** (differs from
    /// NSWindow/CGWindow bottom-left — convert when crossing frameworks).
    let frame: CGRect

    /// Whether the window is genie'd to the Dock (`kAXMinimizedAttribute`).
    let isMinimized: Bool

    /// Position in the fixed grid (0-based).
    let slotIndex: Int

    /// Durable lane identity: `SlotStore.identityKey(for:entry:)` — the
    /// standardized `worktree` path when the pid joins a registry entry, else the session
    /// `pid:<n>` fallback. Set by the coordinator alongside `label`, and carried through
    /// `SlotStore.rebuilt`. This is the write-target key for all user metadata
    /// (`MetadataStore`) so a context-menu edit addresses the right lane. Defaults to `""`.
    var identityKey: String

    /// Durable **slot** identity — what the grid orders by, as distinct from `identityKey`, which
    /// is the **lane** identity user metadata hangs off. They are the same string for a lane's
    /// oldest window; every additional window of that lane gets a session-only
    /// `dup:<lane>#<CGWindowID>` key (`SlotStore.duplicateSlotKey`) so it holds a slot of its own
    /// and is individually reorderable, while still sharing the lane's name/status/label. Stamped
    /// by the coordinator at enumerate time and carried through `SlotStore.rebuilt`. Empty means
    /// "not stamped" — `SlotStore` then falls back to the lane key.
    var slotKey: String

    /// The terminal lane (cmux or Rex) this window's Chrome instance belongs to, plus its dev-server ports.
    /// Resolved from live process state by `LaneAttribution` — the process tree answers the same
    /// question as the registry without a writer. Per-PID, so two windows of one Chrome share a lane and a port, which is
    /// correct: they are the same lane. `nil` when no terminal lane owns the instance.
    var lane: LaneInfo?

    /// Whether this window owns its identity's durable slot. A lane's PRIMARY window is the
    /// owner; a second+ window of the same lane (a duplicate appended by `SlotStore`) is not. Only
    /// an owner can be reordered — "Move to slot" is keyed by identity and can't address a duplicate
    /// individually — so the overlay hides Move for non-owners. Set by `SlotStore.place`.
    var isSlotOwner: Bool

    /// The key that identifies this window as a CARD — its slot identity, falling back to the lane
    /// when unstamped. Used to open the inline editor on exactly one card (an unstamped fleet has
    /// one window per lane, so the lane key is unambiguous there).
    var editorKey: String { slotKey.isEmpty ? identityKey : slotKey }

    init(
        id: UUID = UUID(),
        pid: pid_t,
        appElement: AXUIElement,
        axWindow: AXUIElement,
        title: String,
        label: String = "",
        frame: CGRect,
        isMinimized: Bool,
        slotIndex: Int,
        identityKey: String = "",
        slotKey: String = "",
        lane: LaneInfo? = nil,
        isSlotOwner: Bool = true
    ) {
        self.id = id
        self.pid = pid
        self.appElement = appElement
        self.axWindow = axWindow
        self.title = title
        self.label = label
        self.frame = frame
        self.isMinimized = isMinimized
        self.slotIndex = slotIndex
        self.identityKey = identityKey
        self.slotKey = slotKey
        self.lane = lane
        self.isSlotOwner = isSlotOwner
    }
}
