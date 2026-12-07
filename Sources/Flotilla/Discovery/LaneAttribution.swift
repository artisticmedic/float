import Darwin
import Foundation
import os.log

/// What lane a Chrome instance belongs to, and which dev-server port that lane is serving.
struct LaneInfo: Equatable {
    /// The lane's name as its terminal shows it — a cmux tab ("✳ landing") or a Rex pane.
    /// This is the lane's human identity; empty when the Chrome couldn't be attributed.
    var surface: String
    /// The cmux workspace or Rex session the lane sits in ("onboarding"). Context for the tooltip,
    /// not the card title — several surfaces share one workspace.
    var workspace: String
    /// The lane's listening dev-server ports, ascending, noise-filtered (`LaneAttribution.isDevPort`).
    var ports: [Int]
    /// The loopback port this Chrome instance holds a live connection to **right now**. Exact,
    /// but intermittent: a tab that finished loading and holds no socket (no HMR, idle for hours)
    /// has none, which is why it is backed by `lastConnectedPort`.
    var connectedPort: Int?

    /// The last port this instance was seen connected to this session (`LanePortCache`). Sampled
    /// at every summon and every activation, so a lane keeps its port on the card through the
    /// long stretches where the page is just sitting there.
    var lastConnectedPort: Int?

    /// What the card's port chip shows, in order of how directly it answers "what is this window
    /// on": the live connection, then the last one seen, then the lane's own lowest dev port.
    /// `nil` when nothing about this instance points at a server.
    var primaryPort: Int? { connectedPort ?? lastConnectedPort ?? ports.first }

    var isEmpty: Bool { surface.isEmpty && workspace.isEmpty && ports.isEmpty && primaryPort == nil }
}

struct LaneAttributionSnapshot {
    let lanes: [pid_t: LaneInfo]
    let queriedPids: Set<pid_t>
    /// Browsers whose lane was found but whose name couldn't be read this time (a chat whose
    /// session titles didn't load). Their known name survives; everything else updates.
    var unknownLabelPids: Set<pid_t> = []
}

/// Unavailable lookups retain known data. Successful lookups can clear examined browsers.
struct LaneAttributionCache {
    private(set) var lanes: [pid_t: LaneInfo] = [:]

    mutating func update(_ snapshot: LaneAttributionSnapshot?, livePids: Set<pid_t>) {
        lanes = lanes.filter { livePids.contains($0.key) }
        guard let snapshot else { return }
        for pid in snapshot.queriedPids.intersection(livePids) {
            var info = snapshot.lanes[pid]
            if snapshot.unknownLabelPids.contains(pid), let known = lanes[pid]?.surface.trimmedNonEmpty {
                info = info ?? LaneInfo(surface: "", workspace: "", ports: [], connectedPort: nil, lastConnectedPort: nil)
                if info?.surface.isEmpty == true { info?.surface = known }
            }
            lanes[pid] = info
        }
    }
}

/// Resolves each Chrome instance to its terminal lane + dev-server ports, from live process state.
///
/// **Why not the registry.** The optional `~/.fleet/instances.json` carries
/// `{worktree, ticket, label, pid}`, but a launcher can write its `pid` null, so those entries
/// never join a window, and an entry that does carry the pid has a label looked up once at
/// launch. The process tree holds the live answer. In cmux 1.0 an agent runs in one of two
/// places, and cmux stamps the agent process's environment with which:
///
///     Chrome ← chrome-devtools-mcp ← claude ← zsh ← login ← cmux-tui __terminal-host   CMUX_TUI_TERMINAL_ID
///     Chrome ← chrome-devtools-mcp ← claude ← acpmux __agent-host                      CMUX_AGENT_SESSION
///
/// The agent is any CLI whose browser descends from it: Claude Code, Codex, Cursor, or Antigravity
/// (`agy`: `Chrome ← chrome-devtools-mcp ← antigravity ← zsh ← cmux-holder`,
/// with `CMUX_TUI_TERMINAL_ID` passed through to Chrome).
///
/// so the nearest process carrying either variable names the terminal tab or chat tab that owns
/// a Chrome, and `cmux --json agents snapshot` names that tab and its workspace the way the
/// sidebar does. Rex stamps its panes the same way (`RexLanes`), and both terminals can run side
/// by side, so both are read on every summon:
///
///     Chrome ← chrome-devtools-mcp ← claude ← zsh ← login ← rex (server)                REX_BLOCK
///
/// Flotilla reads sockets and environments through libproc and `sysctl` instead of
/// `lsof`/`ps` (no fork per pid).
///
/// **Cost.** Two cmux subprocesses (`agents snapshot`, `acp ls`; ~35–90ms each measured), one
/// `rex do` (~30ms), plus libproc walks over this user's processes (listening sockets) and the
/// lanes' processes (cwds) — a summon-time cost, never idle work.
/// Every step degrades to empty rather than throwing: no cmux and no Rex, no lane, and the cards
/// render exactly as they did before.
enum LaneAttribution {
    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "lanes")

    /// Where a cmux 1.0 CLI lives. A GUI app inherits a bare `PATH`
    /// (`/usr/bin:/bin:/usr/sbin:/sbin`) — not the login shell's — so `cmux` has to be found by
    /// absolute path, not by name. cmux NIGHTLY became a 1.0 build and replaced cmux
    /// NEXT, which can stay installed but no longer updates; NEXT's CLI fails fast when its app isn't
    /// running, so it costs little as the fallback. A 0.6x CLI at the NIGHTLY path has neither
    /// `agents snapshot` nor `acp`, and reads as unavailable.
    private static let cmuxCandidates = [
        "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux",
        "/Applications/cmux NEXT.app/Contents/Resources/bin/cmux",
        "/opt/homebrew/bin/cmux",
        "/usr/local/bin/cmux",
    ]

    /// Path depth in components, for picking the more specific of two worktree roots.
    private static func depth(of path: String) -> Int {
        path.split(separator: "/").count
    }

    /// The worktrees a lane works in, out of every root its processes sit in. Deepest wins: a repo
    /// root is an ancestor of every worktree cut from it, so keeping the shallow one would let one
    /// lane claim every sibling lane's servers. Depth is counted in path COMPONENTS — comparing
    /// string length only works when the deeper path also happens to be the longer one, and a
    /// worktree can be named `app-e` under a repo root called `acme`.
    ///
    /// Roots tied at the deepest level are all kept. Keeping one left the pick to `Set` order:
    /// a lane with processes in two sibling worktrees lost its ports on about
    /// one summon in five, whenever the worktree serving nothing won.
    static func deepestRoots(_ roots: Set<String>) -> Set<String> {
        guard let deepest = roots.map(depth(of:)).max() else { return [] }
        return roots.filter { depth(of: $0) == deepest }
    }

    /// A dev server's port, as opposed to an ephemeral one. Chrome-side sockets and the OS's
    /// ephemeral range (32768+) produce a lot of five-digit noise — a lane typically listens on
    /// 3200/3400/8798 and also on whatever HMR and the inspector grabbed. Anything from 1024 to
    /// 9999 is a port somebody chose; above that is almost always assigned.
    static func isDevPort(_ port: Int) -> Bool { port >= 1024 && port < 10_000 }

    /// Attribute each pid in `chromePids` to its lane. Runs the `cmux top` subprocess and the
    /// socket walks — call off the main thread. This runs independently of grid presentation.
    static func snapshot(chromePids: [pid_t], portCache: LanePortCache) -> LaneAttributionSnapshot? {
        guard !chromePids.isEmpty else { return LaneAttributionSnapshot(lanes: [:], queriedPids: []) }
        let started = DispatchTime.now().uptimeNanoseconds
        var completed = false
        defer {
            if !completed {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                let outcome = Task.isCancelled ? "cancelled" : "unavailable"
                log.info("lane attribution \(outcome, privacy: .public) — retaining known lanes elapsed=\(elapsed, format: .fixed(precision: 1), privacy: .public)ms")
            }
        }
        guard !Task.isCancelled, let terminals = TerminalLanes.load() else { return nil }
        let terminalsMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let table = ProcessTable.load()
        var resolver = LaneResolver(lanes: terminals, table: table)
        // A lane's processes are everything below a terminal's hosts, plus the dev servers an
        // agent started and detached. A server backgrounded with `nohup … &` from a tool shell is
        // reparented to launchd and leaves the tree, but keeps the lane variable it inherited.
        // It can run under a `bash` whose own environment is empty, so only the listener itself
        // names the lane. Every
        // process of this user is therefore checked for a listening dev port (~1,100 processes,
        // 15–27ms), and a listener outside the tree counts when its environment names a lane.
        var lanePids = Set(table.hostedPids)
        var listening: [pid_t: [Int]] = [:]
        for pid in table.userPids {
            let ports = Sockets.listeningPorts(of: pid).filter(isDevPort)
            guard !ports.isEmpty, lanePids.contains(pid) || resolver.lane(of: pid) != nil else { continue }
            listening[pid] = ports
            lanePids.insert(pid)
        }

        var worktrees = WorktreeIndex()

        // Which worktree does each lane work in? Not its agent's cwd — agents are often launched
        // from the repo root and `cd` into a worktree — but the deepest worktree any of the
        // lane's processes is sitting in. A lane can have 14 processes at
        // ~/projects/acme and 5 inside acme-app-landing, and it is the
        // deep ones that identify the lane.
        var visitedRoots: [String: Set<String>] = [:]
        for pid in lanePids {
            guard let lane = resolver.lane(of: pid),
                  let cwd = Sockets.currentDirectory(of: pid),
                  let root = worktrees.root(of: cwd)
            else { continue }
            visitedRoots[lane.id, default: []].insert(root)
        }
        let rootsByLane = visitedRoots.mapValues(deepestRoots)

        // Each listener joins to a lane through the worktree it is serving FROM — dev servers often
        // run in their own cmux tabs ("web :3400"), sibling to the agent's, so tab identity
        // alone never links them.
        var portsByRoot: [String: Set<Int>] = [:]
        var listenerPorts: Set<Int> = []
        for (pid, ports) in listening {
            listenerPorts.formUnion(ports)
            guard let cwd = Sockets.currentDirectory(of: pid), let root = worktrees.root(of: cwd)
            else { continue }
            portsByRoot[root, default: []].formUnion(ports)
        }

        var result: [pid_t: LaneInfo] = [:]
        var unknownLabels: Set<pid_t> = []
        for pid in chromePids {
            let lane = resolver.lane(of: pid)
            if lane?.labelUnknown == true { unknownLabels.insert(pid) }
            let laneRoots = lane.flatMap { rootsByLane[$0.id] } ?? []
            let lanePorts = laneRoots.reduce(into: Set<Int>()) { $0.formUnion(portsByRoot[$1] ?? []) }
            // A live connection only counts when it lands on a port something is really serving —
            // Chrome holds loopback sockets to plenty of things that aren't a dev server.
            let connected = portCache.observe(pid: pid, in: table, listeners: listenerPorts)
            // A remembered port is only shown while something is still serving it. The activation
            // sampler records any loopback peer in the dev range — which could be a local proxy on
            // :8080 that has nothing to do with the lane — and `primaryPort` ranks the remembered
            // value above the lane's real ports, so an unvalidated one would win and mislabel the
            // card.
            let remembered = portCache.lastPort(for: pid).flatMap { listenerPorts.contains($0) ? $0 : nil }
            let info = LaneInfo(
                surface: lane?.label ?? "",
                workspace: lane?.workspace ?? "",
                ports: lanePorts.sorted(),
                connectedPort: connected,
                lastConnectedPort: remembered
            )
            guard !info.isEmpty else { continue }
            result[pid] = info
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        completed = true
        log.info("""
            lane attribution — chrome=\(chromePids.count, privacy: .public) \
            attributed=\(result.count, privacy: .public) \
            lanes=\(rootsByLane.count, privacy: .public) \
            lanePids=\(lanePids.count, privacy: .public) \
            cmux=\(terminals.cmux != nil, privacy: .public) \
            rex=\(terminals.rex != nil, privacy: .public) \
            terminals=\(terminalsMs, format: .fixed(precision: 1), privacy: .public)ms \
            elapsed=\(String(format: "%.1f", elapsed), privacy: .public)ms
            """)
        return LaneAttributionSnapshot(lanes: result, queriedPids: Set(chromePids), unknownLabelPids: unknownLabels)
    }
}

// MARK: - Terminal lanes

/// One place an agent runs — a cmux tab, a Rex pane — as the terminal that hosts it names it.
struct TerminalLane: Equatable {
    /// Unique per tab or pane. Labels repeat — two workspaces can each hold a tab called "web" —
    /// so keying anything by label would merge two lanes and hand one the other's ports.
    let id: String
    /// What the terminal calls the lane: a name someone gave it, else the title its program set.
    /// `nil` rather than an id when blank, so `LabelResolver` drops through to the window title
    /// instead of putting `term_…` on the card.
    let label: String?
    /// The workspace (cmux) or session (Rex) the lane sits in; context for the tooltip, not the
    /// card title.
    let workspace: String?
    /// A cmux chat tab with no name of its own, titled from `acp ls`.
    var labelNeedsSessionTitle = false
    /// The lane is known but its name couldn't be read this time: its terminal didn't answer, or
    /// a cmux chat's session titles didn't load. `LaneAttributionCache` keeps the name it had.
    var labelUnknown = false
}

/// Every terminal Flotilla attributes lanes through. Either can be missing — not installed, not
/// running, or not answering — and the other still names its lanes. A process naming a lane in a
/// terminal that didn't answer still gets a lane (its processes share a worktree all the same),
/// with its label marked unknown so the card keeps the name it already had.
struct TerminalLanes {
    var cmux: CmuxLanes?
    var rex: RexLanes?

    /// The environment variables `lane(environment:)` reads.
    static let variables = [CmuxLanes.chatVariable, CmuxLanes.terminalVariable, RexLanes.blockVariable]

    /// `nil` only when no terminal answered, which reads as "attribution unavailable" and keeps
    /// every known lane. Rex goes first: it answers in ~30ms, and cmux can spend its whole
    /// timeout on an installed-but-stopped build.
    static func load() -> TerminalLanes? {
        let rex = RexLanes.load()
        let cmux = Task.isCancelled ? nil : CmuxLanes.load()
        guard cmux != nil || rex != nil else { return nil }
        return TerminalLanes(cmux: cmux, rex: rex)
    }

    /// cmux's variables outrank Rex's. Rex's server is a launchd job, so a Rex pane never
    /// inherits a cmux variable; a cmux process inherits `REX_BLOCK` when cmux itself was started
    /// from a Rex pane, and then the cmux variable is the inner, truer one.
    func lane(environment: [String: String]) -> TerminalLane? {
        if var lane = (cmux ?? .unavailable).lane(environment: environment) {
            lane.labelUnknown = cmux == nil || (lane.labelNeedsSessionTitle && cmux?.sessionTitlesLoaded != true)
            return lane
        }
        if var lane = (rex ?? .unavailable).lane(environment: environment) {
            lane.labelUnknown = rex == nil
            return lane
        }
        return nil
    }
}

// MARK: - cmux 1.0 lanes

/// The terminal tabs and chat tabs cmux 1.0 knows about, keyed the way their processes name
/// them: a terminal by the `CMUX_TUI_TERMINAL_ID` its shell inherits, a chat by the
/// `CMUX_AGENT_SESSION` acpmux gives its agent.
///
/// Built from `cmux --json agents snapshot` (tabs, terminals, panes, screens, workspaces) plus
/// `cmux acp ls` for chat titles — a chat tab's own `name` is usually null, and the sidebar shows
/// the session's title instead. Parsed with `JSONSerialization` rather than `Decodable` on
/// purpose: the snapshot is a moving schema (`schema_version`), and one field changing type
/// should cost that one label, not every lane.
struct CmuxLanes {
    /// A cmux lane's label is the tab's name, else the terminal's title or the chat's session
    /// title — what the sidebar shows.
    typealias Lane = TerminalLane

    static let terminalVariable = "CMUX_TUI_TERMINAL_ID"
    static let chatVariable = "CMUX_AGENT_SESSION"

    private(set) var terminals: [String: Lane] = [:]
    private(set) var chats: [String: Lane] = [:]
    /// Whether `acp ls` answered. When it didn't, an unnamed chat tab's label is unknown rather
    /// than absent, and `LaneAttributionCache` keeps the one it already had.
    private(set) var sessionTitlesLoaded = false

    /// No tabs and no titles: what `TerminalLanes` reads a cmux variable against when cmux didn't
    /// answer, so the process still gets a lane — unlabeled.
    static let unavailable = CmuxLanes()
    private init() {}

    /// Try every installed cmux until one answers with a snapshot. A parsed snapshot with no tabs
    /// is an answer — every lane closed — and must clear known lanes, so only a failed or
    /// malformed response moves on to the next binary (and, after the last, reads as
    /// unavailable, which keeps them).
    static func load() -> CmuxLanes? {
        let deadline = DispatchTime.now() + .seconds(3)
        func remaining() -> TimeInterval? {
            let now = DispatchTime.now().uptimeNanoseconds
            guard !Task.isCancelled, now < deadline.uptimeNanoseconds else { return nil }
            return Double(deadline.uptimeNanoseconds - now) / 1_000_000_000
        }
        for binary in LaneAttribution.cmuxBinaries {
            guard let timeout = remaining() else { return nil }
            guard let snapshot = Subprocess.run(binary, ["--json", "agents", "snapshot"], timeout: timeout),
                  let snapshotData = snapshot.data(using: .utf8)
            else { continue }
            // Chat titles are a nicety: without them a chat lane still attributes and its ports
            // still join, the card just falls back to the window title.
            let sessions = remaining().flatMap {
                Subprocess.run(binary, ["acp", "ls", "--json", "--machine", "local",
                                        "--fields", "sessionId,title"], timeout: $0)
            }
            if let lanes = CmuxLanes(snapshot: snapshotData, sessions: sessions?.data(using: .utf8)) {
                return lanes
            }
        }
        return nil
    }

    /// `nil` when `snapshot` isn't a cmux 1.0 agents snapshot at all.
    init?(snapshot: Data, sessions: Data?) {
        guard let root = (try? JSONSerialization.jsonObject(with: snapshot)) as? [String: Any],
              let tabs = root["tabs"] as? [[String: Any]]
        else { return nil }

        func records(_ key: String) -> [[String: Any]] { root[key] as? [[String: Any]] ?? [] }
        func index(_ key: String, _ field: String) -> [String: String] {
            var out: [String: String] = [:]
            for record in records(key) {
                if let id = record["id"] as? String, let value = record[field] as? String { out[id] = value }
            }
            return out
        }
        let workspaceName = index("workspaces", "name")
        let workspaceOfScreen = index("screens", "workspace_id")
        let screenOfPane = index("panes", "screen_id")
        func workspace(ofPane pane: String?) -> String? {
            pane.flatMap { screenOfPane[$0] }.flatMap { workspaceOfScreen[$0] }
                .flatMap { workspaceName[$0] }?.trimmedNonEmpty
        }

        var sessionTitle: [String: String] = [:]
        if let sessions,
           let list = ((try? JSONSerialization.jsonObject(with: sessions)) as? [String: Any])?["sessions"] as? [[String: Any]] {
            sessionTitlesLoaded = true
            for session in list {
                if let id = session["sessionId"] as? String, let title = (session["title"] as? String)?.trimmedNonEmpty {
                    sessionTitle[id] = title
                }
            }
        }

        var tabByID: [String: [String: Any]] = [:]
        for tab in tabs {
            guard let id = tab["id"] as? String else { continue }
            tabByID[id] = tab
            guard tab["content_kind"] as? String == "conversation",
                  let session = ((tab["extra"] as? [String: Any])?["conversation"] as? [String: Any])
                      .flatMap({ $0["agent_session"] as? [String: Any] })?["session"] as? String
                      ?? tab["agent_session"] as? String
            else { continue }
            let name = (tab["name"] as? String)?.trimmedNonEmpty
            chats[session] = Lane(
                id: id,
                label: name ?? sessionTitle[session],
                workspace: workspace(ofPane: tab["pane_id"] as? String),
                labelNeedsSessionTitle: name == nil
            )
        }
        // A session with no tab (started headless through `cmux acp`) is still a lane: its
        // processes join to its worktree, and its title is the only name it has.
        for (session, title) in sessionTitle where chats[session] == nil {
            chats[session] = Lane(id: "session:\(session)", label: title, workspace: nil, labelNeedsSessionTitle: true)
        }

        for terminal in records("terminals") {
            guard let id = terminal["id"] as? String else { continue }
            let tab = (terminal["tab_id"] as? String).flatMap { tabByID[$0] }
            terminals[id] = Lane(
                // A terminal whose workspace was closed keeps running with no tab.
                id: tab?["id"] as? String ?? id,
                label: (tab?["name"] as? String)?.trimmedNonEmpty ?? (terminal["title"] as? String)?.trimmedNonEmpty,
                workspace: workspace(ofPane: tab?["pane_id"] as? String)
            )
        }
    }

    /// The lane an environment names. The chat variable wins over the terminal one: it is set on
    /// the agent itself, while a terminal id could have been inherited from wherever acpmux was
    /// started. A variable naming a tab the snapshot doesn't have still yields a lane — its
    /// processes share a worktree all the same — just without a label.
    func lane(environment: [String: String]) -> Lane? {
        if let session = environment[Self.chatVariable]?.trimmedNonEmpty {
            return chats[session]
                ?? Lane(id: "session:\(session)", label: nil, workspace: nil, labelNeedsSessionTitle: true)
        }
        if let terminal = environment[Self.terminalVariable]?.trimmedNonEmpty {
            return terminals[terminal] ?? Lane(id: terminal, label: nil, workspace: nil)
        }
        return nil
    }
}

// MARK: - Rex lanes

/// The panes a Rex server knows about, keyed by the `REX_BLOCK` Rex gives each pane's shell
/// (Chrome inherits it through `claude ← chrome-devtools-mcp`, as it does the
/// cmux variables).
///
/// Rex's nouns map onto cmux's: a Rex **session** is the workspace, a **window** is a tab, and a
/// **block** is a pane — the lane. A pane's label is `shell` until someone renames it and a
/// window's is `Window <last 8 hex of its id>`, so neither is a name until it differs from that
/// default. The title is what the pane's program last set (Claude Code sets its session title).
struct RexLanes {
    static let blockVariable = "REX_BLOCK"

    private(set) var blocks: [String: TerminalLane] = [:]

    /// No panes: what `TerminalLanes` reads `REX_BLOCK` against when Rex didn't answer.
    static let unavailable = RexLanes()
    private init() {}

    /// Where the Rex CLI lives. A GUI app's `PATH` is bare, so like cmux it has to be found by
    /// absolute path. The first is the CLI that ships with the server Rex keeps current, the one
    /// its own panes put on `PATH`; the app bundle's helper is the fallback.
    private static let candidates = [
        NSHomeDirectory() + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
        "/Applications/Rex Beta.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex",
        "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex",
        "/opt/homebrew/bin/rex",
        "/usr/local/bin/rex",
    ]

    static let binary: String? = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }

    /// One `rex do` call lists every session, window and pane, with each terminal pane's title.
    /// The CLI's own commands would take a subprocess per session plus one per pane. A script
    /// starts attached to no session, so it attaches to each before reading its view. An empty
    /// Lua table encodes as `{}`, which is why the session count rides along: it tells "no panes"
    /// apart from a malformed answer.
    static let script = """
        local listed = rex.call("session.list", {})
        if not listed then error("session.list failed") end
        local blocks = {}
        for _, s in ipairs(listed.sessions or {}) do
          rex.call("session.attach", {session_id = s.session_id})
          local view = rex.call("session.view", {session_id = s.session_id})
          for _, w in ipairs(view and view.windows or {}) do
            for _, layer in ipairs(w.layers or {}) do
              for _, b in ipairs(layer.blocks or {}) do
                local title
                if b.creator_name == "com.superlogical.terminal" then
                  local t = rex.call("block.method", {session_id = s.session_id, block_id = b.block_id, method = "title"})
                  title = t and t.title
                end
                blocks[#blocks + 1] = {block_id = b.block_id, label = b.label, flavor = b.flavor, title = title,
                                       window_id = w.window_id, window = w.label, session = s.label}
              end
            end
          end
        end
        return {sessions = #(listed.sessions or {}), blocks = blocks}
        """

    /// `--autostart=false`: the CLI starts a server when none is running, and a summon must never
    /// launch Rex. With no server it exits nonzero, which reads as unavailable.
    static func load(timeout: TimeInterval = 2) -> RexLanes? {
        guard let binary, !Task.isCancelled,
              let output = Subprocess.run(binary, ["--autostart=false", "do", "-e", script, "--json"], timeout: timeout)
        else { return nil }
        return RexLanes(json: Data(output.utf8))
    }

    /// `nil` when `json` isn't the script's answer.
    init?(json: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              root["sessions"] is NSNumber
        else { return nil }
        for block in root["blocks"] as? [[String: Any]] ?? [] {
            guard let id = block["block_id"] as? String else { continue }
            func string(_ key: String) -> String? { (block[key] as? String)?.trimmedNonEmpty }
            let defaultPane = (block["flavor"] as? String)?.split(separator: ".").last.map(String.init) ?? "shell"
            let pane = string("label").flatMap { $0 == defaultPane ? nil : $0 }
            let defaultTab = (block["window_id"] as? String).map { "Window \($0.suffix(8))" }
            let tab = string("window").flatMap { $0 == defaultTab ? nil : $0 }
            blocks[id] = TerminalLane(id: id, label: pane ?? tab ?? string("title"), workspace: string("session"))
        }
    }

    /// A `REX_BLOCK` naming a pane the server doesn't list (closed, or the pane's program
    /// outlived it) still yields a lane, unlabeled.
    func lane(environment: [String: String]) -> TerminalLane? {
        guard let block = environment[Self.blockVariable]?.trimmedNonEmpty else { return nil }
        return blocks[block] ?? TerminalLane(id: block, label: nil, workspace: nil)
    }
}

/// Which lane owns a pid: the lane named by the nearest process — the pid itself, else its
/// closest ancestor — whose environment carries a lane variable, never looking past a terminal's
/// host process.
///
/// Nearest wins because a lane can start inside another: an agent with its own chat session
/// launched from a terminal tab carries both variables, and its subtree is the chat's. Most
/// processes answer from their own environment (Chrome, a dev server and the agent all inherit
/// it), so the climb is usually zero steps; it only climbs past a process whose environment
/// can't be read or was replaced (`login` runs as root; an MCP server may get a pared-down env).
/// Memoized, so one summon reads each process at most once. The walk stops at the terminals' own
/// processes (`ProcessTable.hostNames`): they don't belong to one lane, and if one of them was
/// started from a terminal its inherited lane variable would otherwise claim every tab it hosts.
struct LaneResolver {
    typealias Lane = TerminalLane
    private let lanes: TerminalLanes
    private let parent: (pid_t) -> pid_t?
    private let isHost: (pid_t) -> Bool
    private let environment: (pid_t) -> [String: String]
    private var memo: [pid_t: Lane?] = [:]

    init(lanes: TerminalLanes, table: ProcessTable) {
        let reader = ProcessEnvironment()
        self.init(lanes: lanes, parent: table.parent(of:), isHost: table.isHost(_:)) {
            reader.values(of: TerminalLanes.variables, pid: $0)
        }
    }

    init(lanes: TerminalLanes, parent: @escaping (pid_t) -> pid_t?, isHost: @escaping (pid_t) -> Bool,
         environment: @escaping (pid_t) -> [String: String]) {
        self.lanes = lanes
        self.parent = parent
        self.isHost = isHost
        self.environment = environment
    }

    mutating func lane(of pid: pid_t) -> Lane? {
        // Climb until something answers: a memoized pid, a lane variable, a host, the top.
        // Everything climbed past had no lane of its own, so it inherits the answer.
        var chain: [pid_t] = []
        var found: Lane?
        var current = pid
        while chain.count < 64 {
            if let known = memo[current] { found = known; break }
            if current <= 1 || isHost(current) { break }
            if let lane = lanes.lane(environment: environment(current)) {
                memo.updateValue(lane, forKey: current)
                found = lane
                break
            }
            chain.append(current)
            guard let next = parent(current), next != current else { break }
            current = next
        }
        for pid in chain { memo.updateValue(found, forKey: pid) }
        return found
    }
}

/// A process's environment at exec, from `KERN_PROCARGS2` — readable for same-user processes
/// without privilege, no `ps eww` fork. One reusable buffer: `KERN_ARGMAX` is a megabyte, and a
/// summon reads a few dozen environments.
final class ProcessEnvironment {
    private var buffer: [UInt8]

    init() {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let max = sysctl(&mib, 2, &argmax, &size, nil, 0) == 0 && argmax > 0 ? Int(argmax) : 1 << 20
        buffer = [UInt8](repeating: 0, count: max)
    }

    /// The values of `names` in `pid`'s environment; empty when it can't be read (another user's
    /// process, or one that has exited).
    func values(of names: [String], pid: pid_t) -> [String: String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [:] }
        return Self.parse(buffer.prefix(size), names: names)
    }

    /// `KERN_PROCARGS2` layout: `argc` as an `Int32`, the exec path, NUL padding, `argc` argument
    /// strings, then the environment strings, ending at an empty string.
    static func parse(_ bytes: ArraySlice<UInt8>, names: [String]) -> [String: String] {
        let start = bytes.startIndex
        guard bytes.count > MemoryLayout<Int32>.size else { return [:] }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = start + MemoryLayout<Int32>.size
        let end = bytes.endIndex
        while index < end, bytes[index] != 0 { index += 1 }
        while index < end, bytes[index] == 0 { index += 1 }
        var skipped: Int32 = 0
        while index < end, skipped < argc {
            while index < end, bytes[index] != 0 { index += 1 }
            index += 1
            skipped += 1
        }
        let prefixes = names.map { (name: $0, bytes: Array("\($0)=".utf8)) }
        var found: [String: String] = [:]
        while index < end {
            let entry = index
            while index < end, bytes[index] != 0 { index += 1 }
            guard index > entry else { break }
            for prefix in prefixes where found[prefix.name] == nil
                && bytes[entry..<index].starts(with: prefix.bytes) {
                found[prefix.name] = String(decoding: bytes[(entry + prefix.bytes.count)..<index], as: UTF8.self)
            }
            if found.count == names.count { break }
            index += 1
        }
        return found
    }
}

// MARK: - Process table

/// pid → ppid for every process, from one `sysctl` call. Used to expand a Chrome browser pid to
/// its whole helper tree (Chrome's network sockets live in a helper child, not the browser), and
/// to walk a process up to the terminal lane that owns it.
struct ProcessTable {
    private let childrenOf: [pid_t: [pid_t]]
    private let parentOf: [pid_t: pid_t]
    /// The terminals' own processes — cmux's session daemon, terminal hosts, acpmux daemon and
    /// agent hosts, and the Rex server. Everything below them is a lane's.
    private let hosts: Set<pid_t>
    /// Every process running as this user — the only ones whose sockets and environment can be
    /// read without privilege.
    let userPids: [pid_t]

    /// Executable names (`p_comm`) of the processes that host lanes rather than belong to one.
    /// `cmux` is one multi-call binary: `acpmux` and `cmux-tui` are symlinks to it, so the session
    /// daemon, the acpmux daemon and every agent host report `cmux` whatever `ps` prints as argv.
    /// Terminal hosts run a copy named `cmux-tui-host` from Application Support (on both
    /// cmux NEXT 1.0 and cmux NIGHTLY 1.0). Later NIGHTLY builds parent every
    /// terminal's shell from one `cmux-holder` instead; without it here, everything an agent runs in
    /// a terminal falls outside `hostedPids`. The symlink names stay listed in case a
    /// later build execs them directly. The Rex server, which parents every pane's `login`, is
    /// `rex` (on Rex Beta 0.1.0); the Rex app itself is `Rex` and parents no
    /// panes. Agents' own `cmux …` and `rex …` CLI calls match too; they are leaves, so stopping at
    /// them costs nothing.
    static let hostNames: Set<String> = ["cmux", "cmux-holder", "cmux-tui-host", "cmux-tui", "acpmux", "rex"]

    /// Two attempts, with headroom on the buffer. The classic `KERN_PROC_ALL` race: a process
    /// starts between the sizing call and the fetch, the buffer no longer fits, and the second
    /// `sysctl` fails with ENOMEM. Returning an empty table on that would take out every port chip
    /// for the summon (Chrome's sockets live in helper CHILDREN, so an empty tree finds nothing)
    /// with nothing on screen to say why.
    static func load() -> ProcessTable {
        for attempt in 0..<2 {
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
            var sized = 0
            guard sysctl(&mib, 4, nil, &sized, nil, 0) == 0, sized > 0 else { continue }
            // 1/8 headroom covers the handful of processes that can appear in the gap.
            var size = sized + sized / 8
            var procs = [kinfo_proc](
                repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 1
            )
            guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else {
                if attempt == 0 { continue }
                return ProcessTable(childrenOf: [:], parentOf: [:], hosts: [], userPids: [])
            }
            let uid = getuid()
            var childrenOf: [pid_t: [pid_t]] = [:]
            var parentOf: [pid_t: pid_t] = [:]
            var hostPids: Set<pid_t> = []
            var mine: [pid_t] = []
            for proc in procs.prefix(size / MemoryLayout<kinfo_proc>.stride) {
                let pid = proc.kp_proc.p_pid
                childrenOf[proc.kp_eproc.e_ppid, default: []].append(pid)
                parentOf[pid] = proc.kp_eproc.e_ppid
                var comm = proc.kp_proc.p_comm
                let name = withUnsafeBytes(of: &comm) { raw in
                    String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                }
                if hostNames.contains(name) { hostPids.insert(pid) }
                if proc.kp_eproc.e_ucred.cr_uid == uid { mine.append(pid) }
            }
            return ProcessTable(childrenOf: childrenOf, parentOf: parentOf, hosts: hostPids, userPids: mine)
        }
        return ProcessTable(childrenOf: [:], parentOf: [:], hosts: [], userPids: [])
    }

    func parent(of pid: pid_t) -> pid_t? { parentOf[pid] }

    func isHost(_ pid: pid_t) -> Bool { hosts.contains(pid) }

    /// Every process below a host — the only ones a lane can own. The hosts nest (each cmux
    /// terminal host is the session daemon's child), so the walk dedupes.
    var hostedPids: [pid_t] {
        var result: [pid_t] = []
        var seen = hosts
        var queue = Array(hosts)
        while let pid = queue.popLast() {
            for child in childrenOf[pid] ?? [] where !seen.contains(child) {
                seen.insert(child)
                queue.append(child)
                result.append(child)
            }
        }
        return result
    }

    /// `root` plus every descendant.
    func tree(of root: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var queue = [root]
        var seen: Set<pid_t> = [root]
        while let pid = queue.popLast() {
            result.append(pid)
            for child in childrenOf[pid] ?? [] where !seen.contains(child) {
                seen.insert(child)
                queue.append(child)
            }
        }
        return result
    }
}

// MARK: - Sockets (libproc)

/// The socket half of what `lsof` reports, read directly through libproc — same-user processes
/// need no privilege, and it costs no fork per pid.
enum Sockets {
    /// `pid`'s current working directory, or nil when it can't be read (a process owned by
    /// another user, or one that exited between the process listing and this call).
    static func currentDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// TCP ports `pid` is listening on.
    static func listeningPorts(of pid: pid_t) -> [Int] {
        tcpSockets(of: pid).compactMap { socket in
            socket.state == TSI_S_LISTEN ? socket.localPort : nil
        }
    }

    /// Loopback ports that `root`'s process tree currently holds an ESTABLISHED connection TO —
    /// i.e. the dev servers these windows are actually talking to.
    static func loopbackPeerPorts(ofTree root: pid_t, in table: ProcessTable) -> Set<Int> {
        var ports: Set<Int> = []
        for pid in table.tree(of: root) {
            for socket in tcpSockets(of: pid)
            where socket.state == TSI_S_ESTABLISHED && socket.isLoopbackPeer && socket.peerPort > 0 {
                ports.insert(socket.peerPort)
            }
        }
        return ports
    }

    private struct TCPSocket {
        let localPort: Int
        let peerPort: Int
        let state: Int32
        let isLoopbackPeer: Bool
    }

    private static func tcpSockets(of pid: pid_t) -> [TCPSocket] {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return [] }
        var descriptors = [proc_fdinfo](
            repeating: proc_fdinfo(), count: Int(bufferSize) / MemoryLayout<proc_fdinfo>.stride
        )
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, bufferSize)
        guard used > 0 else { return [] }

        var sockets: [TCPSocket] = []
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        for descriptor in descriptors.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride)
        where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP)
            else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            sockets.append(
                TCPSocket(
                    // Ports come off the wire in network byte order.
                    localPort: Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))),
                    peerPort: Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_fport))),
                    state: tcp.tcpsi_state,
                    isLoopbackPeer: isLoopback(family: info.psi.soi_family, endpoint: tcp.tcpsi_ini)
                )
            )
        }
        return sockets
    }

    /// 127.0.0.0/8 for IPv4, `::1` for IPv6.
    /// Takes the whole `in_sockinfo` rather than its `insi_faddr` member: that member's type is
    /// an anonymous C union, which Swift only names as `in_sockinfo.__Unnamed_union_insi_faddr`.
    private static func isLoopback(family: Int32, endpoint: in_sockinfo) -> Bool {
        switch family {
        case AF_INET:
            return UInt32(bigEndian: endpoint.insi_faddr.ina_46.i46a_addr4.s_addr) >> 24 == 127
        case AF_INET6:
            let words = endpoint.insi_faddr.ina_6.__u6_addr.__u6_addr32
            return words.0 == 0 && words.1 == 0 && words.2 == 0 && words.3.bigEndian == 1
        default:
            return false
        }
    }
}

// MARK: - Worktrees

/// Maps a directory to the git worktree (or repo) that contains it, memoized.
///
/// This is what joins a lane to its dev servers: the agent's processes sit somewhere inside
/// `…/acme-app-landing`, the server's inside `…/acme-app-landing/apps/web`,
/// and both resolve to the same root. A linked worktree carries a `.git` FILE rather than a
/// directory, so the check is for either.
private struct WorktreeIndex {
    private var cache: [String: String?] = [:]

    mutating func root(of directory: String) -> String? {
        if let known = cache[directory] { return known }
        var found: String?
        var url = URL(fileURLWithPath: directory).standardizedFileURL
        // Bounded walk: deep node_modules paths shouldn't turn one lookup into a long climb.
        for _ in 0..<24 {
            let path = url.path
            guard path != "/", !path.isEmpty else { break }
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                found = path
                break
            }
            url = url.deletingLastPathComponent()
        }
        cache[directory] = found
        return found
    }
}

// MARK: - Port cache

/// Remembers which dev-server port each Chrome instance was last seen talking to.
///
/// A window's connection is the only thing that ties it to a specific port (the lane's own cmux
/// surface usually serves nothing — the dev servers live in sibling surfaces), but Chrome only
/// holds that socket while the page is live. A lane idle for hours holds nothing at all
/// and its card comes up bare. So the observation is sampled at every summon **and** every
/// activation, and the last one sticks for the session.
///
/// Session-only and in-memory by design: a pid is meaningless after a restart, and a remembered
/// port whose server has since moved would be worse than no chip. Thread-safe — the summon path
/// samples from a detached task while activations arrive on the main thread.
final class LanePortCache {
    private var lastPort: [pid_t: Int] = [:]
    private var lastSampled: [pid_t: Date] = [:]
    private var sampling: Set<pid_t> = []
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "lanes")
    /// Serial: fast Cmd-Tabbing through 8–10 lanes is the app's core use case, and each sample is
    /// a `KERN_PROC_ALL` plus an fd walk over a Chrome helper tree. On a concurrent queue that
    /// burst becomes one thread per activation.
    private let queue = DispatchQueue(label: "com.timgailey.flotilla.laneports", qos: .utility)

    /// How long a sample stays fresh. A lane's port doesn't change on the timescale of a Cmd-Tab.
    private static let sampleInterval: TimeInterval = 2

    /// Sample `pid`'s process tree for a live loopback connection to one of `listeners`, remember
    /// it if found, and return it. Returns nil when the instance holds no such connection right
    /// now — `lastPort(for:)` is what covers that case.
    @discardableResult
    func observe(pid: pid_t, in table: ProcessTable, listeners: Set<Int>) -> Int? {
        let connected = Sockets.loopbackPeerPorts(ofTree: pid, in: table)
            .filter { listeners.contains($0) }
            .sorted()
            .first
        guard let connected else { return nil }
        lock.lock()
        let changed = lastPort[pid] != connected
        lastPort[pid] = connected
        lock.unlock()
        if changed { log.info("lane port — pid=\(pid, privacy: .public) port=\(connected, privacy: .public)") }
        return connected
    }

    /// Queue an activation-time sample for `pid`, unless one is in flight or a recent one still
    /// stands. Returns immediately — the caller is the main thread, mid-activation.
    func scheduleObserve(pid: pid_t) {
        lock.lock()
        let fresh = lastSampled[pid].map { Date().timeIntervalSince($0) < Self.sampleInterval } ?? false
        let busy = sampling.contains(pid)
        if !fresh && !busy { sampling.insert(pid) }
        lock.unlock()
        guard !fresh, !busy else { return }
        queue.async { [self] in
            observe(pid: pid)
            lock.lock()
            sampling.remove(pid)
            lastSampled[pid] = Date()
            lock.unlock()
        }
    }

    /// The activation-time entry point: sample `pid` with no summon machinery around it.
    ///
    /// Skips the summon path's cross-check against live listeners — proving a peer port is being
    /// served would mean walking every process's sockets, and the dev-port range is already a
    /// tight enough filter for a connection Chrome is holding to loopback.
    func observe(pid: pid_t) {
        let table = ProcessTable.load()
        let ports = Sockets.loopbackPeerPorts(ofTree: pid, in: table).filter(LaneAttribution.isDevPort)
        guard let port = ports.sorted().first else { return }
        lock.lock()
        let changed = lastPort[pid] != port
        lastPort[pid] = port
        lock.unlock()
        if changed { log.info("lane port — pid=\(pid, privacy: .public) port=\(port, privacy: .public) via=activation") }
    }

    func lastPort(for pid: pid_t) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return lastPort[pid]
    }
}

extension LaneAttribution {
    /// Every cmux binary present on disk, in preference order, resolved once.
    static let cmuxBinaries: [String] = cmuxCandidates.filter {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}
