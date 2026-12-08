import CoreGraphics
import Foundation
import os.log

/// Durable, identity-keyed fixed-slot map.
///
/// Each Chrome lane holds the **same** grid slot across summons and across app
/// restarts (muscle memory), keyed to a durable identity rather than pid:
///   - The slot key is the lane's `worktree` path (resolved from the
///     pid→registry join), standardized to one canonical form. pid changes on every
///     relaunch, so keying by pid would lose the slot; the worktree path is stable
///     across restarts and re-spins. Windows with no registry entry fall back to a
///     **session-only** `pid:<n>` key (session-stable, never persisted — a reused pid
///     must never inherit a dead session's slot).
///   - The `worktree → slotIndex` map (plus its `lastSeenSeq`s and
///     the monotonic counter) is persisted in `UserDefaults` under versioned keys and
///     reloaded on init, so a re-launched lane (same worktree, new pid) reclaims its
///     original slot by identity.
///   - **Gap lifecycle = COMPACT / recycle-oldest.** Slots are **NOT**
///     tied to worktree-dir existence (closing a lane usually keeps the worktree on disk, so a
///     "gap while dir exists" policy accumulates empty space: close 5 / open 4 → 9 slots
///     with 5 holes). Instead every identity carries a
///     persisted `lastSeenSeq`, bumped every summon it is live. A live identity keeps its
///     remembered slot when that slot is free this summon; a new/needy live identity is
///     granted the **oldest-vacated** slot (the lowest-`lastSeenSeq` slot no live identity
///     holds this summon), evicting that stale identity from the map so the map stays
///     bounded; only if NO vacated slot exists does it append a fresh index (max+1).
///   - **Slots are an ORDER, not positions (no gap cells).** After placement,
///     slots are **compacted to 0…n-1** (ascending placed order) and the map rewritten, so
///     the grid never renders a blank placeholder for a closed lane. What
///     stays durable is the **relative order**: a stable fleet keeps its arrangement across
///     summons/restarts, and a returning lane re-enters ranked by its remembered slot.
///
/// `UserDefaults` is injectable so `debugSelfCheck()` can run against an isolated suite.
final class SlotStore {
    private static let subsystem = "com.timgailey.flotilla"

    /// Versioned persistence keys. Bump a suffix if the stored shape ever changes
    /// so an old value is ignored rather than mis-decoded. The slot map keeps its `v1` key
    /// so an existing user's muscle-memory slots survive the upgrade to the recycle policy;
    /// pre-upgrade maps simply have no seqs (they default to 0 = oldest, recycled first).
    static let worktreeMapKey = "flotilla.slotMap.worktree.v1"
    static let worktreeSeqKey = "flotilla.slotSeq.worktree.v1"
    static let nextSeqKey = "flotilla.slotSeq.next.v1"

    private let defaults: UserDefaults
    private let log = Logger(subsystem: SlotStore.subsystem, category: "slots")

    /// Persisted `worktree(standardized) → 0-based slot`. Loaded on init,
    /// written back on every mutation via `persist()`.
    private(set) var worktreeSlots: [String: Int]

    /// Persisted `worktree(standardized) → lastSeenSeq`. The seq is bumped
    /// to a fresh `nextSeq` every summon the identity is live; a vacated slot's seq (frozen
    /// at the last summon it was live) is what orders recycling — lowest seq = oldest vacate
    /// = recycled first. Missing entries (pre-upgrade map) default to 0 (oldest).
    private var worktreeSeqs: [String: Int]

    /// Monotonic counter handing out `lastSeenSeq` values. Persisted so the
    /// vacate ordering survives an app restart. Starts at 1 so 0 stays the "unknown / oldest"
    /// sentinel for pre-upgrade entries.
    private var nextSeq: Int

    /// Session-only `pid:<n> → slot` fallback. Never persisted: across restarts a
    /// pid can be reused by an unrelated process, so a persisted pid slot would be a
    /// muscle-memory lie. Registry-less windows are best-effort and may reshuffle across
    /// app restarts (acceptable — the real fleet is registry-backed).
    private var sessionSlots: [String: Int] = [:]

    /// Only keys in the last placed fleet participate in insertion. Closed lanes can share a
    /// remembered index with a live duplicate, but must not be shifted or evicted by its move.
    private var liveSlotKeys: Set<String> = []

    /// Session-only `pid:<n> → lastSeenSeq` fallback (mirrors `sessionSlots`; not persisted).
    /// Participates in recycle ordering within a session exactly like the worktree seqs.
    private var sessionSeqs: [String: Int] = [:]

    /// Set whenever *persisted* state (worktree slots/seqs or `nextSeq`) changes during an
    /// `assign`; drives a single `persist()` at the end. Session-only state never sets it.
    private var dirty = false

    /// Serializes `assign` so it is the sole, ordered owner of the mutable maps
    /// (`worktreeSlots` / `sessionSlots` / seqs / `nextSeq` / `dirty`) and the `persist()`
    /// write. Overlapping summon/reload spawn parallel `Task.detached` that each
    /// call `assign`; those dictionaries are not thread-safe, so an unguarded concurrent
    /// mutation crashes or tears the persisted map. Every `assign` takes this lock end-to-end;
    /// the private helpers it calls (`persist`/`recycleOldestOrAppend`/`bumpSeq`) never
    /// re-lock, so there is no re-entrancy.
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Load persisted state. A missing / wrong-typed value degrades to empty rather than
        // throwing — a corrupt map must never crash summon.
        if let raw = defaults.dictionary(forKey: SlotStore.worktreeMapKey) as? [String: Int] {
            self.worktreeSlots = raw
        } else {
            self.worktreeSlots = [:]
        }
        if let raw = defaults.dictionary(forKey: SlotStore.worktreeSeqKey) as? [String: Int] {
            self.worktreeSeqs = raw
        } else {
            self.worktreeSeqs = [:]
        }
        let storedNext = defaults.integer(forKey: SlotStore.nextSeqKey)  // 0 if absent
        self.nextSeq = storedNext > 0 ? storedNext : 1
        log.info("SlotStore init — persisted worktree slots=\(self.worktreeSlots.count, privacy: .public) nextSeq=\(self.nextSeq, privacy: .public)")
    }

    /// Write the persisted state (worktree slots + seqs + monotonic counter) back to
    /// `UserDefaults`. Called once per `assign` when `dirty`. The session (pid) maps are
    /// intentionally NOT persisted.
    private func persist() {
        defaults.set(worktreeSlots, forKey: SlotStore.worktreeMapKey)
        defaults.set(worktreeSeqs, forKey: SlotStore.worktreeSeqKey)
        defaults.set(nextSeq, forKey: SlotStore.nextSeqKey)
    }

    func identityKey(for pid: pid_t, entry: RegistryEntry?) -> String {
        if let worktree = entry?.worktree, !worktree.isEmpty {
            return SlotStore.standardize(worktree)
        }
        return "pid:\(pid)"
    }

    /// Canonicalize a worktree path to one stable key. `standardizingPath` expands `~`,
    /// removes redundant `/`, and resolves `.`/`..` so the same lane always produces the same
    /// persisted key across summons and restarts.
    static func standardize(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// The **slot** key for a lane's second+ window: `dup:<lane>#<CGWindowID>`. Distinct
    /// from the lane's `identityKey`, which every window of the lane keeps sharing — this key only
    /// buys the window a slot-map entry of its own, so the grid can order (and the user can drag)
    /// each tile individually while name/status/label stay lane-wide. Session-only by
    /// construction: a `CGWindowID` dies with the window, so persisting it would leak stale keys.
    static func duplicateSlotKey(identity: String, windowID: CGWindowID) -> String {
        "\(duplicateKeyPrefix)\(identity)#\(windowID)"
    }

    /// A key is persisted (durable) unless it is a session-only fallback: the `pid:` lane key, or a
    /// `dup:` per-window slot key (whose CGWindowID is meaningless after the window closes).
    private static func isWorktreeKey(_ key: String) -> Bool {
        !key.hasPrefix("pid:") && !key.hasPrefix(duplicateKeyPrefix)
    }

    /// A lane's extra window, as opposed to a lane in its own right. These place append-only and
    /// evict nothing persisted — see Pass B and the compaction step.
    private static func isDuplicateKey(_ key: String) -> Bool { key.hasPrefix(duplicateKeyPrefix) }

    private static let duplicateKeyPrefix = "dup:"

    /// Lay out this summon's live windows into ordered slots.
    ///
    /// Returns a **dense, gap-free** `[ChromeWindow]`: every live window placed, in the order
    /// their remembered slots rank them (then grant order for new lanes, duplicates last).
    /// Remembered slots are an ORDER memory, not fixed absolute positions — after placement
    /// the slots are compacted to 0…n-1 and the map rewritten, so the grid never renders a
    /// blank placeholder cell for a closed lane.
    /// The grid renders this array directly.
    ///
    /// Algorithm (serialized by `lock`):
    ///  1. Resolve each live window's identity key (`identityKey(for:entry:)`).
    ///  2. **Pass A — reuse (primary only).** The FIRST window seen for a key this summon is
    ///     that identity's *primary* — the sole owner of the durable, persisted slot. If it
    ///     remembers a slot and that slot is free, it keeps it. Bump its `lastSeenSeq`.
    ///  3. **Pass B — recycle-oldest / append (new distinct primaries).** Each primary with no
    ///     usable remembered slot is a genuinely new/distinct lane identity and is granted a
    ///     slot by `recycleOldestOrAppend`: the lowest-`lastSeenSeq` mapped slot whose identity
    ///     is NOT live this summon (evicting that stale identity so the map stays bounded), or —
    ///     if none is vacated — a fresh appended index. The grant is RECORDED in the map
    ///     (worktree grants persist, pid grants stay session-only) and its `lastSeenSeq` bumped.
    ///  4. **Pass C — append-only (windows that collide on one slot key).** A lane's
    ///     second+ window arrives with its own `dup:` slot key and is placed as a normal primary,
    ///     so this pass only catches windows whose `CGWindowID` could not be read (and the
    ///     self-check's synthetic lane-keyed fleets). Where windows do share one key, every one
    ///     after the primary is placed APPEND-ONLY, above everything occupied or mapped.
    ///     A `dup:`-keyed window keeps the same append-only, evicts-nothing-persisted guarantee
    ///     through Pass B and compaction rather than through this pass. A
    ///     duplicate NEVER recycles/evicts a persisted vacated slot (so a closed lane's slot
    ///     survives even while another lane has 2 windows) and is NEVER recorded in the map (so
    ///     the persisted map cannot shrink because a lane sprouted a second window). Its index
    ///     is deterministic across summons for a stable fleet (a function of the occupied ∪
    ///     mapped maxima, not of volatile recycle order). Only distinct new identities recycle.
    ///  5. Each placed `ChromeWindow` is rebuilt with `ChromeWindow(id: w.id, …, slotIndex:)`
    ///     — **preserving `w.id`** so ThumbnailStore/capture keying stays intact.
    ///  6. **COMPACT**: renumber the placed slots densely, rewriting the map, so
    ///     the returned array is gap-free — remembered slots are an ORDER, not fixed positions.
    func assign(windows: [ChromeWindow], entriesByPid: [pid_t: RegistryEntry]) -> [ChromeWindow] {
        // Keys resolved outside the lock (pure — reads only the entry + standardize). A window the
        // coordinator already stamped with a per-window `slotKey` (a lane's second+ window) is
        // placed under THAT, so it holds a slot of its own instead of falling to Pass C; anything
        // unstamped (the self-check's synthetic windows) still keys by lane.
        let keys: [String] = windows.map {
            $0.slotKey.isEmpty ? identityKey(for: $0.pid, entry: entriesByPid[$0.pid]) : $0.slotKey
        }
        return place(windows: windows, keys: keys)
    }

    /// Re-place already-identified windows WITHOUT re-reading the registry — the reorder fast
    /// path. Reuses each window's already-stamped `identityKey` (set by the coordinator at enumerate
    /// time), so a pure reorder reproduces the moved order with no AX re-enumeration and (because ids
    /// are preserved) no thumbnail recapture. Identical placement to `assign` for the same fleet.
    func relayout(_ windows: [ChromeWindow]) -> [ChromeWindow] {
        place(windows: windows, keys: windows.map { $0.slotKey.isEmpty ? $0.identityKey : $0.slotKey })
    }

    private func place(windows: [ChromeWindow], keys: [String]) -> [ChromeWindow] {
        lock.lock()
        defer { lock.unlock() }
        dirty = false

        let liveKeys = Set(keys)

        var occupied = Set<Int>()               // slots taken by live windows this summon
        var slotForWindow: [Int: ChromeWindow] = [:]
        // The resolved identity key per placed slot — compaction rewrites the map with THIS,
        // not `window.identityKey` (only the coordinator stamps that; `assign` callers may not).
        var keyForSlot: [Int: String] = [:]
        // A key's PRIMARY is the first window seen for it this summon; it owns the durable slot.
        var seenKeys = Set<String>()
        var primaryPending: [Int] = []          // primaries needing a recorded (recycle/append) grant
        var duplicatePending: [Int] = []        // extra same-identity windows → append-only, unrecorded

        // (2) Pass A — reuse: a live identity's PRIMARY reclaims its remembered slot when free.
        for i in windows.indices {
            let key = keys[i]
            guard !seenKeys.contains(key) else {
                // A second+ window sharing this identity key. It is NOT the durable-slot owner;
                // defer to Pass C for deterministic append-only placement that evicts nothing.
                duplicatePending.append(i)
                continue
            }
            seenKeys.insert(key)  // this window is the primary for its key
            let stored = worktreeSlots[key] ?? sessionSlots[key]
            if let slot = stored, !occupied.contains(slot) {
                occupied.insert(slot)
                slotForWindow[slot] = rebuilt(windows[i], slot: slot)
                keyForSlot[slot] = key
                bumpSeq(key)  // live this summon
                log.info("slot reuse — key=\(key, privacy: .public) slot=\(slot, privacy: .public)")
            } else {
                primaryPending.append(i)
            }
        }

        // (3) Pass B — a genuinely new/distinct primary recycles the oldest-vacated slot, else appends.
        for i in primaryPending {
            let key = keys[i]
            // A `dup:` key is a lane's extra window, not a new lane. It must APPEND, never recycle:
            // recycling would delete some closed lane's persisted slot, and that lane would come
            // back at the end of the grid instead of where the user left it.
            let slot = SlotStore.isDuplicateKey(key)
                ? appendAboveAll(occupied: occupied)
                : recycleOldestOrAppend(occupied: occupied, liveKeys: liveKeys)
            occupied.insert(slot)
            if SlotStore.isWorktreeKey(key) {
                worktreeSlots[key] = slot
                dirty = true
            } else {
                sessionSlots[key] = slot
            }
            bumpSeq(key)  // live this summon
            slotForWindow[slot] = rebuilt(windows[i], slot: slot)
            keyForSlot[slot] = key
            log.info("slot grant — key=\(key, privacy: .public) slot=\(slot, privacy: .public) persisted=\(SlotStore.isWorktreeKey(key), privacy: .public)")
        }

        // (4) Pass C — duplicate same-identity windows: append above everything, evict nothing,
        // record nothing. Placed after primaries so they land above the durable slots.
        for i in duplicatePending {
            let slot = appendAboveAll(occupied: occupied)
            occupied.insert(slot)
            // isSlotOwner=false: a duplicate has no map entry, so "Move to slot" can't address it
            // individually (it would move the lane's primary). The overlay hides Move for it.
            slotForWindow[slot] = rebuilt(windows[i], slot: slot, isSlotOwner: false)
            log.info("slot duplicate append — key=\(keys[i], privacy: .public) slot=\(slot, privacy: .public)")
        }

        // (5) COMPACT (order-durable, never gap-rendered): remembered slots decide
        // ORDER only. Renumber the placed windows densely in ascending placed-slot order,
        // rewriting each primary's remembered slot to its dense index so the order persists
        // across summons/restarts. Any stale identity still mapped to a taken dense index is
        // evicted (one owner per slot). Net: the grid never renders a blank gap cell — a lane
        // remembered at slot 8 with nothing below it renders alone at slot 1, not behind 8
        // placeholders. Relative order still survives closes/reopens: a returning lane's
        // remembered slot ranks it after the live lanes it used to follow, then compaction
        // pulls it dense.
        let orderedSlots = slotForWindow.keys.sorted()
        var result: [ChromeWindow] = []
        result.reserveCapacity(orderedSlots.count)
        for (dense, placed) in orderedSlots.enumerated() {
            guard let window = slotForWindow[placed] else { continue }
            if dense != placed {
                if window.isSlotOwner, let key = keyForSlot[placed] {
                    setMapping(key, dense)
                    // Same reason as the append above: a lane's extra window may claim a dense
                    // index, but it may not delete the persisted mapping of a lane that isn't even
                    // open. A stale mapping left pointing here is harmless — a returning lane whose
                    // remembered slot is taken simply falls through to Pass B (a remembered
                    // slot is a preference, not a reservation).
                    evictMappingToSlot(dense, except: key, includingPersisted: !SlotStore.isDuplicateKey(key))
                }
                log.info("slot compact — key=\(keyForSlot[placed] ?? "dup", privacy: .public) \(placed, privacy: .public)→\(dense, privacy: .public)")
            }
            result.append(rebuilt(window, slot: dense, isSlotOwner: window.isSlotOwner))
        }

        liveSlotKeys = Set(keyForSlot.values)
        if dirty { persist(); dirty = false }
        return result
    }

    /// Grant a slot to a new/needy live window.
    ///
    /// Prefers to **recycle the oldest-vacated slot** — the lowest-`lastSeenSeq` mapped slot
    /// whose identity is NOT live this summon and whose slot isn't already occupied (ties
    /// broken by lowest slot index, which also covers pre-upgrade seq-0 entries). The chosen
    /// stale identity is evicted from the map so it stays bounded. Only if no vacated slot
    /// exists does it append a fresh index one above everything known (occupied ∪ mapped).
    private func recycleOldestOrAppend(occupied: Set<Int>, liveKeys: Set<String>) -> Int {
        var best: (slot: Int, seq: Int, key: String, isWorktree: Bool)?
        func consider(key: String, slot: Int, seq: Int, isWorktree: Bool) {
            // A vacated candidate: mapped, not live this summon, slot not already taken.
            guard !liveKeys.contains(key), !occupied.contains(slot) else { return }
            if let b = best {
                if seq < b.seq || (seq == b.seq && slot < b.slot) {
                    best = (slot, seq, key, isWorktree)
                }
            } else {
                best = (slot, seq, key, isWorktree)
            }
        }
        for (key, slot) in worktreeSlots { consider(key: key, slot: slot, seq: worktreeSeqs[key] ?? 0, isWorktree: true) }
        for (key, slot) in sessionSlots { consider(key: key, slot: slot, seq: sessionSeqs[key] ?? 0, isWorktree: false) }

        if let b = best {
            if b.isWorktree {
                worktreeSlots.removeValue(forKey: b.key)
                worktreeSeqs.removeValue(forKey: b.key)
                dirty = true
            } else {
                sessionSlots.removeValue(forKey: b.key)
                sessionSeqs.removeValue(forKey: b.key)
            }
            log.info("slot recycle — evicted stale key=\(b.key, privacy: .public) slot=\(b.slot, privacy: .public) seq=\(b.seq, privacy: .public)")
            return b.slot
        }

        // No vacated slot → append a fresh index above everything known.
        return appendAboveAll(occupied: occupied)
    }

    /// The next fresh slot index one above everything currently known — the max of the slots
    /// occupied this summon and all mapped (persisted + session) slots, plus one. Used both by
    /// `recycleOldestOrAppend` (append branch) and for duplicate same-identity windows, which
    /// must append without recycling/evicting a persisted vacated slot.
    private func appendAboveAll(occupied: Set<Int>) -> Int {
        let maxOccupied = occupied.max() ?? -1
        let maxWorktree = worktreeSlots.values.max() ?? -1
        let maxSession = sessionSlots.values.max() ?? -1
        return max(maxOccupied, maxWorktree, maxSession) + 1
    }

    /// Bump an identity's `lastSeenSeq` to a fresh monotonic value (called once per live
    /// identity per summon). Worktree bumps mark the store dirty (persisted); the shared
    /// counter always advances so the next grant is strictly newer, and `nextSeq` is
    /// persisted whenever it advances so vacate ordering survives a restart.
    private func bumpSeq(_ key: String) {
        if SlotStore.isWorktreeKey(key) {
            worktreeSeqs[key] = nextSeq
        } else {
            sessionSeqs[key] = nextSeq
        }
        nextSeq += 1
        dirty = true
    }

    /// Rebuild a placed window at `slot`, **preserving its `id`** (capture/thumbnail keying)
    /// and its `identityKey` (metadata keying — set by the coordinator before assign).
    /// `isSlotOwner` is set per placement pass (true for a primary, false for a duplicate) so the
    /// overlay can gate "Move to slot"; it is derived fresh each `place`, not preserved.
    private func rebuilt(_ w: ChromeWindow, slot: Int, isSlotOwner: Bool = true) -> ChromeWindow {
        ChromeWindow(
            id: w.id,
            pid: w.pid,
            appElement: w.appElement,
            axWindow: w.axWindow,
            title: w.title,
            browserName: w.browserName,
            label: w.label,
            frame: w.frame,
            isMinimized: w.isMinimized,
            slotIndex: slot,
            identityKey: w.identityKey,
            slotKey: w.slotKey,
            lane: w.lane,
            isSlotOwner: isSlotOwner
        )
    }

    /// Forget every remembered slot (menu "Reset Grid Order"): clears the persisted
    /// worktree map/seqs, the session pid maps, and the monotonic counter, so the next
    /// summon/reload lays the fleet out fresh in enumeration order. Lane metadata
    /// (rename / note / status) is untouched — it keys by identity, not slot. Serialized
    /// by the same `lock` as `assign`/`move`.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        worktreeSlots = [:]
        worktreeSeqs = [:]
        sessionSlots = [:]
        sessionSeqs = [:]
        liveSlotKeys = []
        nextSeq = 1
        defaults.removeObject(forKey: SlotStore.worktreeMapKey)
        defaults.removeObject(forKey: SlotStore.worktreeSeqKey)
        defaults.removeObject(forKey: SlotStore.nextSeqKey)
        log.info("slot reset — all remembered slots cleared (persisted + session)")
    }

    // MARK: - Reorder

    /// Insert a live window at `target`, shifting intervening live windows by one slot.
    /// Reads current mappings under the lock so consecutive moves do not depend on view updates.
    /// Closed-lane preferences stay intact, including those overlapped by a `dup:` window.
    func move(key: String, toSlot target: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard target >= 0, liveSlotKeys.contains(key),
              let source = worktreeSlots[key] ?? sessionSlots[key], source != target
        else { return }
        dirty = false

        let shifted = liveSlotKeys.compactMap { candidate -> (key: String, slot: Int)? in
            guard candidate != key, let slot = worktreeSlots[candidate] ?? sessionSlots[candidate]
            else { return nil }
            let inRange = source < target
                ? slot > source && slot <= target
                : slot >= target && slot < source
            return inRange ? (candidate, slot) : nil
        }.sorted { $0.slot < $1.slot }
        let offset = source < target ? -1 : 1
        for window in shifted {
            setMapping(window.key, window.slot + offset)
            bumpSeq(window.key)
        }
        setMapping(key, target)
        bumpSeq(key)

        if dirty { persist(); dirty = false }
        log.info("slot insert — key=\(key, privacy: .public) from=\(source, privacy: .public) to=\(target, privacy: .public) shifted=\(shifted.count, privacy: .public)")
    }

    /// Set a lane's remembered slot, routing to the persisted (worktree) or session (pid) map and
    /// marking the store dirty only when persisted state changes.
    private func setMapping(_ key: String, _ slot: Int) {
        if SlotStore.isWorktreeKey(key) {
            worktreeSlots[key] = slot
            dirty = true
        } else {
            sessionSlots[key] = slot
        }
    }

    /// Remove stale mappings at a compacted index. Duplicate placement preserves worktree keys.
    private func evictMappingToSlot(_ target: Int, except: String, includingPersisted: Bool = true) {
        guard includingPersisted else {
            for (k, v) in sessionSlots where v == target && k != except {
                sessionSlots.removeValue(forKey: k)
                sessionSeqs.removeValue(forKey: k)
            }
            return
        }
        for (k, v) in worktreeSlots where v == target && k != except {
            worktreeSlots.removeValue(forKey: k)
            worktreeSeqs.removeValue(forKey: k)
            dirty = true
        }
        for (k, v) in sessionSlots where v == target && k != except {
            sessionSlots.removeValue(forKey: k)
            sessionSeqs.removeValue(forKey: k)
        }
    }
}

#if DEBUG
import ApplicationServices

extension SlotStore {
    /// Checks placement, recycling, insertion and persistence in isolated defaults suites.
    /// Synthetic windows use self-app AX references; no browser is raised or modified.
    @discardableResult
    static func debugSelfCheck() -> Bool {
        emit("=== SlotStore self-check START (COMPACT / recycle-oldest) ===")
        var allPass = true

        // (a) reuse — same live identity → same slot across summons (even with a new pid).
        do {
            let store = freshStore("a")
            let wt = wtPath("a")
            let s1 = slotOf(store.assign(windows: [win(1001)], entriesByPid: [1001: entry(wt)]), pid: 1001)
            let s2 = slotOf(store.assign(windows: [win(1002)], entriesByPid: [1002: entry(wt)]), pid: 1002)
            let pass = (s1 != nil && s1 == s2)
            allPass = report("a reuse", pass, "slot1=\(fmt(s1)) slot2=\(fmt(s2)) (expect equal)") && allPass
        }

        // (b) recycle-oldest — close several, a NEW lane takes the OLDEST vacated slot (0),
        // NOT an appended index (would be 3).
        do {
            let store = freshStore("b")
            let a = wtPath("b-a"), b = wtPath("b-b"), c = wtPath("b-c")
            // Summon 1: A,B,C live → slots 0,1,2; seqs A<B<C (granted in window order).
            _ = store.assign(windows: [win(2001), win(2002), win(2003)],
                             entriesByPid: [2001: entry(a), 2002: entry(b), 2003: entry(c)])
            // Summon 2: all three closed, open a brand-new lane D. Oldest vacated = A@0.
            let d = wtPath("b-d")
            let r = store.assign(windows: [win(2004)], entriesByPid: [2004: entry(d)])
            let sD = slotOf(r, pid: 2004)
            let pass = (sD == 0)
            allPass = report("b recycle-oldest", pass, "newLaneSlot=\(fmt(sD)) (expect 0 = oldest recycled, not 3 append)") && allPass
        }

        // (c) recent-close-preserved — an older close is recycled before a more-recent one.
        do {
            let store = freshStore("c")
            let x = wtPath("c-x"), y = wtPath("c-y")
            // Summon 1: X,Y live → X@0, Y@1; seq X<Y.
            _ = store.assign(windows: [win(3001), win(3002)],
                             entriesByPid: [3001: entry(x), 3002: entry(y)])
            // Summon 2: X closes, Y stays live → Y's seq bumps above X's (X = older close).
            _ = store.assign(windows: [win(3002)], entriesByPid: [3002: entry(y)])
            // Summon 3: open new lane P (Y now also gone) → recycles the OLDER close = X@0.
            let p = wtPath("c-p")
            let sP = slotOf(store.assign(windows: [win(3003)], entriesByPid: [3003: entry(p)]), pid: 3003)
            // Summon 4: P stays live, open new lane Q → recycles the more-recent close = Y@1.
            let q = wtPath("c-q")
            let sQ = slotOf(store.assign(windows: [win(3003), win(3004)],
                                         entriesByPid: [3003: entry(p), 3004: entry(q)]), pid: 3004)
            let pass = (sP == 0 && sQ == 1)
            allPass = report("c recent-close-preserved", pass, "olderRecycled=\(fmt(sP)) (expect 0=X) recentRecycled=\(fmt(sQ)) (expect 1=Y, last)") && allPass
        }

        // (d) compaction — no gap cells, ever. A lane remembered high renders
        // dense: only B (@1 remembered) live → renders ALONE at index 0 (no blank tile for
        // A@0), and B's remembered slot is rewritten to its dense index.
        do {
            let store = freshStore("d")
            let a = wtPath("d-a"), b = wtPath("d-b"), c = wtPath("d-c")
            // Summon 1: A,B,C live → slots 0,1,2 (length 3).
            _ = store.assign(windows: [win(4001), win(4002), win(4003)],
                             entriesByPid: [4001: entry(a), 4002: entry(b), 4003: entry(c)])
            // Summon 2: only B (@1) live → compacted to a single dense cell at 0.
            let r = store.assign(windows: [win(4002)], entriesByPid: [4002: entry(b)])
            let lengthOK = (r.count == 1)
            let liveAtZero = (r.count == 1 && r[0].pid == 4002)
            let mapRewritten = (store.worktreeSlots[b] == 0)
            let pass = (lengthOK && liveAtZero && mapRewritten)
            allPass = report("d compaction-no-gaps", pass, "len=\(r.count) (expect 1) liveAt0=\(liveAtZero) mapRewritten=\(mapRewritten)") && allPass
        }

        // (e) restart-persistence — a fresh SlotStore over the SAME suite re-grants the same
        // slot to a returning worktree that now carries a NEW pid.
        do {
            let suite = "com.timgailey.flotilla.slots.selfcheck.e"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            let wt = wtPath("e")
            let store1 = SlotStore(defaults: UserDefaults(suiteName: suite)!)
            let s1 = slotOf(store1.assign(windows: [win(5001)], entriesByPid: [5001: entry(wt)]), pid: 5001)
            // Simulate an app relaunch: brand-new SlotStore reading the same persisted suite,
            // same worktree, DIFFERENT pid.
            let store2 = SlotStore(defaults: UserDefaults(suiteName: suite)!)
            let s2 = slotOf(store2.assign(windows: [win(6002)], entriesByPid: [6002: entry(wt)]), pid: 6002)
            let pass = (s1 != nil && s1 == s2)
            allPass = report("e restart-persistence", pass, "before=\(fmt(s1)) afterRelaunch(newPid)=\(fmt(s2)) (expect equal)") && allPass
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        // (f) dup-appends-dense — the UNSTAMPED fallback: two windows sharing
        // one slot key, which the app now reaches only when a window's CGWindowID can't be read.
        // The extra window appends AFTER its primary, renders dense, is never recorded, and is not
        // a slot owner (Move hidden). Case (l) covers the stamped path that normally runs.
        do {
            let store = freshStore("f")
            let a = wtPath("f-a"), b = wtPath("f-b")
            // Summon 1: A,B live (one window each) → A@0, B@1.
            _ = store.assign(windows: [win(7001), win(7002)],
                             entriesByPid: [7001: entry(a), 7002: entry(b)])
            // Summon 2: A closes; B now owns TWO windows (both carry worktree B → same identity
            // key). Primary B compacts to 0; the duplicate appends densely after it at 1.
            let r2 = store.assign(windows: [win(7002), win(7003)],
                                  entriesByPid: [7002: entry(b), 7003: entry(b)])
            let denseOrder = (r2.count == 2 && r2[0].pid == 7002 && r2[1].pid == 7003)
            let ownerFlags = (r2.count == 2 && r2[0].isSlotOwner && !r2[1].isSlotOwner)
            // Only the primary is recorded — the dup never enters the map.
            let dupUnrecorded = (store.worktreeSlots[b] == 0 && store.worktreeSlots.count == 1)
            let pass = (denseOrder && ownerFlags && dupUnrecorded)
            allPass = report("f dup-appends-dense", pass,
                             "denseOrder=\(denseOrder) ownerFlags=\(ownerFlags) dupUnrecorded=\(dupUnrecorded)") && allPass
        }

        // (l) dup-key-placement — the path the app actually takes: a lane's second window
        // arrives with its own `dup:` slot key. It must (1) be a slot OWNER, so the grid shows its
        // drag grip, (2) never be persisted, since a CGWindowID dies with the window, and (3) never
        // evict a closed lane's persisted slot — the guarantee Pass C used to provide by being
        // append-only, which moved to Pass B when these windows gained keys.
        do {
            let store = freshStore("l")
            let a = wtPath("l-a"), b = wtPath("l-b"), c = wtPath("l-c")
            // Summon 1: three lanes, one window each → persisted at 0,1,2.
            _ = store.assign(windows: [win(9101), win(9102), win(9103)],
                             entriesByPid: [9101: entry(a), 9102: entry(b), 9103: entry(c)])
            let persistedBefore = store.worktreeSlots.count
            // Summon 2: lanes B and C close; lane A sprouts a SECOND window carrying a dup key.
            let dupKey = SlotStore.duplicateSlotKey(identity: a, windowID: 4242)
            let r = store.assign(windows: [win(9101), win(9104, slotKey: dupKey)],
                                 entriesByPid: [9101: entry(a), 9104: entry(a)])
            let bothOwners = (r.count == 2 && r[0].isSlotOwner && r[1].isSlotOwner)
            let dupNotPersisted = !store.worktreeSlots.keys.contains { SlotStore.isDuplicateKey($0) }
            // The closed lanes keep their remembered slots: a second window is not a new lane.
            let closedLanesKept = (store.worktreeSlots[b] != nil && store.worktreeSlots[c] != nil
                                   && store.worktreeSlots.count == persistedBefore)
            let pass = (bothOwners && dupNotPersisted && closedLanesKept)
            allPass = report("l dup-key-placement", pass,
                             "bothOwners=\(bothOwners) dupNotPersisted=\(dupNotPersisted) "
                             + "closedLanesKept=\(closedLanesKept) persisted=\(store.worktreeSlots.count) "
                             + "(expect \(persistedBefore))") && allPass
        }

        // (g) concurrent-assign — many threads hammer `assign` at once. Pre-lock
        // this could crash or tear the dictionaries; with the serial guard the map must stay
        // internally consistent: exactly the live lanes, each on a unique slot.
        do {
            let store = freshStore("g")
            let lanes = (0..<8).map { wtPath("g-\($0)") }
            let pids: [pid_t] = (0..<8).map { pid_t(8000 + $0) }
            var entries: [pid_t: RegistryEntry] = [:]
            for i in 0..<8 { entries[pids[i]] = entry(lanes[i]) }
            let wins = pids.map { win($0) }
            // Every call passes ALL lanes as live (no recycling), so a race-free run converges
            // on the same 8-entry map regardless of interleaving.
            DispatchQueue.concurrentPerform(iterations: 64) { _ in
                _ = store.assign(windows: wins, entriesByPid: entries)
            }
            let map = store.worktreeSlots
            let countOK = (map.count == 8)
            let uniqueSlots = (Set(map.values).count == map.count)
            let allMapped = lanes.allSatisfy { map[$0] != nil }
            let pass = (countOK && uniqueSlots && allMapped)
            allPass = report("g concurrent-assign", pass,
                             "mapCount=\(map.count) (expect 8) uniqueSlots=\(uniqueSlots) allMapped=\(allMapped)") && allPass
        }

        // Insertion shifts every intervening window, preserving their relative order.
        do {
            let store = freshStore("h")
            let a = wtPath("h-a"), b = wtPath("h-b"), c = wtPath("h-c"), d = wtPath("h-d")
            let windows = [win(9001), win(9002), win(9003), win(9004)]
            let entries: [pid_t: RegistryEntry] = [9001: entry(a), 9002: entry(b), 9003: entry(c), 9004: entry(d)]
            _ = store.assign(windows: windows, entriesByPid: entries)
            store.move(key: a, toSlot: 3)
            let forward = store.assign(windows: windows, entriesByPid: entries).map(\.pid)
            store.move(key: a, toSlot: 0)
            let backward = store.assign(windows: windows, entriesByPid: entries).map(\.pid)
            let pass = forward == [9002, 9003, 9004, 9001] && backward == [9001, 9002, 9003, 9004]
            allPass = report("h insert-both-directions", pass,
                             "forward=\(forward) backward=\(backward)") && allPass
        }

        // (i) move-then-compact — an outlying target remains an order preference; the next
        // assign compacts the lone lane back to dense 0 with a clean map
        // (one entry, no stale co-owner). Slots order lanes; they are not absolute positions.
        do {
            let store = freshStore("i")
            let a = wtPath("i-a")
            _ = store.assign(windows: [win(9101)], entriesByPid: [9101: entry(a)]) // A@0
            store.move(key: a, toSlot: 2)                                          // slot 2 free, no owner
            let movedTo2 = (store.worktreeSlots[a] == 2)
            let r = store.assign(windows: [win(9101)], entriesByPid: [9101: entry(a)])
            let sA = slotOf(r, pid: 9101)
            let mapClean = (store.worktreeSlots[a] == 0 && store.worktreeSlots.count == 1)
            let pass = (movedTo2 && sA == 0 && mapClean)
            allPass = report("i move-then-compact", pass, "movedTo2=\(movedTo2) A=\(fmt(sA)) (expect 0 dense) mapClean=\(mapClean)") && allPass
        }

        // (j) move-persist — a moved order survives an app relaunch (fresh store, same suite).
        do {
            let suite = "com.timgailey.flotilla.slots.selfcheck.j"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            let a = wtPath("j-a"), b = wtPath("j-b"), c = wtPath("j-c"), d = wtPath("j-d")
            let s1 = SlotStore(defaults: UserDefaults(suiteName: suite)!)
            _ = s1.assign(windows: [win(9201), win(9202), win(9203), win(9204)],
                          entriesByPid: [9201: entry(a), 9202: entry(b), 9203: entry(c), 9204: entry(d)])
            s1.move(key: a, toSlot: 3)
            let s2 = SlotStore(defaults: UserDefaults(suiteName: suite)!)  // relaunch
            let order = s2.assign(windows: [win(9205), win(9206), win(9207), win(9208)],
                                  entriesByPid: [9205: entry(a), 9206: entry(b), 9207: entry(c), 9208: entry(d)]).map(\.pid)
            let pass = order == [9206, 9207, 9208, 9205]
            allPass = report("j insert-persist", pass, "order=\(order)") && allPass
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        // (k) moved-recyclable — a moved slot is NOT permanently reserved: after the
        // moved lanes close, a brand-new lane recycles one of their (stale) slots rather than appending.
        do {
            let store = freshStore("k")
            let a = wtPath("k-a"), b = wtPath("k-b")
            _ = store.assign(windows: [win(9301), win(9302)], entriesByPid: [9301: entry(a), 9302: entry(b)]) // A0 B1
            store.move(key: a, toSlot: 1)                                                                      // A1 B0
            let d = wtPath("k-d")
            let sD = slotOf(store.assign(windows: [win(9303)], entriesByPid: [9303: entry(d)]), pid: 9303)
            let pass = (sD == 0 || sD == 1)  // recycled a stale moved slot, not appended to 2
            allPass = report("k moved-recyclable", pass, "D=\(fmt(sD)) (expect 0 or 1 = recycled, not 2 append)") && allPass
        }

        // Closed worktrees may share a remembered index with a duplicate. Inserting either
        // the duplicate or its primary must shift the live windows without touching those keys.
        do {
            let store = freshStore("m")
            let a = wtPath("m-a"), b = wtPath("m-b"), c = wtPath("m-c")
            _ = store.assign(windows: [win(9401), win(9402), win(9403)],
                             entriesByPid: [9401: entry(a), 9402: entry(b), 9403: entry(c)])
            let duplicate1 = SlotStore.duplicateSlotKey(identity: a, windowID: 4242)
            let duplicate2 = SlotStore.duplicateSlotKey(identity: a, windowID: 4243)
            func laneWindow(_ key: String) -> ChromeWindow {
                var window = win(9401, slotKey: key == a ? "" : key)
                window.identityKey = a
                return window
            }
            let windows = [laneWindow(a), laneWindow(duplicate1), laneWindow(duplicate2)]
            _ = store.assign(windows: windows, entriesByPid: [9401: entry(a)])
            let closedBefore = store.worktreeSlots.filter { $0.key == b || $0.key == c }
            store.move(key: duplicate2, toSlot: 0)
            let duplicateFirst = store.relayout(windows)
            store.move(key: a, toSlot: 2)
            let primaryLast = store.relayout(duplicateFirst)
            let persisted = store.defaults.dictionary(forKey: SlotStore.worktreeMapKey) as? [String: Int] ?? [:]
            let closedKept = closedBefore.count == 2 && closedBefore.allSatisfy { persisted[$0.key] == $0.value }
            let duplicateNotPersisted = !persisted.keys.contains { SlotStore.isDuplicateKey($0) }
            let idsKept = Set(primaryLast.map(\.id)) == Set(windows.map(\.id))
            let pass = duplicateFirst.map(\.editorKey) == [duplicate2, a, duplicate1]
                && primaryLast.map(\.editorKey) == [duplicate2, duplicate1, a]
                && primaryLast.allSatisfy(\.isSlotOwner) && idsKept
                && closedKept && duplicateNotPersisted && persisted.count == 3
            allPass = report("m insert-duplicates-non-evicting", pass,
                             "closedKept=\(closedKept) duplicateNotPersisted=\(duplicateNotPersisted) idsKept=\(idsKept)") && allPass
        }

        // A second move before relayout uses the order left by the first move.
        do {
            let store = freshStore("n")
            let windows = [win(9501), win(9502), win(9503), win(9504)]
            _ = store.assign(windows: windows, entriesByPid: [:])
            store.move(key: "pid:9501", toSlot: 3)
            store.move(key: "pid:9502", toSlot: 2)
            store.move(key: "pid:9999", toSlot: 0)
            store.move(key: "pid:9501", toSlot: -1)
            let order = store.assign(windows: windows, entriesByPid: [:]).map(\.pid)
            let pass = order == [9503, 9504, 9502, 9501] && store.worktreeSlots.isEmpty
            allPass = report("n consecutive-session-inserts", pass, "order=\(order)") && allPass
        }

        do {
            let store = freshStore("o")
            let keys = (0..<4).map { wtPath("o-\($0)") }
            let windows = [win(9601), win(9602), win(9603), win(9604)]
            let entries: [pid_t: RegistryEntry] = [9601: entry(keys[0]), 9602: entry(keys[1]),
                                                  9603: entry(keys[2]), 9604: entry(keys[3])]
            _ = store.assign(windows: windows, entriesByPid: entries)
            DispatchQueue.concurrentPerform(iterations: 64) { index in
                store.move(key: keys[index % 4], toSlot: (index + 1) % 4)
                _ = store.assign(windows: windows, entriesByPid: entries)
            }
            let result = store.assign(windows: windows, entriesByPid: entries)
            let pass = result.count == 4 && Set(result.map(\.pid)) == [9601, 9602, 9603, 9604]
                && store.worktreeSlots.values.sorted() == [0, 1, 2, 3]
            allPass = report("o concurrent-insert-and-assign", pass,
                             "order=\(result.map(\.pid)) slots=\(store.worktreeSlots.values.sorted())") && allPass
        }

        emit("=== SlotStore self-check DONE — \(allPass ? "ALL PASS ✓" : "FAIL ✗") ===")
        return allPass
    }

    // MARK: - self-check helpers

    /// Fresh SlotStore over a cleared, isolated suite.
    private static func freshStore(_ tag: String) -> SlotStore {
        let suite = "com.timgailey.flotilla.slots.selfcheck.\(tag)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        return SlotStore(defaults: UserDefaults(suiteName: suite)!)
    }

    /// A unique synthetic worktree key (the policy no longer probes the disk, so it need not
    /// exist). Standardized exactly as a real key so it round-trips through `identityKey`.
    private static func wtPath(_ tag: String) -> String {
        SlotStore.standardize("/flotilla-selfcheck-\(tag)-\(UUID().uuidString)")
    }

    /// A registry entry carrying just a worktree path (the only field assign uses).
    private static func entry(_ worktree: String) -> RegistryEntry {
        RegistryEntry(worktree: worktree, ticket: nil, label: nil, pid: nil)
    }

    /// A synthetic live window for a given pid (id/pid are all assign needs; the AX elements
    /// are a harmless self-app placeholder). `slotKey` reaches the path the app actually
    /// takes — unstamped windows only exercise the Pass C fallback for an unreadable CGWindowID.
    private static func win(_ pid: pid_t, slotKey: String = "") -> ChromeWindow {
        let selfApp = AXUIElementCreateApplication(getpid())
        return ChromeWindow(
            pid: pid,
            appElement: selfApp,
            axWindow: selfApp,
            title: "selfcheck-\(pid)",
            frame: CGRect(x: 0, y: 0, width: 10, height: 10),
            isMinimized: false,
            slotIndex: 0,
            slotKey: slotKey
        )
    }

    /// The slot index at which the window for `pid` landed in an assign result, or nil.
    private static func slotOf(_ result: [ChromeWindow], pid: pid_t) -> Int? {
        for (slot, window) in result.enumerated() where window.pid == pid { return slot }
        return nil
    }

    private static func fmt(_ v: Int?) -> String { v.map(String.init) ?? "nil" }

    private static func report(_ name: String, _ pass: Bool, _ detail: String) -> Bool {
        emit("  [\(pass ? "PASS ✓" : "FAIL ✗")] \(name) — \(detail)")
        return pass
    }

    private static func emit(_ line: String) {
        print("[Flotilla slot self-check] \(line)")
        Logger(subsystem: "com.timgailey.flotilla", category: "slots").info("\(line, privacy: .public)")
    }
}
#endif
