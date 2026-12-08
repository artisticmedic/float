import Foundation

/// Pure resolver for a `ChromeWindow`'s display label.
///
/// Given a live window and the registry entry that joined to it **by pid** (or `nil`
/// when no entry matched), produce the caption string the overlay cell shows. The
/// resolution is a strict precedence chain — the first non-empty source wins:
///
///   1. `entry.label`            — the explicit label the writer chose (highest).
///   2. `entry.ticket`           — e.g. `APP-123`.
///   3. basename of `entry.worktree` — the lane's directory name.
///   4. `lane.surface`           — the terminal lane: a cmux tab (`◑ e branch`) or a Rex pane.
///   5. `window.title`           — the parsed Chrome page title (preserving profile/mode discriminator).
///   6. `"untitled"`             — nothing usable anywhere.
///
/// The cmux surface sits below the registry and above the title because it names the LANE (the
/// agent the user is watching) while the title names whatever page that lane happens to be on — but a
/// registry entry, when one joins, is still the more deliberate label of the two.
///
/// Except an `agent` entry: its writer records the lane it looked up once, at launch. The
/// live surface answers the same question better, so for those it moves to the top.
///
/// Empty and whitespace-only strings are treated as **absent** at every step, so a
/// registry entry with `label: ""` falls through to `ticket`, and so on.
///
/// This join is pid-only. The `entry` argument was looked up by
/// `entriesByPid[window.pid]` and nothing else — no `_AXUIElementGetWindow`, no
/// CGWindowID, no title/bounds matching participates in identity here.
enum LabelResolver {
    static func resolve(window: ChromeWindow, entry: RegistryEntry?, lane: LaneInfo? = nil) -> String {
        if entry?.agent == true, let surface = lane?.surface.trimmedNonEmpty { return surface }
        if let label = entry?.label.trimmedNonEmpty { return label }
        if let ticket = entry?.ticket.trimmedNonEmpty { return ticket }
        if let worktree = entry?.worktree.trimmedNonEmpty {
            if let basename = URL(fileURLWithPath: worktree).lastPathComponent.trimmedNonEmpty { return basename }
        }
        if let surface = lane?.surface.trimmedNonEmpty { return surface }
        let cardText = ChromeWindow.parseCardText(
            title: window.title, browserName: window.browserName, fallbackLabel: ""
        )
        if !cardText.isFallback {
            if let secondary = cardText.secondary {
                return "\(cardText.primary) · \(secondary)"
            }
            return cardText.primary
        }
        if let secondary = cardText.secondary {
            return "untitled · \(secondary)"
        }
        return "untitled"
    }
}
