import ApplicationServices
import Darwin
import Foundation

let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
func runFixture(_ fixture: String) throws -> Never {
    func recordPid() throws {
        if CommandLine.arguments.count > 2 {
            try String(getpid()).write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
        }
    }
    switch fixture {
    case "--large-output":
        FileHandle.standardOutput.write(Data(repeating: 120, count: 262_144))
        exit(0)
    case "--closed-stdout":
        try recordPid()
        close(STDOUT_FILENO)
        Thread.sleep(forTimeInterval: 5)
        exit(0)
    case "--ignore-term":
        signal(SIGTERM, SIG_IGN)
        try recordPid()
        FileHandle.standardOutput.write(Data("ready".utf8))
        Thread.sleep(forTimeInterval: 5)
        exit(0)
    case "--inherited-stdout":
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = ["--hold-stdout"]
        if CommandLine.arguments.count > 2 { child.arguments?.append(CommandLine.arguments[2]) }
        child.standardOutput = FileHandle.standardOutput
        try child.run()
        exit(0)
    case "--hold-stdout":
        try recordPid()
        Thread.sleep(forTimeInterval: 2)
        exit(0)
    default:
        fatalError("Unknown fixture: \(fixture)")
    }
}
if let fixture = CommandLine.arguments.dropFirst().first {
    try runFixture(fixture)
}

var failures = 0
func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() {
        print("PASS \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

var session = OverlaySession()
let abandoned = session.begin()
session.dismiss()
let current = session.begin()
check(!session.present(abandoned), "abandoned summon cannot present a newer opening")
check(session.isOpening && session.id == current, "stale completion preserves the current opening")
check(session.present(current), "current summon presents")
check(!session.present(current), "a summon presents once")
session.dismiss()
check(session.id == nil && !session.isOpening, "dismiss invalidates in-flight work")
check(!session.present(current), "dismissed summon cannot reopen")
let firstRaise = session.begin()
check(session.present(firstRaise) && session.beginRaise(targetPid: 11) == firstRaise, "current opening can raise")
check(session.beginRaise(targetPid: 11) == nil, "duplicate input cannot start another raise")
let nextRaise = session.begin()
check(session.present(nextRaise) && session.beginRaise(targetPid: 22) == nextRaise, "a newer opening can raise before an old completion")
check(!session.completeRaise(firstRaise) && session.beginRaise(targetPid: 22) == nil, "old completion cannot dismiss or unlock a newer raise")
check(session.completeRaise(nextRaise), "current raise can dismiss its opening")

var focusSession = OverlaySession()
let focusRequest = focusSession.begin()
_ = focusSession.present(focusRequest)
check(!focusSession.dismissIfFocusLost(focusRequest, event: .appResigned, isKey: true, applicationHasKeyWindow: false, activatedPid: nil) && focusSession.id == focusRequest,
      "a deferred application check is ignored after panel key focus returns")
check(!focusSession.dismissIfFocusLost(focusRequest, event: .appResigned, isKey: false, applicationHasKeyWindow: true, activatedPid: nil) && focusSession.id == focusRequest,
      "moving focus to a Flotilla window preserves the editor")
check(focusSession.dismissIfFocusLost(focusRequest, event: .workspaceActivated, isKey: true, applicationHasKeyWindow: true, activatedPid: 99) && focusSession.id == nil,
      "another app's activation dismisses before the panel resigns key")
let newerFocusRequest = focusSession.begin()
_ = focusSession.present(newerFocusRequest)
check(!focusSession.dismissIfFocusLost(focusRequest, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 99) && focusSession.id == newerFocusRequest,
      "a deferred key-loss callback cannot dismiss a newer opening")
check(focusSession.dismissIfFocusLost(newerFocusRequest, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 99) && focusSession.id == nil,
      "persistent key loss dismisses the current opening")
check(!focusSession.dismissIfFocusLost(newerFocusRequest, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 99),
      "a repeated key-loss callback is inert after dismissal")
let raisingOpening = focusSession.begin()
_ = focusSession.present(raisingOpening)
_ = focusSession.beginRaise(targetPid: 11)
let pendingOpening = focusSession.begin()
check(!focusSession.dismissIfFocusLost(raisingOpening, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 11)
      && focusSession.isOpening, "focus loss from an old panel cannot abandon a pending opening")
check(!focusSession.dismissIfFocusLost(pendingOpening, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 99),
      "focus dismissal applies only to a presented opening")
_ = focusSession.present(pendingOpening)
check(!focusSession.dismissIfFocusLost(pendingOpening, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 11),
      "activation by a superseded raise cannot dismiss the new grid")
check(!focusSession.dismissIfFocusLost(pendingOpening, event: .appResigned, isKey: false, applicationHasKeyWindow: false, activatedPid: nil),
      "an ambiguous app resignation waits for a superseded raise's activation")
check(focusSession.dismissIfFocusLost(pendingOpening, event: .workspaceActivated, isKey: false, applicationHasKeyWindow: false, activatedPid: 99),
      "a genuine different-app activation still dismisses during an old raise")
check(!focusSession.completeRaise(raisingOpening), "an old raise completion cannot reopen a dismissed grid")

var pickedSession = OverlaySession()
let pickedRequest = pickedSession.begin()
_ = pickedSession.present(pickedRequest)
check(!pickedSession.dismissIfFocusLost(pickedRequest, event: .panelResignedKey, isKey: false,
                                       applicationHasKeyWindow: false, activatedPid: nil),
      "panel-only key loss is diagnostic and cannot cancel an editor")
_ = pickedSession.beginRaise(targetPid: 11)
check(!pickedSession.dismissIfFocusLost(pickedRequest, event: .workspaceActivated, isKey: false,
                                       applicationHasKeyWindow: false, activatedPid: 11),
      "the current pick's activation cannot take the draft-preserving focus exit")
check(!pickedSession.dismissIfFocusLost(pickedRequest, event: .appResigned, isKey: false,
                                       applicationHasKeyWindow: false, activatedPid: nil),
      "application resignation cannot dismiss the current raise early")
check(pickedSession.completeRaise(pickedRequest), "the current raise retains ownership of its explicit dismissal")

var history = ActivationHistory()
_ = history.record(11)
_ = history.record(22)
check(history.recentPids(among: [11, 22]).first == 22, "jump from another app selects the latest live lane")
check(history.recentPids(among: [11, 22], excluding: 22).first == 11, "jump from a Chrome lane selects the previous lane")
_ = history.record(11)
check(history.recentPids(among: [11, 22], excluding: 11).first == 22, "a second jump flips back")
check(history.recentPids(among: [11], excluding: 11).first == nil, "a sole live source lane is not selected again")
var fallbackHistory = ActivationHistory()
_ = fallbackHistory.record(33)
_ = fallbackHistory.record(22)
_ = fallbackHistory.record(11)
check(fallbackHistory.recentPids(among: [11, 22, 33], excluding: 11) == [22, 33],
      "the jump can try the next recent candidate after a windowless lane")
check(fallbackHistory.recentPids(among: [11, 33], excluding: 11).first == 33,
      "the marker selects the same first candidate that has a window")

let drafts = OverlayEditState()
let rename = OverlayEditState.Request(slotKey: "lane-a")
drafts.begin(rename, label: "saved")
drafts.draftLabel = "unsaved rename"
drafts.beginNewStatus(for: "lane-a")
drafts.newStatusName = "Review"
drafts.newStatusColorIndex = 2
drafts.dismiss(preservingDrafts: true)
check(drafts.editing?.slotKey == "lane-a" && drafts.draftLabel == "unsaved rename"
      && drafts.newStatusName == "Review" && drafts.newStatusColorIndex == 2,
      "focus dismissal preserves rename and status drafts")
drafts.reconcile(liveSlotKeys: [], liveLaneKeys: [])
check(!drafts.isModal, "an empty or permission-denied fleet deactivates invisible modals")
drafts.begin(rename, label: "saved")
drafts.beginNewStatus(for: "lane-a")
check(drafts.draftLabel == "unsaved rename" && drafts.newStatusName == "Review" && drafts.newStatusColorIndex == 2,
      "reopening the same target resumes its suspended draft")
drafts.beginNewStatus(for: "lane-b")
check(drafts.newStatusName.isEmpty && drafts.newStatusColorIndex == 0, "a different lane starts a fresh status draft")
drafts.newStatusName = "discard"
drafts.cancelNewStatus()
drafts.beginNewStatus(for: "lane-b")
check(drafts.newStatusName.isEmpty && drafts.newStatusColorIndex == 0,
      "explicit status cancellation or submission clears the draft")
drafts.dismiss(preservingDrafts: false)
check(!drafts.isModal && drafts.draftLabel.isEmpty && drafts.newStatusName.isEmpty,
      "explicit grid dismissal cancels the drafts")
drafts.begin(rename, label: "saved")
drafts.draftLabel = "rename to keep"
drafts.beginNewStatus(for: "lane-b")
drafts.newStatusName = "status to cancel"
drafts.cancelTopmostModal()
check(drafts.editing?.slotKey == "lane-a" && drafts.draftLabel == "rename to keep"
      && drafts.newStatusForKey == nil && drafts.newStatusName.isEmpty,
      "Esc closes New Status without discarding the underlying rename")
drafts.cancelTopmostModal()
check(!drafts.isModal && drafts.draftLabel.isEmpty, "a second Esc cancels the remaining rename")

check(Subprocess.run("/usr/bin/printf", ["hello"]) == "hello", "stdout captured")
check(Subprocess.run("/usr/bin/false", []) == nil, "nonzero exit is rejected")
check(Subprocess.run("/does-not-exist/flotilla-check", []) == nil, "launch failure is rejected")
check(Subprocess.run(executable, ["--large-output"]) == String(repeating: "x", count: 262_144), "output larger than a pipe buffer drains")
for fixture in ["--closed-stdout", "--ignore-term", "--inherited-stdout"] {
    let pidPath = executable + fixture + ".pid"
    let started = DispatchTime.now().uptimeNanoseconds
    let output = Subprocess.run(executable, [fixture, pidPath], timeout: 0.15)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
    check(output == nil && elapsed < 1, "\(fixture) respects the deadline (\(String(format: "%.3f", elapsed))s)")
    let childPid = (try? String(contentsOfFile: pidPath)).flatMap(pid_t.init)
    if fixture == "--inherited-stdout" {
        // The inherited writer belongs to the fixture, not the subprocess runner.
        if let childPid { kill(childPid, SIGKILL) }
    } else {
        check(childPid.map { kill($0, 0) == -1 && errno == ESRCH } == true,
              "\(fixture) child has exited and been reaped")
        if let childPid, kill(childPid, 0) == 0 { kill(childPid, SIGKILL) }
    }
}
let cancelledStart = DispatchTime.now().uptimeNanoseconds
let cancelledPidPath = executable + "-cancelled.pid"
let cancelled = Task.detached {
    Subprocess.run(executable, ["--ignore-term", cancelledPidPath], timeout: 5)
}
for _ in 0..<50 {
    if FileManager.default.fileExists(atPath: cancelledPidPath) { break }
    try await Task.sleep(for: .milliseconds(10))
}
cancelled.cancel()
let cancelledOutput = await cancelled.value
let cancelledElapsed = Double(DispatchTime.now().uptimeNanoseconds - cancelledStart) / 1_000_000_000
check(cancelledOutput == nil && cancelledElapsed < 1, "cancelled attribution stops the subprocess promptly")
let cancelledPid = (try? String(contentsOfFile: cancelledPidPath)).flatMap(pid_t.init)
check(cancelledPid.map { kill($0, 0) == -1 && errno == ESRCH } == true,
      "cancelled subprocess child has exited and been reaped")
if let cancelledPid, kill(cancelledPid, 0) == 0 { kill(cancelledPid, SIGKILL) }

func lane(_ surface: String, port: Int?) -> LaneInfo {
    LaneInfo(surface: surface, workspace: "checks", ports: port.map { [$0] } ?? [],
             connectedPort: port, lastConnectedPort: port)
}
var attribution = LaneAttributionCache()
attribution.update(LaneAttributionSnapshot(lanes: [11: lane("alpha", port: 3100), 22: lane("beta", port: 3200)],
                                           queriedPids: [11, 22]), livePids: [11, 22])
attribution.update(nil, livePids: [11, 22])
check(attribution.lanes[11]?.surface == "alpha" && attribution.lanes[22]?.primaryPort == 3200,
      "unavailable attribution keeps known names and ports")
attribution.update(LaneAttributionSnapshot(lanes: [11: lane("renamed", port: nil)], queriedPids: [11]), livePids: [11, 22])
check(attribution.lanes[11]?.surface == "renamed" && attribution.lanes[11]?.primaryPort == nil
      && attribution.lanes[22]?.surface == "beta", "a partial query preserves browsers it did not examine")
attribution.update(LaneAttributionSnapshot(lanes: [11: lane("renamed", port: nil)], queriedPids: [11, 22]), livePids: [11, 22])
check(attribution.lanes[22] == nil, "a successful query clears a stale lane for a still-live browser")
attribution.update(LaneAttributionSnapshot(lanes: [22: lane("exited", port: 3200)], queriedPids: [22]), livePids: [11])
check(attribution.lanes[22] == nil && attribution.lanes[11]?.surface == "renamed",
      "closed browsers are pruned even when an old snapshot still includes them")
attribution.update(LaneAttributionSnapshot(lanes: [:], queriedPids: [11]), livePids: [11])
check(attribution.lanes.isEmpty, "a successful empty query clears examined lanes instead of retaining stale ports")
attribution.update(LaneAttributionSnapshot(lanes: [11: lane("chat", port: nil), 22: lane("other chat", port: nil)],
                                           queriedPids: [11, 22]), livePids: [11, 22])
attribution.update(LaneAttributionSnapshot(lanes: [11: lane("", port: 3300)], queriedPids: [11, 22],
                                           unknownLabelPids: [11, 22]), livePids: [11, 22])
check(attribution.lanes[11]?.surface == "chat" && attribution.lanes[11]?.primaryPort == 3300
      && attribution.lanes[22]?.surface == "other chat",
      "a chat whose title couldn't load keeps its known name and takes the fresh ports")

let projects = "/Users/dev/projects/acme"
check(LaneAttribution.deepestRoots(["\(projects)/acme-app", "\(projects)/acme-app/.claude/worktrees/f"])
      == ["\(projects)/acme-app/.claude/worktrees/f"],
      "a worktree nested in its repo outranks the repo root")
check(LaneAttribution.deepestRoots(["/r/acme", "/r/acme/ac-e"]) == ["/r/acme/ac-e"],
      "root depth counts path components, not characters")
let siblings: Set<String> = ["\(projects)/acme-app-ab-old", "\(projects)/acme-app-ab-running"]
check(LaneAttribution.deepestRoots(siblings.union([projects])) == siblings,
      "sibling worktrees tied at the deepest level are both kept")
check(LaneAttribution.deepestRoots([]).isEmpty, "a lane in no worktree has no roots")

let portrait = WindowCaptureEngine.coveringPixelSize(source: CGSize(width: 800, height: 1200),
                                                    target: CGSize(width: 1000, height: 625))
check(portrait.0 == 1000 && portrait.1 == 1500, "portrait captures cover the full tile width")
let wide = WindowCaptureEngine.coveringPixelSize(source: CGSize(width: 2400, height: 1000),
                                                target: CGSize(width: 1000, height: 625))
check(wide.0 == 1500 && wide.1 == 625, "wide captures cover the full tile height")
let matched = WindowCaptureEngine.coveringPixelSize(source: CGSize(width: 1600, height: 1000),
                                                   target: CGSize(width: 1000, height: 625))
check(matched.0 == 1000 && matched.1 == 625, "matching-aspect captures use the tile dimensions")
let missingSize = WindowCaptureEngine.coveringPixelSize(source: .zero, target: CGSize(width: 1000, height: 625))
check(missingSize.0 == 1000 && missingSize.1 == 625, "an unavailable source size uses the target bounds")

check(["com.google.Chrome", "com.google.chrome.for.testing"].allSatisfy { ChromeEnumerator.isFleetBrowser($0) },
      "Chrome and Chrome for Testing are fleet browsers")
check(["net.imput.helium", "company.thebrowser.dia", nil].allSatisfy { !ChromeEnumerator.isFleetBrowser($0) },
      "other browsers are not fleet browsers")

let laneSnapshot = """
{"schema_version": 1,
 "workspaces": [{"id": "ws_a", "name": "onboarding"}, {"id": "ws_b", "name": "billing"}],
 "screens": [{"id": "screen_a", "workspace_id": "ws_a"}, {"id": "screen_b", "workspace_id": "ws_b"}],
 "panes": [{"id": "pane_a", "screen_id": "screen_a"}, {"id": "pane_b", "screen_id": "screen_b"}],
 "tabs": [
   {"id": "tab_term", "pane_id": "pane_a", "name": null, "content_kind": "terminal", "content_id": "term_1"},
   {"id": "tab_named", "pane_id": "pane_b", "name": "web :3400", "content_kind": "terminal", "content_id": "term_2"},
   {"id": "tab_chat", "pane_id": "pane_b", "name": null, "content_kind": "conversation", "agent_session": "s-1",
    "extra": {"conversation": {"agent_session": {"harness": "claude", "session": "s-1"}}}},
   {"id": "tab_chat_named", "pane_id": "pane_a", "name": "D26 lane", "content_kind": "conversation",
    "extra": {"conversation": {"agent_session": {"harness": "codex", "session": "s-2"}}}},
   {"id": "tab_odd", "pane_id": 7, "name": ["not", "a", "string"], "content_kind": "conversation",
    "extra": {"conversation": {"agent_session": {"session": "s-3"}}}}
 ],
 "terminals": [
   {"id": "term_1", "tab_id": "tab_term", "title": "✳ f branch"},
   {"id": "term_2", "tab_id": "tab_named", "title": "npm run dev"},
   {"id": "term_orphan", "tab_id": null, "title": "left running"}
 ]}
"""
let laneSessions = """
{"sessions": [{"sessionId": "s-1", "title": "Update Flotilla"}, {"sessionId": "s-2", "title": "ignored"},
              {"sessionId": "s-9", "title": "headless"}, {"sessionId": "s-4", "title": "  "}]}
"""
let cmuxLanes = CmuxLanes(snapshot: Data(laneSnapshot.utf8), sessions: Data(laneSessions.utf8))
check(cmuxLanes?.terminals["term_1"] == .init(id: "tab_term", label: "✳ f branch", workspace: "onboarding"),
      "a terminal lane is its tab, titled by the terminal, in its workspace")
check(cmuxLanes?.terminals["term_2"]?.label == "web :3400", "a named terminal tab keeps its name over the title")
check(cmuxLanes?.terminals["term_orphan"] == .init(id: "term_orphan", label: "left running", workspace: nil),
      "a terminal with no tab is still a lane")
check(cmuxLanes?.chats["s-1"] == .init(id: "tab_chat", label: "Update Flotilla", workspace: "billing", labelNeedsSessionTitle: true),
      "a chat lane takes its session title when the tab has no name")
check(cmuxLanes?.chats["s-2"]?.label == "D26 lane", "a named chat tab keeps its name over the session title")
check(cmuxLanes?.chats["s-3"] == .init(id: "tab_odd", label: nil, workspace: nil, labelNeedsSessionTitle: true),
      "a tab with mistyped fields costs its label, not the lane")
check(cmuxLanes?.chats["s-9"] == .init(id: "session:s-9", label: "headless", workspace: nil, labelNeedsSessionTitle: true),
      "a session with no tab is a lane named by its title")
check(cmuxLanes?.chats["s-4"] == nil, "a blank session title is not a name")
let untitledLanes = CmuxLanes(snapshot: Data(laneSnapshot.utf8), sessions: nil)
check(untitledLanes?.chats["s-1"]?.label == nil && untitledLanes?.sessionTitlesLoaded == false
      && cmuxLanes?.sessionTitlesLoaded == true, "chat lanes survive a failed session listing, unlabeled")
check(CmuxLanes(snapshot: Data("cmux: unknown resource scope".utf8), sessions: nil) == nil,
      "output that isn't a snapshot is no lanes at all")

if let cmuxLanes {
    check(cmuxLanes.lane(environment: ["CMUX_TUI_TERMINAL_ID": "term_1", "CMUX_AGENT_SESSION": "s-1"])?.id == "tab_chat",
          "the chat variable outranks an inherited terminal id")
    check(cmuxLanes.lane(environment: ["CMUX_TUI_TERMINAL_ID": "term_gone"]) == .init(id: "term_gone", label: nil, workspace: nil),
          "an unknown terminal id still groups its processes, unlabeled")
    check(cmuxLanes.lane(environment: ["CMUX_TAG": "cmux-next"]) == nil, "no lane variable, no lane")

    // 1 launchd; 50 cmux-tui daemon → 100 terminal host → 101 login (unreadable) → 102 zsh → 103 claude
    // → 104 mcp → 105 Chrome; 200 acpmux host → 201 chat claude → 202 Chrome; 300 a reparented Chrome;
    // 400 an acpmux started from a terminal, so it carries that terminal's id → 401 chat claude → 402 node.
    // 103 claude → 600 a chat agent started inside that terminal, carrying both variables → 601 its Chrome.
    let parents: [pid_t: pid_t] = [50: 1, 100: 50, 101: 100, 102: 101, 103: 102, 104: 103, 105: 104,
                                   200: 1, 201: 200, 202: 201, 300: 1, 400: 102, 401: 400, 402: 401, 500: 1,
                                   600: 103, 601: 600]
    let environments: [pid_t: [String: String]] = [
        102: ["CMUX_TUI_TERMINAL_ID": "term_1"], 103: ["CMUX_TUI_TERMINAL_ID": "term_1"],
        201: ["CMUX_AGENT_SESSION": "s-1"], 300: ["CMUX_AGENT_SESSION": "s-2"],
        400: ["CMUX_TUI_TERMINAL_ID": "term_1"], 401: ["CMUX_AGENT_SESSION": "s-9"],
        600: ["CMUX_TUI_TERMINAL_ID": "term_1", "CMUX_AGENT_SESSION": "s-2"],
        601: ["CMUX_TUI_TERMINAL_ID": "term_1", "CMUX_AGENT_SESSION": "s-2"],
    ]
    var reads: [pid_t] = []
    var resolver = LaneResolver(lanes: TerminalLanes(cmux: cmuxLanes, rex: nil), parent: { parents[$0] },
                                isHost: { [50, 100, 200, 400].contains($0) }) {
        reads.append($0)
        return environments[$0] ?? [:]
    }
    check(resolver.lane(of: 105)?.label == "✳ f branch", "a terminal agent's Chrome resolves to its terminal tab")
    check(reads == [105, 104, 103], "the climb stops at the nearest process naming a lane")
    check(resolver.lane(of: 104)?.id == "tab_term" && resolver.lane(of: 105)?.id == "tab_term" && reads.count == 3,
          "resolved pids are memoized")
    check(resolver.lane(of: 601)?.id == "tab_chat_named" && resolver.lane(of: 103)?.id == "tab_term",
          "a chat started inside a terminal owns its own subtree, not the terminal's")
    check(resolver.lane(of: 202)?.id == "tab_chat", "a chat agent's Chrome resolves to its chat tab")
    check(resolver.lane(of: 300)?.id == "tab_chat_named", "a reparented Chrome resolves from its own environment")
    check(resolver.lane(of: 402)?.id == "session:s-9", "a host's inherited terminal id never claims the agents it hosts")
    check(resolver.lane(of: 500) == nil && resolver.lane(of: 50) == nil, "processes outside cmux, and cmux itself, have no lane")
}

// Shaped like `RexLanes.script`'s answer.
let rexAnswer = """
{"sessions": 3, "blocks": [
  {"block_id": "block:a", "label": "shell", "flavor": "com.superlogical.terminal.shell", "title": "Avatar migration",
   "window_id": "window:0000000a-0000-7000-8000-0000000a0a0a", "window": "Window 000a0a0a", "session": "side-project"},
  {"block_id": "block:b", "label": "shell", "flavor": "com.superlogical.terminal.shell", "title": "Support thread",
   "window_id": "window:0000000a-0000-7000-8000-00000000b0b0", "window": "onboarding", "session": "acme"},
  {"block_id": "block:c", "label": "web :3400", "flavor": "com.superlogical.terminal.shell", "title": "npm run dev",
   "window_id": "window:0000000a-0000-7000-8000-00000000b0b0", "window": "onboarding", "session": "acme"},
  {"block_id": "block:d", "label": "shell", "flavor": "com.superlogical.terminal.shell", "title": "",
   "window_id": "window:0000000a-0000-7000-8000-00000000c0c0", "window": "Window 0000c0c0", "session": " "},
  {"label": "no id"}
]}
"""
let rexLanes = RexLanes(json: Data(rexAnswer.utf8))
check(rexLanes?.blocks["block:a"] == .init(id: "block:a", label: "Avatar migration", workspace: "side-project"),
      "a Rex pane with default names is titled by its program, in its session")
check(rexLanes?.blocks["block:b"]?.label == "onboarding", "a renamed Rex tab outranks the pane's title")
check(rexLanes?.blocks["block:c"]?.label == "web :3400", "a renamed Rex pane outranks its tab and title")
check(rexLanes?.blocks["block:d"] == .init(id: "block:d", label: nil, workspace: nil),
      "a Rex pane with nothing but defaults is a lane without a name")
check(rexLanes?.blocks.count == 4, "a Rex block without an id is skipped")
check(RexLanes(json: Data(#"{"sessions": 0, "blocks": {}}"#.utf8))?.blocks.isEmpty == true,
      "a Rex server with no panes is an answer: Lua encodes the empty list as an object")
check(RexLanes(json: Data("Error: no Rex server is running".utf8)) == nil && RexLanes(json: Data("{}".utf8)) == nil,
      "output that isn't the script's answer is no Rex lanes at all")

if let cmuxLanes, let rexLanes {
    let both = TerminalLanes(cmux: cmuxLanes, rex: rexLanes)
    check(both.lane(environment: ["REX_BLOCK": "block:a"])?.label == "Avatar migration",
          "REX_BLOCK names a Rex lane beside cmux")
    check(both.lane(environment: ["REX_BLOCK": "block:a", "CMUX_TUI_TERMINAL_ID": "term_1"])?.id == "tab_term",
          "a cmux variable outranks an inherited REX_BLOCK")
    check(both.lane(environment: ["REX_BLOCK": "block:gone"]) == .init(id: "block:gone", label: nil, workspace: nil),
          "an unknown Rex pane still groups its processes, unlabeled")
    check(both.lane(environment: ["CMUX_AGENT_SESSION": "s-1"])?.labelUnknown == false,
          "a titled chat's label is known")
    check(TerminalLanes(cmux: untitledLanes, rex: rexLanes).lane(environment: ["CMUX_AGENT_SESSION": "s-1"])?.labelUnknown == true,
          "an untitled chat's label is unknown while session titles are missing")

    let rexOnly = TerminalLanes(cmux: nil, rex: rexLanes)
    let cmuxDown = rexOnly.lane(environment: ["CMUX_TUI_TERMINAL_ID": "term_1"])
    check(cmuxDown?.id == "term_1" && cmuxDown?.label == nil && cmuxDown?.labelUnknown == true,
          "a cmux lane keeps its identity, and its old name, while cmux isn't answering")
    let rexDown = TerminalLanes(cmux: cmuxLanes, rex: nil).lane(environment: ["REX_BLOCK": "block:a"])
    check(rexDown?.id == "block:a" && rexDown?.label == nil && rexDown?.labelUnknown == true,
          "a Rex lane keeps its identity, and its old name, while Rex isn't answering")
    check(rexOnly.lane(environment: ["REX_BLOCK": "block:a"])?.labelUnknown == false, "a listed Rex pane's label is known")

    // 1 launchd; 700 rex server → 701 login (unreadable) → 702 zsh → 703 claude → 704 mcp → 705 Chrome;
    // 706 a second login whose shell hasn't started. The server is given a lane variable here only
    // to prove the walk never reads past it.
    let rexParents: [pid_t: pid_t] = [700: 1, 701: 700, 702: 701, 703: 702, 704: 703, 705: 704, 706: 700]
    let rexEnvironments: [pid_t: [String: String]] = [
        700: ["REX_BLOCK": "block:c"], 702: ["REX_BLOCK": "block:b"], 703: ["REX_BLOCK": "block:b"],
    ]
    var rexResolver = LaneResolver(lanes: both, parent: { rexParents[$0] }, isHost: { $0 == 700 }) {
        rexEnvironments[$0] ?? [:]
    }
    check(rexResolver.lane(of: 705)?.label == "onboarding", "a Rex agent's Chrome resolves to its pane")
    check(rexResolver.lane(of: 700) == nil && rexResolver.lane(of: 706) == nil,
          "the Rex server, and a pane it hasn't started a shell in, have no lane")
}

let unknownSnapshot = LaneAttributionSnapshot(lanes: [:], queriedPids: [41], unknownLabelPids: [41])
var rexCache = LaneAttributionCache()
rexCache.update(LaneAttributionSnapshot(lanes: [41: lane("Avatar migration", port: nil)], queriedPids: [41]), livePids: [41])
rexCache.update(unknownSnapshot, livePids: [41])
check(rexCache.lanes[41]?.surface == "Avatar migration", "a lane whose terminal stopped answering keeps its name")

let labelWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                               title: "localhost:3200", frame: .zero, isMinimized: false, slotIndex: 0)
let liveLane = lane("Update Flotilla", port: nil)
let agentEntry = RegistryEntry(worktree: nil, ticket: nil, label: "agent browser", pid: 1, agent: true)
let humanEntry = RegistryEntry(worktree: nil, ticket: "APP-99", label: "APP-99 · dashboard", pid: 1)
check(LabelResolver.resolve(window: labelWindow, entry: agentEntry, lane: liveLane) == "Update Flotilla",
      "a live lane outranks the label an agent wrote at launch")
check(LabelResolver.resolve(window: labelWindow, entry: agentEntry, lane: nil) == "agent browser",
      "an agent entry still labels a browser no lane claims")
check(LabelResolver.resolve(window: labelWindow, entry: humanEntry, lane: liveLane) == "APP-99 · dashboard",
      "a hand-written registry label still outranks the lane")
let suffixedWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                  title: "Pricing — Acme - Google Chrome for Testing", browserName: "Google Chrome for Testing",
                                  frame: .zero, isMinimized: false, slotIndex: 0)
let profileWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                 title: "Inbox (14) - Mail - Google Chrome - Work", browserName: "Google Chrome",
                                 frame: .zero, isMinimized: false, slotIndex: 0)
let personalProfileWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                         title: "Inbox (14) - Mail - Google Chrome - Personal", browserName: "Google Chrome",
                                         frame: .zero, isMinimized: false, slotIndex: 0)
let incognitoWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                   title: "Inbox - Google Chrome (Incognito)", browserName: "Google Chrome",
                                   frame: .zero, isMinimized: false, slotIndex: 0)
let guestWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                               title: "Docs - Google Chrome (Guest)", browserName: "Google Chrome",
                               frame: .zero, isMinimized: false, slotIndex: 0)
let bareIncognitoWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                       title: "Google Chrome (Incognito)", browserName: "Google Chrome",
                                       frame: .zero, isMinimized: false, slotIndex: 0)
let crossChannelWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                      title: "Guide - Google Chrome for Testing - Install - Google Chrome - Work",
                                      browserName: "Google Chrome", frame: .zero, isMinimized: false, slotIndex: 0)
let bareBrowserWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                     title: "Google Chrome", browserName: "Google Chrome",
                                     frame: .zero, isMinimized: false, slotIndex: 0)
let untitledWindow = ChromeWindow(pid: 1, appElement: AXUIElementCreateApplication(1), axWindow: AXUIElementCreateApplication(1),
                                  title: "", browserName: "Google Chrome",
                                  frame: .zero, isMinimized: false, slotIndex: 0)
check(LabelResolver.resolve(window: suffixedWindow, entry: nil, lane: nil) == "Pricing — Acme",
      "LabelResolver strips the Chrome browser suffix when falling back to window title")
check(LabelResolver.resolve(window: profileWindow, entry: nil, lane: nil) == "Inbox (14) - Mail · Work",
      "LabelResolver preserves profile as a header discriminator")
check(LabelResolver.resolve(window: personalProfileWindow, entry: nil, lane: nil) == "Inbox (14) - Mail · Personal",
      "LabelResolver keeps profiles distinct for matching page titles")
check(LabelResolver.resolve(window: incognitoWindow, entry: nil, lane: nil) == "Inbox · Incognito",
      "LabelResolver strips Chrome branding while preserving Incognito mode")
check(LabelResolver.resolve(window: guestWindow, entry: nil, lane: nil) == "Docs · Guest",
      "LabelResolver strips Chrome branding while preserving Guest mode")
check(LabelResolver.resolve(window: bareIncognitoWindow, entry: nil, lane: nil) == "untitled · Incognito",
      "LabelResolver preserves mode on bare Incognito window titles")
check(LabelResolver.resolve(window: crossChannelWindow, entry: nil, lane: nil) == "Guide - Google Chrome for Testing - Install · Work",
      "LabelResolver strips only the owning Chrome channel in fallback headers")
check(LabelResolver.resolve(window: bareBrowserWindow, entry: nil, lane: nil) == "untitled",
      "LabelResolver falls through to untitled when window title is only the browser name")
check(LabelResolver.resolve(window: untitledWindow, entry: nil, lane: nil) == "untitled",
      "LabelResolver falls through to untitled when window title is empty")
let decodedAgent = try? JSONDecoder().decode([RegistryEntry].self, from: Data(#"[{"label": "x", "pid": 4, "agent": true}, {"pid": 5}]"#.utf8))
check(decodedAgent?.first?.agent == true && decodedAgent?.last?.agent == nil, "registry entries decode the agent flag when present")

check(ChromeWindow.parseCardText(title: "Pricing — Acme - Google Chrome", browserName: "Google Chrome", fallbackLabel: "pricing")
      == .init(primary: "Pricing — Acme", secondary: nil, isFallback: false),
      "card text strips the trailing Chrome browser name")
check(ChromeWindow.parseCardText(title: "Pricing — Acme - Google Chrome for Testing", browserName: "Google Chrome for Testing", fallbackLabel: "pricing")
      == .init(primary: "Pricing — Acme", secondary: nil, isFallback: false),
      "card text strips Chrome for Testing before Google Chrome")
check(ChromeWindow.parseCardText(title: "Inbox (14) - Gmail - Google Chrome - Work", browserName: "Google Chrome", fallbackLabel: "mail")
      == .init(primary: "Inbox (14) - Gmail", secondary: "Work", isFallback: false),
      "card text splits multi-profile Chrome titles into page title and profile")
check(ChromeWindow.parseCardText(title: "Google Chrome - Download - Google Chrome", browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Google Chrome - Download", secondary: nil, isFallback: false),
      "card text only strips the trailing browser suffix")
check(ChromeWindow.parseCardText(title: "localhost:3200", browserName: "Google Chrome for Testing", fallbackLabel: "dev")
      == .init(primary: "localhost:3200", secondary: nil, isFallback: false),
      "card text preserves titles without a browser suffix")
check(ChromeWindow.parseCardText(title: "", browserName: "Google Chrome Canary", fallbackLabel: "dev")
      == .init(primary: "Google Chrome Canary", secondary: nil, isFallback: true),
      "empty window title falls back to browser name")
check(ChromeWindow.parseCardText(title: "   ", browserName: "", fallbackLabel: "pricing page copy")
      == .init(primary: "pricing page copy", secondary: nil, isFallback: true),
      "empty title and browser name fall back to the card label")
check(ChromeWindow.parseCardText(title: "Google Chrome", browserName: "Google Chrome", fallbackLabel: "dev")
      == .init(primary: "Google Chrome", secondary: nil, isFallback: true),
      "bare browser title is treated as fallback text")
check(ChromeWindow.parseCardText(title: " - Google Chrome - Work", browserName: "Google Chrome", fallbackLabel: "dev")
      == .init(primary: "Work", secondary: nil, isFallback: true),
      "empty page title with profile falls back to the profile name")
check(ChromeWindow.parseCardText(title: "Guide - Google Chrome for Testing - Install - Google Chrome - Work",
                                 browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Guide - Google Chrome for Testing - Install", secondary: "Work", isFallback: false),
      "card text matches the owning Chrome channel instead of another channel inside the page title")
check(ChromeWindow.parseCardText(title: "Guide - Google Chrome for Testing - Install - Google Chrome - Work",
                                 browserName: "", fallbackLabel: "")
      == .init(primary: "Guide - Google Chrome for Testing - Install", secondary: "Work", isFallback: false),
      "card text with unknown browserName chooses the rightmost channel match")
check(ChromeWindow.parseCardText(title: "Guide - Google Chrome for Testing - Install",
                                 browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Guide - Google Chrome for Testing - Install", secondary: nil, isFallback: false),
      "card text ignores other Chrome channels inside the title when the owner suffix is absent")
check(ChromeWindow.parseCardText(title: "Compare - Google Chrome - Edge - Firefox",
                                 browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Compare - Google Chrome - Edge - Firefox", secondary: nil, isFallback: false),
      "card text keeps original title when a trailing segment after the brand looks ambiguous")
check(ChromeWindow.parseCardText(title: "Page - Google Chrome - Google Chrome for Testing",
                                 browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Page - Google Chrome - Google Chrome for Testing", secondary: nil, isFallback: false),
      "card text does not treat another Chrome brand name as a profile")
check(ChromeWindow.parseCardText(title: "Linear", browserName: "Linear", fallbackLabel: "")
      == .init(primary: "Linear", secondary: nil, isFallback: false),
      "card text keeps a PWA's own app title instead of treating it as a Chrome fallback")
check(ChromeWindow.parseCardText(title: "Inbox - Google Chrome (Incognito)", browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Inbox", secondary: "Incognito", isFallback: false),
      "card text strips browser branding and preserves Incognito mode")
check(ChromeWindow.parseCardText(title: "Pricing — Acme - Google Chrome for Testing (Incognito)",
                                 browserName: "Google Chrome for Testing", fallbackLabel: "")
      == .init(primary: "Pricing — Acme", secondary: "Incognito", isFallback: false),
      "card text strips Chrome for Testing branding and preserves Incognito mode")
check(ChromeWindow.parseCardText(title: "Docs - Google Chrome (Guest)", browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Docs", secondary: "Guest", isFallback: false),
      "card text strips browser branding and preserves Guest mode")
check(ChromeWindow.parseCardText(title: "Google Chrome (Incognito)", browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Google Chrome", secondary: "Incognito", isFallback: true),
      "bare Incognito browser title is treated as fallback with mode preserved")
check(ChromeWindow.parseCardText(title: " - Google Chrome (Guest)", browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Google Chrome", secondary: "Guest", isFallback: true),
      "empty page title with Guest mode falls back to browser name with mode preserved")
check(ChromeWindow.parseCardText(title: "Google Chrome (Incognito) - Tips - Google Chrome",
                                 browserName: "Google Chrome", fallbackLabel: "")
      == .init(primary: "Google Chrome (Incognito) - Tips", secondary: nil, isFallback: false),
      "card text strips only the terminal browser suffix when Incognito appears in the page title")

func procargs(_ argv: [String], env: [String]) -> ArraySlice<UInt8> {
    var argc = Int32(argv.count)
    var bytes = withUnsafeBytes(of: &argc) { Array($0) }
    bytes += Array("/bin/exec-path".utf8) + [0, 0, 0]
    for arg in argv { bytes += Array(arg.utf8) + [0] }
    for entry in env { bytes += Array(entry.utf8) + [0] }
    bytes += [0, 0x41, 0x3D, 0x42, 0]
    return bytes[...]
}
let parsedEnvironment = ProcessEnvironment.parse(
    procargs(["claude", "CMUX_AGENT_SESSION=from-argv"], env: ["PATH=/bin", "CMUX_AGENT_SESSION=s-1", "CMUX_TUI_TERMINAL_IDX=no"]),
    names: ["CMUX_AGENT_SESSION", "CMUX_TUI_TERMINAL_ID"]
)
check(parsedEnvironment == ["CMUX_AGENT_SESSION": "s-1"],
      "procargs parsing reads the environment, not argv, and matches whole names")
check(ProcessEnvironment.parse([1, 0][...], names: ["X"]).isEmpty, "a truncated procargs buffer reads as empty")
check(ProcessEnvironment().values(of: ["PATH"], pid: getpid())["PATH"] != nil, "the live environment reader reads this process")

#if DEBUG
check(SlotStore.debugSelfCheck(), "SlotStore self-checks")
#else
#error("Build these checks with -D DEBUG so SlotStore self-checks are included")
#endif
exit(failures == 0 ? 0 : 1)
