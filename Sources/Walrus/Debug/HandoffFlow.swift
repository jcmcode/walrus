import Foundation
import WalrusCore

/// Opt-in app integration check. Both ACP peers are fixtures unless WALRUS_HANDOFF_SUMMARIZER
/// or WALRUS_HANDOFF_RECIPIENT names a configured provider. A live receiver reads a
/// unique marker from the chosen checkout. The fixture echoes its cwd and first prompt.
@MainActor enum HandoffFlow {
  static func run(_ model: AppModel) throws {
    func require(_ ok: Bool, _ failure: @autoclosure () -> String) throws {
      if !ok { throw HandoffSummary.Failure(failure()) }
    }
    let root = model.store.stateURL.deletingLastPathComponent()
    guard Snapshots.isIsolatedRun, let python = Shell.which("python3") else {
      throw HandoffSummary.Failure("HandoffFlow needs an isolated store and python3.")
    }
    let command = [python, "-I", "-c", Self.fixtureAgent]
    let receiver = AgentSpec(id: "fixture-destination", name: "Receiver", command: command)
    let writer = AgentSpec(id: "fixture-summary", name: "Writer", command: command)
    model.config.agents += [receiver, writer]
    model.config.browserEnabled = false
    model.config.subagentsEnabled = false
    model.config.worktreeRoot = root.appendingPathComponent("worktrees").path
    let repo = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    func git(_ args: [String]) throws { try Snapshots.git(repo.path, args) }
    try git(["init", "-q", "-b", "current-branch"])
    let marker = repo.appendingPathComponent("handoff-check.txt")
    let committedMarker = UUID().uuidString
    let dirtyMarker = UUID().uuidString
    try committedMarker.write(to: marker, atomically: true, encoding: .utf8)
    try git(["add", "handoff-check.txt"])
    try git(["commit", "--allow-empty", "-qm", "Initial"])
    try dirtyMarker.write(to: marker, atomically: true, encoding: .utf8)
    let pending = "Pending.swift"
    try "// pending edit".write(to: repo.appendingPathComponent(pending), atomically: true, encoding: .utf8)
    let project = Project(name: "Fixture", path: repo.path)
    let source = ThreadInfo(projectID: project.id, agent: writer.id, title: "Rounding", cwd: repo.path,
      branch: "obsolete-branch")
    let items = [ChatItem(kind: .user, text: "Verify the rounding fix in Ledger.swift.")]
    model.projects = [project]
    model.threads = [source]
    model.store.saveTranscript(source.id, items)
    model.store.flush()

    // A custom provider can be the sole known read-only agent in the host's catalog.
    model.previewInstalledAgents([writer.id, receiver.id])
    model.statusOffers = [
      AgentOffer(id: writer.id, name: writer.name, modes: [SessionChoice(id: "agent", name: "Agent")]),
      AgentOffer(id: receiver.id, name: receiver.name, modes: [SessionChoice(id: "plan", name: "Plan")]),
    ]
    model.openHandoff(source)
    try require(model.handoffDraft?.summarizer == receiver.id, "The default summarizer ignored the available read-only provider.")
    model.dismissHandoff()
    model.previewInstalledAgents(nil)
    model.statusOffers = nil

    let savedItems = model.store.loadTranscript(source.id)
    func wait(_ description: String, until condition: () -> Bool) throws {
      try require(Snapshots.wait(upTo: 195, step: 0.05, until: condition), "Timed out waiting for \(description).")
    }
    let liveSummarizer = ProcessInfo.processInfo.environment["WALRUS_HANDOFF_SUMMARIZER"]
    let liveRecipient = ProcessInfo.processInfo.environment["WALRUS_HANDOFF_RECIPIENT"]
    let recipientID = liveRecipient ?? receiver.id
    var destinations = [(fresh: false, carry: false), (fresh: true, carry: false)]
    if liveSummarizer == nil, liveRecipient == nil { destinations.append((fresh: true, carry: true)) }
    // A warm thread may have a newer turn than the disk cache.
    let liveItems = savedItems + [ChatItem(kind: .user, text: "Also check DecimalTests.swift.")]
    for (fresh, carry) in destinations {
      let live = fresh ? model.session(for: source, cachedItems: liveItems) : nil
      model.openHandoff(source)
      guard let draft = model.handoffDraft else { throw HandoffSummary.Failure("Missing draft.") }
      draft.recipient = recipientID
      draft.summarizer = liveSummarizer ?? writer.id
      model.summarizeHandoff(draft)
      try wait("the brief") { draft.phase != .summarizing }
      try require(
        draft.phase == .review && draft.brief.contains("Ledger.swift") && (!fresh || draft.brief.contains("DecimalTests.swift")),
        draft.error ?? "The brief lost the source file reference.")
      draft.brief += "\nCheck the negative case too."
      if liveRecipient != nil {
        draft.brief += "\nFor this verification turn only, read handoff-check.txt in your current directory and reply with just its contents."
      }
      draft.newWorktree = fresh
      draft.includeChanges = carry
      let oldIDs = Set(model.threads.map(\.id))
      model.statusUpdatePending = true
      model.launchHandoff(draft)
      model.statusUpdatePending = false
      try require(draft.phase == .review && draft.error != nil && !model.preparingSessions, "A new handoff started during an update.")
      model.launchHandoff(draft)
      try require(model.preparingSessions && model.preparingThreadWorkspaces == 1, "Termination could interrupt checkout creation.")
      model.launchHandoff(draft)
      try wait("recipient launch") { model.handoffDraft == nil || draft.error != nil }
      let new = model.threads.filter { !oldIDs.contains($0.id) }
      guard new.count == 1, let thread = new.first, let session = model.existingSession(thread.id),
        !model.preparingSessions, thread.isWorktree == fresh, (thread.cwd == source.cwd) != fresh, thread.agent == recipientID
      else { throw HandoffSummary.Failure(draft.error ?? "Unexpected destination.") }
      let hasPendingFile = FileManager.default.fileExists(atPath: (thread.cwd as NSString).appendingPathComponent(pending))
      try require(hasPendingFile == (!fresh || carry), "Destination has unexpected uncommitted files.")
      try wait("the recipient reply") { !session.isBusy }
      try require(session.items.first { $0.kind == .user }?.text == draft.brief,
        "The edited brief was not the receiving thread’s first message.")
      let reply = session.latestAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines)
      if liveRecipient != nil {
        let expected = fresh && !carry ? committedMarker : dirtyMarker
        try require(reply.contains(expected), session.lastError ?? "The live recipient did not return the checkout marker.")
      } else {
        let lines = reply.split(separator: "\n", maxSplits: 1).map(String.init)
        try require(
          lines.count == 2 && Git.canonicalPath(lines[0]) == Git.canonicalPath(thread.cwd) && lines[1] == draft.brief,
          session.lastError ?? "The receiver reported a different cwd or first prompt.")
      }
      try require(
        model.existingSession(source.id) === live && live?.items == (fresh ? liveItems : nil)
          && model.store.loadTranscript(source.id) == savedItems, "The source session or transcript changed.")
      // An error after acceptance must not offer the same brief in the composer again.
      session.status = .error
      model.finishHandoff(to: thread, brief: draft.brief)
      try require(model.drafts[thread.id] == nil, "Duplicated an accepted brief.")
      session.terminateNow()
      print("PASS edited handoff delivered once in \(fresh ? "fresh worktree" : "source folder"), carry=\(carry)")
    }
    // An empty host mirror may be waiting for its first update while the disk cache already has the chat.
    let cached = ThreadInfo(projectID: project.id, agent: writer.id, title: "Cached chat", cwd: repo.path)
    model.threads.append(cached)
    model.store.saveTranscript(cached.id, savedItems)
    model.store.flush()
    let mirror = model.session(for: cached, cachedItems: [])
    model.openHandoff(cached)
    guard let cachedDraft = model.handoffDraft else { throw HandoffSummary.Failure("Missing cached draft.") }
    cachedDraft.summarizer = writer.id
    model.summarizeHandoff(cachedDraft)
    try wait("the cached brief") { cachedDraft.phase != .summarizing }
    try require(cachedDraft.phase == .review && cachedDraft.brief.contains("Ledger.swift") && mirror.items.isEmpty,
      cachedDraft.error ?? "The empty mirror hid its saved transcript.")
    model.dismissHandoff()
    print("PASS an empty source mirror uses its saved transcript")

    // The host may reject a send before mirroring the recipient's first user row.
    let rejected = model.createThread(in: project, agent: recipientID)
    let session = model.session(for: rejected, cachedItems: [])
    session.status = .error
    model.finishHandoff(to: rejected, brief: "Keep my edits")
    try require(model.drafts[rejected.id] == "Keep my edits", "A failed recipient send discarded the edited brief.")
    print("PASS uncertain delivery retains the edited brief for manual retry")

    // A background subagent outlives its turn: the agent is neither reaped nor reconnected, and quitting
    // asks first.
    let background = model.createThread(in: project, agent: receiver.id, select: false)
    let worker = model.session(for: background, cachedItems: [])
    worker.send("Start a background task")
    try wait("the background chat") { worker.isConnected && !worker.isBusy && !worker.latestAssistantReply.isEmpty }
    let quitBefore = model.quitBusyCount
    worker.handleUpdate("", [
      "sessionUpdate": "tool_call", "toolCallId": "bg", "title": "Task", "_meta": ["claudeCode": ["toolName": "Agent"]],
      "rawInput": ["description": "bg", "run_in_background": true],
    ])
    worker.flushStream()
    let later = Date().addingTimeInterval(AppModel.idleReapAfter * 2)
    try require(!worker.isBusy && model.quitBusyCount == quitBefore + 1, "Quit ignores a background subagent.")
    model.reapIdleSessions(now: later)
    let applied = model.applySubagentConfigToSessions()
    try require(worker.isConnected && applied.deferred >= 1, "A background subagent’s agent was stopped.")
    worker.handleUpdate("", [
      "sessionUpdate": "tool_call_update", "toolCallId": "bg",
      "_meta": ["claudeCode": ["toolName": "Agent", "toolResponse": ["status": "completed"]]],
    ])
    worker.flushStream()
    try require(!worker.hasWorkForUpdate, "The background subagent never ended.")
    model.reapIdleSessions(now: later)
    try require(worker.isConnected, "The idle time didn’t start over when the subagent ended.")
    model.reapIdleSessions(now: later.addingTimeInterval(AppModel.idleReapAfter + 1))
    try require(!worker.isConnected, "An idle agent was not reaped.")
    print("PASS background subagents keep their agent running")
  }

  /// Keep the synthetic peer with the isolated harness so the app never embeds a builder's checkout path.
  private static let fixtureAgent = #"""
  import json
  import os
  import sys

  mode = "auto"
  for line in sys.stdin:
      packet = json.loads(line)
      if "id" not in packet:
          continue
      method, params = packet["method"], packet.get("params", {})
      result = {}
      if method == "initialize":
          result = {"protocolVersion": 1, "agentCapabilities": {}}
      elif method == "session/new":
          assert not params.get("mcpServers")
          result = {"sessionId": "fixture", "modes": {"currentModeId": mode, "availableModes": [
              {"id": name, "name": name} for name in ("auto", "plan")]}}
      elif method == "session/set_mode":
          mode = params["modeId"]
      elif method == "session/prompt":
          text = params["prompt"][0]["text"]
          if mode == "plan":
              assert "Ledger.swift" in text and "Verify the rounding fix" in text
              assert "current-branch" in text and "obsolete-branch" not in text
              reply = "Verify the rounding fix in Ledger.swift."
              if "DecimalTests.swift" in text:
                  reply += " Also check DecimalTests.swift."
          else:
              reply = os.getcwd() + "\n" + text
          print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
              "sessionId": "fixture", "update": {"sessionUpdate": "agent_message_chunk",
                                                 "content": {"type": "text", "text": reply}}}}))
          result = {"stopReason": "end_turn"}
      print(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result}), flush=True)
  """#
}
