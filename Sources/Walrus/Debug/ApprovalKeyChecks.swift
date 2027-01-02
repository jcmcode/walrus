import AppKit
import SwiftUI
import WalrusCore

/// Real keys against a real approval (part of `WALRUS_SNAPSHOT_ONLY=Composer`): one ⏎ answers a card
/// in view, a card scrolled out of view is shown first, and neither a held key nor a quick second
/// press answers the next request. Prints `approval keys: ok`.
@MainActor
enum ApprovalKeyChecks {
  /// Asks for as many approvals at once as the prompt says, then ends the turn. No agent is involved.
  private static let script = #"""
    import sys, json
    def send(o):
        sys.stdout.write(json.dumps(dict(o, jsonrpc="2.0")) + "\n"); sys.stdout.flush()
    turn = None; waiting = 0
    for line in sys.stdin:
        m = json.loads(line); meth = m.get("method")
        if meth == "initialize": send({"id": m["id"], "result": {"protocolVersion": 1, "agentCapabilities": {}}})
        elif meth == "session/new": send({"id": m["id"], "result": {"sessionId": "s"}})
        elif meth == "session/prompt":
            turn = m["id"]; waiting = int(m["params"]["prompt"][-1]["text"].split()[-1])  # a text record of the chat may come first
            for i in range(waiting):
                send({"id": "p%d" % i, "method": "session/request_permission", "params": {"sessionId": "s",
                    "toolCall": {"toolCallId": "t%d" % i, "title": "Run step %d" % i, "kind": "execute"},
                    "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
                                {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
        elif meth is None and str(m.get("id", "")).startswith("p"):
            waiting -= 1
            if waiting == 0: send({"id": turn, "result": {"stopReason": "end_turn"}})
        elif "id" in m: send({"id": m["id"], "result": {}})
    """#

  /// A count of zero keeps the turn open, including through Stop, for the composer race check.
  static func fixture(in directory: URL) throws -> AgentSpec {
    let agent = directory.appendingPathComponent("agent.py")
    try Data(script.utf8).write(to: agent)
    return AgentSpec(id: "check", name: "Check", command: ["/usr/bin/python3", agent.path])
  }

  static func run(_ r: Snapshots.Renderer) {
    let failures = CheckFailures(), expect = failures.expect
    defer { failures.report("approval keys") }
    let scratch = Snapshots.tempDirectory("approval-check")
    let spec: AgentSpec
    do { spec = try fixture(in: scratch) } catch { return expect(false, "\(error)") }
    let model = Snapshots.scratchModel(in: scratch)
    let project = Project(name: "Approval checks", path: scratch.path)
    let thread = ThreadInfo(projectID: project.id, agent: "check", title: "approvals", cwd: scratch.path)
    model.stage([project], [thread])
    let s = model.session(for: thread, cachedItems: (0..<40).map {
      ChatItem(id: "old-\($0)", kind: $0 % 2 == 0 ? .user : .assistant, text: "Message \($0).\n\nA second paragraph.")
    })
    model.config.agents = [spec]
    s.updateSpec(spec)
    defer {
      s.terminateNow()
      Snapshots.spin(0.2)
      model.store.flush()
    }

    let pane = VStack(spacing: 0) {
      TranscriptView(session: s)
      ComposerView(session: s)
    }.background(Theme.bg)
    let (window, host) = Snapshots.mount(pane, model, size: CGSize(width: 700, height: 520))
    defer { window.discard() }
    Snapshots.spin(0.4)
    guard let editor = host.firstDescendant(of: ComposerNSTextView.self),
      let scrolling = TranscriptCommands.shared.controller(for: thread.id, in: window)?.scrollState
    else { return expect(false, "no composer or transcript") }

    func press(_ characters: String, _ code: UInt16, repeating: Bool = false) {
      guard let key = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: characters,
        charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code)
      else { return expect(false, "no key event") }
      editor.keyDown(with: key)
    }
    func enter(repeating: Bool = false) { press("\r", 36, repeating: repeating) }
    /// Starts a turn that asks for `count` approvals; the id of the first.
    func ask(_ count: Int) -> String? {
      s.send("\(count)")
      expect(Snapshots.wait(upTo: 10, step: 0.02) { s.permission != nil }, "the agent asked nothing")
      return s.permission?.id
    }
    /// Until the card has been up long enough to answer.
    func seen() { Snapshots.spin(ApprovalGate.minimumView + 0.2) }
    func scrollUp() {
      scrolling.reveal(row: "old-4", page: 0, estimate: 0.2, fraction: 0, margin: 0)
      expect(Snapshots.wait(upTo: 4, step: 0.05) { !scrolling.following }, "the transcript didn't scroll up")
      Snapshots.spin(0.6)
    }
    func ended(_ what: String) {
      expect(Snapshots.wait(upTo: 5, step: 0.02) { s.permission == nil && !s.isBusy }, what)
    }

    // The usual case: the card is in view, and one press answers it.
    _ = ask(1)
    seen()
    enter()
    ended("one ⏎ didn't allow the request in view")

    // Three at once. A held key answers none, and a quick second press not the next one.
    let first = ask(3)
    seen()
    enter(repeating: true)
    expect(s.permission?.id == first, "a held ⏎ answered a request")
    enter()
    let second = s.permission?.id
    expect(second != nil && second != first, "⏎ didn't move on to the second request")
    enter()
    Snapshots.spin(0.05)
    enter()
    expect(s.permission?.id == second, "a double press answered the request behind")
    seen()
    enter()
    let third = s.permission?.id
    expect(third != nil && third != second, "⏎ didn't answer the second request once it was seen")
    seen()
    press("\u{1B}", 53)
    ended("⎋ didn't reject the last request")

    // "Approve all" answers every one waiting, and the next turn's without showing them.
    _ = ask(3)
    s.setApprovesAll(true)
    ended("approve all left a request waiting")
    s.setApprovesAll(false)

    // Reading further up: the request is out of sight.
    scrollUp()
    let hidden = ask(1)
    seen()
    expect(!scrolling.following, "the request moved the reader")
    let shot = r.dir.appendingPathComponent("approval-scrolled-up.png")
    if (try? host.writePNG(to: shot)) == true { print("snapshot \(shot.path)") }
    press("\u{1B}", 53)
    expect(s.permission?.id == hidden && scrolling.following, "⎋ answered a request out of sight, or didn't show it")
    enter()
    expect(s.permission?.id == hidden, "⏎ answered before the request could be read")
    seen()
    enter()
    ended("⏎ didn't allow the request once it was shown")

    // The pill brings the request back like the key does, with the same moment to read it.
    scrollUp()
    let pill = ask(1)
    seen()
    scrolling.jumpToLatest()
    enter()
    expect(s.permission?.id == pill, "⏎ answered right after the pill was clicked")
    seen()
    enter()
    ended("⏎ didn't allow the request the pill showed")

    window.discard()
    zoomChecks(model, s, expect: expect, ask: ask)
  }

  /// A chat behind a zoomed pane keeps its place in the window. Its message box must not keep the
  /// keyboard there.
  private static func zoomChecks(
    _ model: AppModel, _ s: ThreadSession, expect: (Bool, String) -> Void, ask: (Int) -> String?
  ) {
    let thread = s.thread
    let other = ThreadInfo(projectID: thread.projectID, agent: "check", title: "other", cwd: thread.cwd)
    model.threads.append(other)
    _ = model.session(for: other, cachedItems: [])
    guard model.placeThread(other.id, beside: thread.id, edge: .trailing), let root = model.workspace.root else {
      return expect(false, "no split to zoom in")
    }
    let (window, host) = Snapshots.mount(WorkspaceView(root: root), model, size: CGSize(width: 1100, height: 600))
    defer { window.discard() }
    Snapshots.spin(0.6)
    guard let transcript = TranscriptCommands.shared.controller(for: thread.id, in: window)?.scrollState,
      let mine = host.descendants(of: ComposerNSTextView.self).min(by: {
        $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
      })
    else { return expect(false, "no split composer") }
    func enter() {
      if let key = Snapshots.keyDown(code: 36, in: window) { mine.keyDown(with: key) }
    }
    window.makeFirstResponder(mine)
    Snapshots.spin(0.3)
    expect(mine.isEditable && window.firstResponder === mine, "the split chat's message box doesn't take the keyboard")
    let id = ask(1)
    Snapshots.spin(ApprovalGate.minimumView + 0.3)
    expect(s.permission.map { transcript.approvalGate($0) } == .answer, "the split chat's request isn't in view")
    if var replacement = s.permission {
      replacement.tool = ToolInfo(id: "new", title: "Different step", kind: "execute")
      expect(transcript.approvalGate(replacement) != .answer && !transcript.approvalTakesClicks(replacement),
        "a replacement request reused an older card's time on screen")
    }
    model.toggleZoom(other.id)
    Snapshots.spin(0.4)
    expect(window.firstResponder !== mine, "a chat behind a zoomed pane kept the keyboard")
    enter()
    Snapshots.spin(0.1)
    expect(s.permission?.id == id, "⏎ answered a request behind a zoomed pane")
    model.toggleZoom(other.id)
    Snapshots.spin(0.5)
    // Unzooming keeps the other pane active. Its Return still must not answer this one.
    expect(model.selection == other.id && !mine.canReceiveInput, "unzoom activated the wrong composer")
    enter()
    expect(s.permission?.id == id, "an inactive split composer answered an approval after unzoom")
    model.focusPane(thread.id)
    expect(Snapshots.wait(upTo: 2, step: 0.02) {
      model.selection == thread.id && window.firstResponder === mine && mine.canReceiveInput
    }, "returning to the visible chat didn't restore keyboard focus")
    enter()
    expect(Snapshots.wait(upTo: 5, step: 0.02) { s.permission == nil }, "⏎ stayed dead once the chat was back")
  }
}
