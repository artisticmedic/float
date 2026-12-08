import AppKit
import CoreGraphics
import Foundation
import os.log

/// The observable data layer between the capture pipeline and the grid.
///
/// The store publishes a per-window thumbnail **state** the grid observes for progressive
/// fill: the grid paints instantly with `.loading` placeholders, then each `@Published`
/// mutation from the capture pass drops an image (or a placeholder) into exactly the cell
/// that changed. Alongside the view-facing `states`, the store holds a **session cache** of
/// last-known frames keyed by `WindowKey` (pid + CGWindowID) so a window that is
/// minimized / on another Space this summon — and therefore uncapturable — can still show
/// its most recent frame (stale) instead of a bare placeholder.
///
/// Mutators are called on the **main thread** by the capture pipeline (it hops to the
/// `MainActor` after each off-main `SCScreenshotManager.captureImage` completes), matching
/// the plain-`ObservableObject` pattern used by `PermissionModel`.
enum ThumbnailState {
    /// Capture in flight (or not yet started) — the grid shows a light loading placeholder.
    case loading
    /// A rendered snapshot of the window. May be a fresh capture this summon OR the last-known
    /// frame from the session cache (when the window can't be live-captured — minimized /
    /// other-Space); both render identically (the cells are snapshots, per user intent).
    case image(NSImage)
    /// No image and nothing cached; the card falls back to the window's title.
    case placeholder
}

/// Session-cache key: **pid + CGWindowID**, the identity of a *physical* window.
///
/// This is deliberately NOT `ChromeWindow.id` — that UUID is minted fresh on every
/// enumeration, so it cannot connect a window's frame from one summon to the next. `pid`
/// plus the window-server `CGWindowID` is stable across summons, so the same physical
/// window keeps its last-known frame in the cache.
struct WindowKey: Hashable {
    let pid: pid_t
    let windowID: CGWindowID

    /// Stable string form for use as an `NSCache` key (`NSCache` requires class keys).
    var cacheKey: NSString { "\(pid):\(windowID)" as NSString }

    /// Filename form for the disk mirror. Defined here, next to `cacheKey`, so the encode and
    /// the decode below can never drift apart — the first version spelled the two as separate
    /// `replacingOccurrences` calls 45 lines apart, which round-tripped only by the accident of
    /// `pid:windowID` containing exactly one `:` and no `-`.
    var fileName: String { "\(pid)-\(windowID).jpg" }

    /// Parse a mirror filename back into a key, rejecting anything that isn't one (junk in the
    /// cache directory, a future format). Returning nil rather than a malformed key means the
    /// cache is never populated with something that can't be looked up.
    init?(fileName: String) {
        guard fileName.hasSuffix(".jpg") else { return nil }
        let parts = fileName.dropLast(4).split(separator: "-")
        guard parts.count == 2, let pid = pid_t(parts[0]), let windowID = CGWindowID(parts[1])
        else { return nil }
        self.init(pid: pid, windowID: windowID)
    }

    init(pid: pid_t, windowID: CGWindowID) {
        self.pid = pid
        self.windowID = windowID
    }
}

final class ThumbnailStore: ObservableObject {
    /// View-facing state, keyed by the **current** summon's `ChromeWindow.id`s. The grid
    /// reads `states[window.id] ?? .loading`; each mutation re-renders only that cell.
    @Published private(set) var states: [ChromeWindow.ID: ThumbnailState] = [:]

    /// Last-known frames for the session, keyed by physical-window identity. Survives
    /// `reset()` (and therefore survives across summons) so minimized / other-Space windows
    /// degrade to a stale frame rather than a placeholder.
    ///
    /// Bounded by an `NSCache` (`countLimit`) rather than a plain dict so RSS cannot grow
    /// without bound in this resident menu-bar process. The limit is
    /// deliberately the SAME number as the disk mirror's `maxFiles`: when the two disagreed
    /// (24 vs 40) a launch rehydrate inserted 40 frames into 24 slots and NSCache immediately
    /// evicted 16 of them in filesystem order — silently losing lanes the mirror had on disk.
    /// NSCache can still purge under memory pressure; `frame(for:)` falls back to the mirror,
    /// so a purge costs a file read rather than the frame.
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = ThumbnailStore.maxFiles
        return c
    }()

    /// Every cache key stored this session. Diagnostic only (a few dozen short strings): it
    /// separates "never snapshotted this lane" from "stored it and lost it".
    private var known: Set<String> = []

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "thumbcache")

    // MARK: - Disk mirror
    //
    // Frames are also written to `~/Library/Caches/com.timgailey.flotilla/thumbnails` as JPEGs
    // and reloaded at launch. Without this, every Flotilla restart comes back to a grid of empty
    // wells: a lane can only be captured while it is frontmost (see `LaneSnapshotter`), so an
    // in-memory-only cache means the user has to re-visit all nine lanes before the grid is useful
    // again. Keys are `pid:windowID`, which stay valid for as long as the Chrome instances
    // themselves live — exactly the window in which a Flotilla restart happens. Stale files (from
    // Chrome instances that have since exited) are pruned by age.

    /// Frames older than this are deleted. Two reasons to keep it short: a dead pid's
    /// file can never be hit again, and a day-old snapshot of a lane is stale enough that showing
    /// it is worse than showing nothing.
    private static let maxAge: TimeInterval = 24 * 60 * 60

    /// Hard cap on mirrored frames, oldest deleted first. Bounds the directory at a few MB, and
    /// doubles as the in-memory `countLimit` so the two tiers can't disagree.
    static let maxFiles = 40

    /// Don't rewrite a frame that was mirrored this recently. A summon re-captures the whole
    /// visible fleet, and without this every summon re-encoded and rewrote every frame — pure
    /// churn, since the mirror only has to survive a restart.
    private static let rewriteInterval: TimeInterval = 60

    private var lastWrite: [String: Date] = [:]

    /// When the mirror was last pruned. Flotilla is a resident menu-bar app that can be up for
    /// days, so pruning only at launch would let day-old frames sit on disk indefinitely.
    private var lastPrune = Date()

    /// When this machine booted, via `kern.boottime`. Nil if the sysctl fails (then the age
    /// limit alone applies — the mirror is a cache, so a failure here costs freshness, not
    /// correctness of anything persistent).
    private static var bootTime: Date? {
        var timeval = timeval()
        var size = MemoryLayout<Foundation.timeval>.stride
        guard sysctlbyname("kern.boottime", &timeval, &size, nil, 0) == 0, timeval.tv_sec > 0
        else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(timeval.tv_sec))
    }

    private static var directory: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        return base
            .appendingPathComponent("com.timgailey.flotilla", isDirectory: true)
            .appendingPathComponent("thumbnails", isDirectory: true)
    }

    /// Delete mirrored frames older than `maxAge`, then trim to `maxFiles` oldest-first, and
    /// return what survives, newest first. Called at load and, throttled, after a write — so a
    /// Flotilla that stays up for days still drops day-old frames instead of holding them until
    /// the next launch. No timer: both callers are already-happening events.
    @discardableResult
    private static func prune() -> [(URL, Date)] {
        let fm = FileManager.default
        guard let directory,
              let files = try? fm.contentsOfDirectory(
                  at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
              )
        else { return [] }

        // Cutoff is the LATER of the age limit and the current boot: keys are `pid:windowID`, and
        // both pids and window ids restart from low values across a reboot, so a file written
        // before this boot can name a live-but-unrelated window — painting one lane's card with
        // another lane's screenshot. Nothing written pre-boot can ever be legitimately hit.
        let cutoff = max(Date().addingTimeInterval(-maxAge), bootTime ?? .distantPast)
        var fresh: [(URL, Date)] = []
        for url in files {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if date < cutoff { try? fm.removeItem(at: url) } else { fresh.append((url, date)) }
        }
        // Newest first, so both the count trim and the caller's rehydrate keep the freshest
        // frames rather than whatever `contentsOfDirectory` happened to return first.
        fresh.sort { $0.1 > $1.1 }
        if fresh.count > maxFiles {
            for (url, _) in fresh.suffix(fresh.count - maxFiles) { try? fm.removeItem(at: url) }
            fresh = Array(fresh.prefix(maxFiles))
        }
        return fresh
    }

    /// Rehydrate the cache from disk. Call **once** at launch. The file IO and JPEG decode run
    /// off-main; the cache insert lands back here on the main actor.
    func loadFromDisk() async {
        let loaded: [(WindowKey, NSImage)] = await Task.detached(priority: .utility) {
            Self.prune().compactMap { url, _ in
                guard let key = WindowKey(fileName: url.lastPathComponent),
                      let data = try? Data(contentsOf: url),
                      let image = NSImage(data: data)
                else { return nil }
                return (key, image)
            }
        }.value

        await MainActor.run {
            for (key, image) in loaded {
                // Never overwrite a frame captured since launch: the seed activation can snapshot
                // the frontmost lane before this rehydrate lands, and that frame is newer than
                // any file on disk.
                guard self.cache.object(forKey: key.cacheKey) == nil else { continue }
                self.cache.setObject(image, forKey: key.cacheKey)
                self.known.insert(key.cacheKey as String)
            }
            self.log.info("cache rehydrated from disk frames=\(loaded.count, privacy: .public)")
        }
    }

    /// Read one frame back from the mirror. The fallback for an NSCache purge: NSCache discards
    /// objects whenever it likes, and without this a purge in a days-long session would strand
    /// every lane on "No preview" until the user re-visited it, with the JPEG sitting on disk.
    private func diskFrame(for key: WindowKey) -> NSImage? {
        guard let url = Self.directory?.appendingPathComponent(key.fileName),
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data)
        else { return nil }
        cache.setObject(image, forKey: key.cacheKey)
        return image
    }

    /// The last-known frame for a window: memory first, then the disk mirror.
    private func frame(for key: WindowKey) -> NSImage? {
        cache.object(forKey: key.cacheKey) ?? diskFrame(for: key)
    }

    /// Mirror one frame to disk, throttled per key. Takes the **`CGImage`** rather than the
    /// `NSImage`: `CGImage` is immutable and safe to hand to a background task, where the old
    /// `NSImage.tiffRepresentation` path both raced SwiftUI drawing the same instance and cost a
    /// full uncompressed TIFF round-trip (measured 3.5 MiB and 2× the CPU of encoding the
    /// `CGImage` directly).
    private func writeThrough(key: WindowKey, cgImage: CGImage) {
        let now = Date()
        if let previous = lastWrite[key.cacheKey as String],
           now.timeIntervalSince(previous) < Self.rewriteInterval { return }
        lastWrite[key.cacheKey as String] = now

        let shouldPrune = now.timeIntervalSince(lastPrune) > 3600
        if shouldPrune { lastPrune = now }

        let fileName = key.fileName
        Task.detached(priority: .background) {
            guard let directory = Self.directory else { return }
            let rep = NSBitmapImageRep(cgImage: cgImage)
            guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
            else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? jpeg.write(to: directory.appendingPathComponent(fileName), options: .atomic)
            if shouldPrune { Self.prune() }
        }
    }

    /// Mark a window as capturing → `.loading` placeholder. Called per window on `show` so the
    /// grid paints an instant loading state before any capture completes (progressive fill).
    func setLoading(_ id: ChromeWindow.ID) {
        states[id] = .loading
    }

    /// Record a freshly captured frame: publish it under the current `id` **and** update the
    /// session cache + disk mirror so a future summon where this window is uncapturable can show it.
    func setImage(_ id: ChromeWindow.ID, key: WindowKey, cgImage: CGImage) {
        let image = cacheFrame(key, cgImage: cgImage)
        states[id] = .image(image)
    }

    /// Fold a frame captured **outside** a summon into the cache + mirror (`LaneSnapshotter`,
    /// which snapshots a lane while the user has it frontmost — the only moment a scattered lane
    /// has a live window-server surface). There is no `ChromeWindow.ID` for it, so the grid picks
    /// it up on the next summon's Phase-1 cache paint.
    @discardableResult
    func cacheFrame(_ key: WindowKey, cgImage: CGImage) -> NSImage {
        // Wrap at native pixel dimensions: `GridCellView` scales it down crisply and does the
        // letterbox against the real cell, so no pre-padding is needed.
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(image, forKey: key.cacheKey)
        known.insert(key.cacheKey as String)
        writeThrough(key: key, cgImage: cgImage)
        log.info("cache store key=\(key.cacheKey as String, privacy: .public) known=\(self.known.count, privacy: .public)")
        return image
    }

    /// Paint the last-known frame for a window IMMEDIATELY if one exists (the summon fast path —
    /// populate the grid before any ScreenCaptureKit work, so cells don't march in one-by-one).
    /// A miss is a no-op — the cell stays `.loading` until the fresh capture pass resolves it.
    func applyCachedFrame(_ id: ChromeWindow.ID, key: WindowKey) {
        if let cached = frame(for: key) {
            states[id] = .image(cached)
            log.info("cache HIT key=\(key.cacheKey as String, privacy: .public)")
        } else {
            let seen = known.contains(key.cacheKey as String)
            log.info("cache MISS key=\(key.cacheKey as String, privacy: .public) storedThisSession=\(seen, privacy: .public)")
        }
    }

    /// Resolve a window that could not be captured this summon (minimized / other-Space / blank
    /// frame): show its last-known frame, else the labeled placeholder.
    func resolveUncapturable(_ id: ChromeWindow.ID, key: WindowKey) {
        states[id] = frame(for: key).map { .image($0) } ?? .placeholder
    }

    /// Resolve a window when its `CGWindowID` is unavailable — the Screen-Recording-denied
    /// degrade, which must not do AX IPC on the main thread to get one. Falls back to any
    /// frame stored for that **pid**, so a revoked permission shows the fleet's last-known
    /// snapshots instead of a grid of "No preview" (the previous synthetic `windowID: 0` key
    /// could never match anything the mirror had written).
    func resolveUncapturable(_ id: ChromeWindow.ID, pid: pid_t) {
        let prefix = "\(pid):"
        let match = known.first { $0.hasPrefix(prefix) }
            .flatMap { cache.object(forKey: $0 as NSString) }
        states[id] = match.map { .image($0) } ?? .placeholder
    }

    /// Start a new summon: clear the view-facing `states` only. The `cache` is **preserved**
    /// so last-known frames survive to the next summon.
    func reset() {
        states.removeAll()
    }
}
