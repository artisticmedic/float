import Foundation
import os.log

/// User-owned metadata for one lane. Every field is optional/absent by default; a blank
/// field is stored as `nil` (cleared) rather than `""` so `isEmpty` can prune dead entries.
struct LaneMetadata: Codable, Equatable {
    /// Custom rename — overrides the resolved `label` in the cell when non-nil.
    var customLabel: String?
    /// Freeform note — the caption under the label.
    var note: String?
    /// Assigned status label id (into `StatusLabelStore`); nil = no chip.
    var statusLabelID: String?

    static let empty = LaneMetadata(customLabel: nil, note: nil, statusLabelID: nil)

    var isEmpty: Bool {
        (customLabel?.isEmpty ?? true) && (note?.isEmpty ?? true) && (statusLabelID?.isEmpty ?? true)
    }

    /// The lane's display title (single source of truth for both the cell caption and the editor
    /// header): a non-empty custom rename overrides the resolved label; else the resolved label;
    /// else "Untitled window".
    func displayTitle(fallbackLabel: String) -> String {
        customLabel.trimmedNonEmpty ?? fallbackLabel.trimmedNonEmpty ?? "Untitled window"
    }
}

/// Per-lane metadata keyed by the SAME durable identity as `SlotStore`: the
/// standardized `worktree` path when the lane joined a registry entry (**persisted**), else a
/// session-only `pid:<n>` fallback (**not persisted** — a reused pid must never inherit a dead
/// lane's rename/note/status, exactly mirroring SlotStore's durability split).
///
/// Owned by `AppCoordinator`. `@ObservedObject` consumers (`GridCellView`, the Manage
/// Labels window) call `metadata(for:)` in their body and re-render on any `@Published` write.
final class MetadataStore: ObservableObject {
    private static let storageKey = "flotilla.laneMeta.worktree.v1"

    /// Persisted worktree-keyed metadata. `@Published` so a write re-renders observers.
    @Published private var worktreeMeta: [String: LaneMetadata]
    /// Session-only pid-keyed metadata (never persisted). Also `@Published` for live re-render.
    @Published private var sessionMeta: [String: LaneMetadata] = [:]

    private let defaults: UserDefaults
    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "meta")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: LaneMetadata].self, from: data) {
            self.worktreeMeta = decoded
        } else {
            self.worktreeMeta = [:]
        }
        log.info("MetadataStore init — persisted lanes=\(self.worktreeMeta.count, privacy: .public)")
    }

    /// Current metadata for a lane identity key (`.empty` if none). Routes to the persisted or
    /// session map by the key's `pid:` prefix — the same test SlotStore uses.
    func metadata(for key: String) -> LaneMetadata {
        isPersisted(key) ? (worktreeMeta[key] ?? .empty) : (sessionMeta[key] ?? .empty)
    }

    func setCustomLabel(_ value: String?, for key: String) {
        update(key) { $0.customLabel = value.trimmedNonEmpty }
    }

    // `LaneMetadata.note` stays so already-stored notes survive the Codable round-trip rather
    // than being dropped on the next write — but nothing reads or writes it any more.

    /// Assign (or clear, with nil/empty) the lane's status label id. Not trimmed — it is an
    /// opaque UUID string from `StatusLabelStore`.
    func setStatus(_ id: String?, for key: String) {
        update(key) { $0.statusLabelID = (id?.isEmpty ?? true) ? nil : id }
    }

    /// Read-modify-write one lane's metadata, routing to persisted vs session storage and
    /// pruning the entry entirely when it becomes empty (so the maps stay bounded).
    private func update(_ key: String, _ mutate: (inout LaneMetadata) -> Void) {
        var meta = metadata(for: key)
        mutate(&meta)
        if isPersisted(key) {
            if meta.isEmpty { worktreeMeta.removeValue(forKey: key) } else { worktreeMeta[key] = meta }
            persist()
        } else {
            if meta.isEmpty { sessionMeta.removeValue(forKey: key) } else { sessionMeta[key] = meta }
        }
    }

    /// A key is durable (persisted) unless it is the session-only pid fallback — the same rule
    /// as `SlotStore.isWorktreeKey`.
    private func isPersisted(_ key: String) -> Bool { !key.hasPrefix("pid:") }

    private func persist() {
        guard let data = try? JSONEncoder().encode(worktreeMeta) else {
            log.error("MetadataStore persist failed — encode error")
            return
        }
        defaults.set(data, forKey: Self.storageKey)
    }
}
