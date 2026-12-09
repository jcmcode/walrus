import Foundation
import WalrusCore

/// Opt-in app integration check. Both ACP peers are fixtures unless WALRUS_HANDOFF_SUMMARIZER
/// or WALRUS_HANDOFF_RECIPIENT names a configured provider. A live receiver reads a
/// unique marker from the chosen checkout. The fixture echoes its cwd and first prompt.
@MainActor enum HandoffFlow {
  static func run(_ model: AppModel) throws {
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
    func git(_ args: [String]) throws {
      let result = Shell.run(["git"] + args, cwd: repo.path)
      guard result.ok else { throw HandoffSummary.Failure(result.stderr) }
    }
    try git(["init", "-q", "-b", "current-branch"])
    let marker = repo.appendingPathComponent("handoff-check.txt")
    let committedMarker = UUID().uuidString
    let dirtyMarker = UUID().uuidString
    try committedMarker.write(to: marker, atomically: true, encoding: .utf8)
    try git(["add", "handoff-check.txt"])
    try git(["-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture",
             "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Initial"])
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
    guard model.handoffDraft?.summarizer == receiver.id else {
      throw HandoffSummary.Failure("The default summarizer ignored the available read-only provider.")
    }
    model.dismissHandoff()
    model.previewInstalledAgents(nil)
    model.statusOffers = nil

    let savedItems = model.store.loadTranscript(source.id)
    func wait(_ description: String, until condition: () -> Bool) throws {
      let deadline = Date().addingTimeInterval(195)
      while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
      guard condition() else { throw HandoffSummary.Failure("Timed out waiting for \(description).") }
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
      guard draft.phase == .review, draft.brief.contains("Ledger.swift"),
        !fresh || draft.brief.contains("DecimalTests.swift") else {
        throw HandoffSummary.Failure(draft.error ?? "The brief lost the source file reference.")
      }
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
      guard draft.phase == .review, draft.error != nil, !model.preparingSessions else {
        throw HandoffSummary.Failure("A new handoff started during an update.")
      }
      model.launchHandoff(draft)
      guard model.preparingSessions, model.preparingThreadWorkspaces == 1 else {
        throw HandoffSummary.Failure("Termination could interrupt checkout creation.")
      }
      model.launchHandoff(draft)
      try wait("recipient launch") { model.handoffDraft == nil || draft.error != nil }
      let new = model.threads.filter { !oldIDs.contains($0.id) }
      guard new.count == 1, let thread = new.first, let session = model.existingSession(thread.id),
        !model.preparingSessions, thread.isWorktree == fresh, (thread.cwd == source.cwd) != fresh, thread.agent == recipientID
      else { throw HandoffSummary.Failure(draft.error ?? "Unexpected destination.") }
      let hasPendingFile = FileManager.default.fileExists(atPath: (thread.cwd as NSString).appendingPathComponent(pending))
      guard hasPendingFile == (!fresh || carry) else {
        throw HandoffSummary.Failure("Destination has unexpected uncommitted files.")
      }
      try wait("the recipient reply") { !session.isBusy }
      guard session.items.first(where: { $0.kind == .user })?.text == draft.brief else {
        throw HandoffSummary.Failure("The edited brief was not the receiving thread’s first message.")
      }
      let reply = session.latestAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines)
      if liveRecipient != nil {
        let expected = fresh && !carry ? committedMarker : dirtyMarker
        guard reply.contains(expected) else {
          throw HandoffSummary.Failure(session.lastError ?? "The live recipient did not return the checkout marker.")
        }
      } else {
        let lines = reply.split(separator: "\n", maxSplits: 1).map(String.init)
        guard lines.count == 2, Git.canonicalPath(lines[0]) == Git.canonicalPath(thread.cwd),
          lines[1] == draft.brief else {
          throw HandoffSummary.Failure(session.lastError ?? "The receiver reported a different cwd or first prompt.")
        }
      }
      guard model.existingSession(source.id) === live, live?.items == (fresh ? liveItems : nil),
        model.store.loadTranscript(source.id) == savedItems else {
        throw HandoffSummary.Failure("The source session or transcript changed.")
      }
      // An error after acceptance must not offer the same brief in the composer again.
      session.status = .error
      model.finishHandoff(to: thread, brief: draft.brief)
      guard model.drafts[thread.id] == nil else { throw HandoffSummary.Failure("Duplicated an accepted brief.") }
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
    guard cachedDraft.phase == .review, cachedDraft.brief.contains("Ledger.swift"), mirror.items.isEmpty else {
      throw HandoffSummary.Failure(cachedDraft.error ?? "The empty mirror hid its saved transcript.")
    }
    model.dismissHandoff()
    print("PASS an empty source mirror uses its saved transcript")

    // The host may reject a send before mirroring the recipient's first user row.
    let rejected = model.createThread(in: project, agent: recipientID)
    let session = model.session(for: rejected, cachedItems: [])
    session.status = .error
    model.finishHandoff(to: rejected, brief: "Keep my edits")
    guard model.drafts[rejected.id] == "Keep my edits" else {
      throw HandoffSummary.Failure("A failed recipient send discarded the edited brief.")
    }
    print("PASS uncertain delivery retains the edited brief for manual retry")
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
