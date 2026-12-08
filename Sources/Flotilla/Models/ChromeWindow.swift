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

    let browserName: String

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
        browserName: String = "",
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
        self.browserName = browserName
        self.label = label
        self.frame = frame
        self.isMinimized = isMinimized
        self.slotIndex = slotIndex
        self.identityKey = identityKey
        self.slotKey = slotKey
        self.lane = lane
        self.isSlotOwner = isSlotOwner
    }

    struct CardText: Equatable {
        let primary: String
        let secondary: String?
        let isFallback: Bool
    }

    // Longest first so "Google Chrome for Testing" matches before "Google Chrome" when browserName is empty.
    private static let browserTitleSuffixes = [
        "Google Chrome for Testing",
        "Google Chrome Canary",
        "Google Chrome Beta",
        "Google Chrome Dev",
        "Google Chrome",
    ]
    private static let titleSeparators = [" - ", " – "]
    private static let modeSuffixes: [(suffix: String, label: String)] = [
        (" (Incognito)", "Incognito"),
        (" (Guest)", "Guest"),
    ]

    private static func brandsToStrip(for browserName: String) -> [String] {
        guard let owner = browserName.trimmedNonEmpty else {
            return browserTitleSuffixes
        }
        // Only strip the owning Chrome channel; a PWA's localized name never matches a Chrome channel.
        return browserTitleSuffixes.contains(owner) ? [owner] : []
    }

    private static func isAmbiguousProfileTail(_ profile: String) -> Bool {
        titleSeparators.contains { profile.contains($0) } || browserTitleSuffixes.contains(profile)
    }

    func cardText(fallbackLabel: String) -> CardText {
        Self.parseCardText(title: title, browserName: browserName, fallbackLabel: fallbackLabel)
    }

    static func parseCardText(title: String, browserName: String, fallbackLabel: String) -> CardText {
        let fallback = browserName.trimmedNonEmpty ?? fallbackLabel.trimmedNonEmpty ?? "Google Chrome"
        guard let raw = title.trimmedNonEmpty else {
            return CardText(primary: fallback, secondary: nil, isFallback: true)
        }

        let brands = brandsToStrip(for: browserName)
        guard !brands.isEmpty else {
            return CardText(primary: raw, secondary: nil, isFallback: false)
        }

        for brand in brands {
            if raw == brand {
                return CardText(primary: brand, secondary: nil, isFallback: true)
            }
            for mode in modeSuffixes where raw == "\(brand)\(mode.suffix)" {
                return CardText(primary: brand, secondary: mode.label, isFallback: true)
            }
        }

        for brand in brands {
            for sep in titleSeparators {
                let trimmedSep = sep.trimmingCharacters(in: .whitespaces)
                for mode in modeSuffixes {
                    let suffix = "\(sep)\(brand)\(mode.suffix)"
                    if raw.hasSuffix(suffix) {
                        let page = String(raw.dropLast(suffix.count)).trimmedNonEmpty
                        return CardText(primary: page ?? brand, secondary: mode.label, isFallback: page == nil)
                    }
                    if raw == "\(trimmedSep) \(brand)\(mode.suffix)" {
                        return CardText(primary: brand, secondary: mode.label, isFallback: true)
                    }
                }
                let suffix = "\(sep)\(brand)"
                if raw.hasSuffix(suffix) {
                    let page = String(raw.dropLast(suffix.count)).trimmedNonEmpty
                    return CardText(primary: page ?? brand, secondary: nil, isFallback: page == nil)
                }
                if raw == "\(trimmedSep) \(brand)" {
                    return CardText(primary: brand, secondary: nil, isFallback: true)
                }
            }
        }

        // Pick the rightmost match across candidate brands so a channel named earlier in the page title cannot win.
        var bestProfileMatch: (brand: String, range: Range<String.Index>)?
        for brand in brands {
            for left in titleSeparators {
                for right in titleSeparators {
                    let marker = "\(left)\(brand)\(right)"
                    guard let range = raw.range(of: marker, options: .backwards) else { continue }
                    if let current = bestProfileMatch {
                        if range.upperBound > current.range.upperBound
                            || (range.upperBound == current.range.upperBound && brand.count > current.brand.count) {
                            bestProfileMatch = (brand, range)
                        }
                    } else {
                        bestProfileMatch = (brand, range)
                    }
                }
            }
        }
        if let match = bestProfileMatch {
            let page = String(raw[..<match.range.lowerBound]).trimmedNonEmpty
            let profile = String(raw[match.range.upperBound...]).trimmedNonEmpty
            if let profile, !isAmbiguousProfileTail(profile) {
                if let page {
                    return CardText(primary: page, secondary: profile, isFallback: false)
                }
                return CardText(primary: profile, secondary: nil, isFallback: true)
            }
            return CardText(primary: raw, secondary: nil, isFallback: false)
        }

        for brand in brands {
            for left in titleSeparators {
                let trimmedLeft = left.trimmingCharacters(in: .whitespaces)
                for right in titleSeparators {
                    let leadingMarker = "\(trimmedLeft) \(brand)\(right)"
                    if raw.hasPrefix(leadingMarker) {
                        let profile = String(raw.dropFirst(leadingMarker.count)).trimmedNonEmpty
                        if let profile, !isAmbiguousProfileTail(profile) {
                            return CardText(primary: profile, secondary: nil, isFallback: true)
                        }
                        return CardText(primary: raw, secondary: nil, isFallback: false)
                    }
                }
            }
        }

        return CardText(primary: raw, secondary: nil, isFallback: false)
    }
}
