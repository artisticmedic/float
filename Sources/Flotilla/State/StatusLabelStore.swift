import SwiftUI
import os.log

/// One user-defined status label: a name + one of six fixed palette colors. `id` is a stable
/// UUID string minted at creation — it is what `MetadataStore` stores per lane, so renaming or
/// recoloring a label reflects everywhere it is assigned without touching lane metadata.
struct StatusLabel: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    /// Index into `StatusLabelStore.palette` (0..<6). Stored (not the Color itself) so the
    /// palette can be tuned later without rewriting persisted labels.
    var colorIndex: Int
}

/// The managed set of status labels: create / rename / recolor / delete. Persisted
/// as a JSON array in `UserDefaults` so the palette survives relaunch. Owned by
/// `AppCoordinator` so the overlay, the menu bar, and the Manage Labels window all
/// share one instance; `@ObservedObject` re-renders every consumer on any mutation.
final class StatusLabelStore: ObservableObject {
    /// Colors for status dots and picker swatches; label text uses the UI's ink colors.
    /// Keep index order stable so persisted color choices retain their meaning.
    static let palette: [Color] = [
        Color(hex: 0x1A73E8),  // 0 Blue
        Color(hex: 0xEA4335),  // 1 Red
        Color(hex: 0xF29900),  // 2 Amber
        Color(hex: 0x34A853),  // 3 Green
        Color(hex: 0xA142F4),  // 4 Purple
        Color(hex: 0x12B5CB),  // 5 Cyan
    ]

    /// Palette color for a stored index; out-of-range → gray (never crashes on a stale index).
    static func color(for index: Int) -> Color {
        palette.indices.contains(index) ? palette[index] : .gray
    }

    private static let storageKey = "flotilla.statusLabels.v1"

    /// The label set. `private(set)` so mutation only flows through the API below (which
    /// persists); reads are free. Each `@Published` write re-renders observers.
    @Published private(set) var labels: [StatusLabel]

    private let defaults: UserDefaults
    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "labels")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([StatusLabel].self, from: data) {
            self.labels = decoded
        } else {
            self.labels = []
        }
        log.info("StatusLabelStore init — labels=\(self.labels.count, privacy: .public)")
    }

    /// Resolve a label by its stored id (or nil id / unknown id → nil, i.e. no chip). A lane
    /// referencing a deleted label lands here and renders no chip.
    func label(for id: String?) -> StatusLabel? {
        guard let id else { return nil }
        return labels.first { $0.id == id }
    }

    /// Create a new label from a trimmed name + clamped color index. Returns it so the caller
    /// (Manage Labels window) can assign it immediately. A blank name is allowed but discouraged
    /// by the UI — the store does not reject it (the chip just shows empty text).
    @discardableResult
    func create(name: String, colorIndex: Int) -> StatusLabel {
        let label = StatusLabel(
            id: UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            colorIndex: clampColor(colorIndex)
        )
        labels.append(label)
        persist()
        return label
    }

    func rename(id: String, to name: String) {
        guard let i = labels.firstIndex(where: { $0.id == id }) else { return }
        labels[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        persist()
    }

    func setColor(id: String, to colorIndex: Int) {
        guard let i = labels.firstIndex(where: { $0.id == id }) else { return }
        labels[i].colorIndex = clampColor(colorIndex)
        persist()
    }

    /// Delete a label. Any lane still referencing its id renders no chip (dangling-id → nil).
    func delete(id: String) {
        labels.removeAll { $0.id == id }
        persist()
    }

    private func clampColor(_ i: Int) -> Int { min(max(i, 0), Self.palette.count - 1) }

    private func persist() {
        guard let data = try? JSONEncoder().encode(labels) else {
            log.error("StatusLabelStore persist failed — encode error")
            return
        }
        defaults.set(data, forKey: Self.storageKey)
    }
}
