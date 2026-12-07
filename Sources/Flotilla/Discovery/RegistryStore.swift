import Foundation
import os.log

/// One entry in `~/.fleet/instances.json` — a single worktree lane's Chrome
/// instance. Written by an external launcher; this type is the **read** side only.
///
/// Every field is optional on purpose: a lane object with a missing key must still decode
/// cleanly rather than throw. All-optional decoding — combined with the default `Decodable` behaviour of
/// silently ignoring unknown keys (`port`, `user_data_dir`) — is what lets the reader
/// tolerate the full failure matrix and stay forward-compatible with whatever fields a
/// writer adds later. Do NOT declare `CodingKeys` for the ignored fields; the
/// synthesized initializer already drops them.
struct RegistryEntry: Decodable {
    /// Absolute worktree path for this lane. Fallback label source (its basename).
    let worktree: String?

    /// Ticket id, e.g. `APP-123`. `""` / `nil` for idea lanes with no ticket.
    let ticket: String?

    /// Explicit display label the writer chose — the highest-precedence label.
    let label: String?

    /// Chrome main-process pid — the **only** join key to a live `ChromeWindow`.
    /// `pid_t` is `Int32`; `Decodable` maps a JSON number into it (an
    /// out-of-range number would throw, but is caught upstream). An entry without a pid
    /// cannot be correlated to a window and is dropped by `RegistryStore.entriesByPid()`.
    let pid: pid_t?

    /// `true` on entries an agent's browser wrapper writes for an agent's Chrome for Testing
    /// window. Its `label` is the terminal lane as the wrapper saw it at launch, so
    /// `LabelResolver` ranks Flotilla's own live lane attribution above it.
    var agent: Bool? = nil
}

/// Stateless reader for the fleet registry (`~/.fleet/instances.json`).
///
/// Static/stateless to mirror `ChromeEnumerator`. Read **once per summon** —
/// there is no file watcher and no cross-summon cache; the path is resolved and the file
/// re-read on every call. `~` is expanded via `FileManager.homeDirectoryForCurrentUser`,
/// never string surgery. Every read/parse failure degrades to an empty map — this
/// function NEVER throws to the UI and NEVER crashes: no `try!`, no force-unwrap, no
/// `fatalError` on this path.
enum RegistryStore {
    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "registry")

    /// Absolute path to the registry: `~/.fleet/instances.json` with `~` expanded to the
    /// current user's home directory. Computed fresh each access — cheap, and it keeps the
    /// per-summon read model honest (nothing is cached).
    static var registryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".fleet/instances.json")
    }

    /// Read the registry and return its live lanes keyed strictly by pid.
    ///
    /// - Returns: `[pid_t: RegistryEntry]` for a well-formed file. Entries whose `pid` is
    ///   nil are skipped — pid is the only join key. On duplicate pids,
    ///   last-wins (one pid == one `--user-data-dir` instance in the worktree case).
    ///
    /// Robustness — every failure mode returns `[:]` with a single log line and
    /// never throws to the caller / UI:
    ///   (a) file missing / unreadable → `Data(contentsOf:)` throws → caught → `[:]`.
    ///   (b) empty array `[]` → decodes to `[]` → fold produces `[:]`.
    ///   (c) malformed JSON (truncated, or a non-array root object) → decode throws →
    ///       caught → `[:]`.
    ///   (d) objects with missing keys → decode succeeds (all fields optional); any entry
    ///       without a pid is skipped in the fold.
    /// One `do/catch` guards read + decode; the pid-fold cannot throw. No `try!`, no
    /// force-unwrap, no `fatalError`, no `as!` anywhere on this path.
    static func entriesByPid() -> [pid_t: RegistryEntry] {
        let url = registryURL

        let entries: [RegistryEntry]
        do {
            let data = try Data(contentsOf: url)
            entries = try JSONDecoder().decode([RegistryEntry].self, from: data)
        } catch {
            // Covers (a) missing/unreadable file and (c) malformed / non-array JSON.
            // Degrade to an empty map — never propagate the error to the UI.
            log.info("registry read/decode failed — returning empty map: \(error.localizedDescription, privacy: .public)")
            return [:]
        }

        // Fold into a pid-keyed map. This step cannot throw. Entries without a pid can't
        // join a live window and are dropped — covers (d); duplicate pids resolve
        // last-wins. An empty array (b) simply produces an empty map here.
        var byPid: [pid_t: RegistryEntry] = [:]
        for entry in entries {
            guard let pid = entry.pid else { continue }
            byPid[pid] = entry
        }

        log.info("registry loaded — entries=\(entries.count, privacy: .public) pids=\(byPid.count, privacy: .public)")
        return byPid
    }
}
