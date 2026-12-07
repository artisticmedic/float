import Combine
import Foundation
import os.log

/// Keeps rename drafts and modal state through grid identity resets and new summons.
final class OverlayEditState: ObservableObject {
    struct Request {
        /// Per-card identity; two windows in the same lane must not open two rename fields.
        let slotKey: String
    }

    @Published var editing: Request?

    /// The draft survives a cell being recreated by a window-ID change.
    @Published var draftLabel: String = ""
    private var renameDraftKey: String?
    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "editor")

    /// Non-nil = the in-overlay **New Status** create panel is open; the value is the lane identity
    /// the freshly-created status auto-assigns to (the lane whose right-click menu opened it). Held
    /// here (not in a view `@State`) so it survives a grid identity reset and the key monitor can
    /// read it. Independent of `editing` — created from the quick Status ▸ menu, not the Edit panel.
    @Published var newStatusForKey: String?
    @Published var newStatusName = ""
    @Published var newStatusColorIndex = 0
    private var newStatusDraftKey: String?

    /// True while *any* in-overlay modal (Edit Lane or New Status) is open — the key monitor
    /// suspends digit/Esc *raise* for both so typed text reaches the fields and Esc cancels.
    var isModal: Bool { editing != nil || newStatusForKey != nil }

    /// Open the editor for `request`, seeding the draft from the lane's current custom label.
    func begin(_ request: Request, label: String) {
        if renameDraftKey != request.slotKey { draftLabel = label }
        renameDraftKey = request.slotKey
        editing = request
        log.info("rename began — key=\(request.slotKey, privacy: .public)")
    }

    func cancel() {
        editing = nil
        renameDraftKey = nil
        draftLabel = ""
    }

    /// Open the New Status create panel; the result assigns to `key` (the right-clicked lane).
    func beginNewStatus(for key: String) {
        if newStatusDraftKey != key {
            newStatusName = ""
            newStatusColorIndex = 0
        }
        newStatusDraftKey = key
        newStatusForKey = key
        log.info("new status began — key=\(key, privacy: .public)")
    }

    func cancelNewStatus() {
        newStatusForKey = nil
        newStatusDraftKey = nil
        newStatusName = ""
        newStatusColorIndex = 0
    }

    func cancelTopmostModal() {
        if newStatusForKey != nil {
            cancelNewStatus()
        } else {
            cancel()
        }
    }

    func dismiss(preservingDrafts: Bool) {
        guard !preservingDrafts else { return }
        cancel()
        cancelNewStatus()
    }

    /// A temporarily missing target must not leave an invisible modal blocking grid shortcuts.
    func reconcile(liveSlotKeys: Set<String>, liveLaneKeys: Set<String>) {
        if let editing, !liveSlotKeys.contains(editing.slotKey) { self.editing = nil }
        if let key = newStatusForKey, !liveLaneKeys.contains(key) { newStatusForKey = nil }
    }
}
