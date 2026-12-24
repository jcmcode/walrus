import AppKit
import SwiftUI
import WalrusCore

/// Message matches in the command palette, and opening one: `WALRUS_SNAPSHOT_ONLY=MessageSearch`.
/// The transcripts are saved and indexed for real, in a throwaway folder. Prints `PASS`/`FAIL` lines.
@MainActor
enum MessageSearchSnapshots: SnapshotArea {
  private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    print("\(ok ? "PASS" : "FAIL") messages \(name)\(ok ? "" : " — \(detail())")")
    if !ok { Snapshots.record("messages \(name)") }
  }

  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-messages-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    var here = Project(name: "walrus", path: tmp.appendingPathComponent("walrus").path)
    var there = Project(name: "agent-sdk", path: tmp.appendingPathComponent("agent-sdk").path)
    func thread(_ project: Project, _ agent: String, _ title: String, days: Double, parent: UUID? = nil) -> ThreadInfo {
      var t = ThreadInfo(projectID: project.id, agent: agent, title: title, cwd: project.path, parentThreadID: parent)
      t.updated = Date().addingTimeInterval(-days * 86_400)
      return t
    }
    let front = thread(here, "claude", "Redesign sidebar & Files panel", days: 0)
    let long = thread(here, "codex", "Fix reconnect race on wake", days: 1)
    let child = thread(here, "claude", "Review the backoff change", days: 1, parent: long.id)
    var archived = thread(here, "claude", "Old networking notes with a title long enough to be cut off by its details", days: 40)
    archived.archived = true
    let other = thread(there, "agy", "Add streaming diff benchmarks", days: 3)
    // The same title in the same project, on a device.
    let device = RemoteDevice(name: "Build box", destination: "dev@build.example.com")
    let copy = RemoteCopy(location: RemoteLocation(deviceID: device.id, path: "/home/dev/agent-sdk"))
    there.setCopies([copy])
    var away = thread(there, "agy", other.title, days: 4)
    away.cwd = (try? RemoteAnchor.prepare(copy, in: tmp)) ?? ""
    let unified = thread(here, "claude", "One chat, any agent", days: 2)
    here.setUnified(unified, true)
    // Enough titles to push the messages out of view.
    let titled = (1...14).map { thread(there, "codex", "Tune jitter, part \($0)", days: 5) }
    let removed = Project(name: "old-project", path: tmp.appendingPathComponent("old-project").path)
    let doomed = thread(removed, "claude", "In a project to be removed", days: 9)

    let model = Snapshots.scratchModel(in: tmp)
    model.projects = [here, there, removed]
    model.config.devices = [device]
    model.config.remoteDevicesEnabled = true
    model.threads = [front, long, child, archived, other, away, unified, doomed] + titled
    model.selection = front.id

    func items(_ count: Int, for t: ThreadInfo, with found: [Int: String]) -> [ChatItem] {
      (0..<count).map { i in
        ChatItem(
          id: "row-\(i)", kind: i.isMultiple(of: 4) ? .user : .assistant,
          text: found[i] ?? "Row \(i) of an ordinary conversation.\n\nIt runs over a couple of paragraphs so rows differ in height.",
          date: t.updated)
      }
    }
    let saved = [
      front.id: items(6, for: front, with: [1: "The sidebar keeps its own scroll position now."]),
      long.id: items(260, for: long, with: [
        18: "On wake the socket is half open, so we should **retry with exponential backoff** and cap it at thirty seconds.",
        200: "Backoffs are logged at debug level.",
      ]),
      child.id: items(120, for: child, with: [9: "The jitter is missing: every client would retry with exponential backoff at the same moment."]),
      archived.id: items(90, for: archived, with: [7: "Écrit en 2024 : exponential backoff « à la main », voir la note."]),
      unified.id: items(80, for: unified, with: [5: "A second backoff, and no more than that.", 60: "The backoff is final."]),
      doomed.id: items(2, for: doomed, with: [1: "Forget the periwinkle."]),
      other.id: items(4, for: other, with: [3: "Benchmarks retry\n\n- with exponential backoff\n- three times", 1: "The numbers settled after a warm-up lap."]),
      away.id: items(4, for: away, with: [3: "The numbers settled after a warm-up lap."]),
    ]
    for (id, rows) in saved { model.store.saveTranscript(id, rows) }
    model.store.flush()
    model.messageSearch.refresh(model.store.threadsDir, chats: Set(model.threads.map(\.id)))
    check("transcripts indexed", Snapshots.wait(upTo: 10, step: 0.02) { model.messageSearch.revision == 1 })

    func hits(_ query: String) -> [MessageSearch.Hit] {
      var found: [MessageSearch.Hit]?
      Task { found = await model.searchMessages(query) }
      Snapshots.wait(upTo: 5, step: 0.01) { found != nil }
      return found ?? []
    }
    let backoff = hits("exponential backoff")
    check("this project first, then the latest", backoff.map(\.chat.id).last == other.id && backoff.count == 4,
      "\(backoff.map(\.snippet))")

    let twins = hits("warm-up lap").compactMap { model.paletteItem(for: $0, query: "")?.message?.detail }
    check("only a device chat names its machine",
      twins.count == 2 && twins.contains { $0.hasPrefix("agent-sdk on Build box ·") } && twins.contains { $0.hasPrefix("agent-sdk ·") },
      "\(twins)")

    let shots = Snapshots.Renderer(dir: r.dir, model: model)
    for (name, query) in [("mixed", "backoff"), ("only", "exponential backoff"), ("none", "zzqx nothing says this"), ("device", "warm-up lap")] {
      CommandPalette.previewQuery = query
      shots.shot("palette-messages-\(name)", CGSize(width: 720, height: 520), settle: 0.8) { CommandPalette() }
    }
    CommandPalette.previewQuery = ""

    // Removing a project takes its chats' words with it, at once.
    AppModel.indexesIsolatedRun = true
    let index = MessageIndex(MessageIndex.url(beside: model.store.stateURL, isolated: true)!)
    let had = index.matchCount("periwinkle")
    if let project = model.projects.first(where: { $0.id == removed.id }) { model.removeProject(project) }
    check("removing a project clears the index",
      had == 1 && Snapshots.wait(upTo: 5, step: 0.02) { index.matchCount("periwinkle") == 0 })
    AppModel.indexesIsolatedRun = false

    let keys = MessageFocusChecks(model: model) { check($0, $1, $2) }
    keys.palette(below: "jitter", in: child.id, only: "exponential backoff", shots: r.dir)
    opening(model, front: front, long: long, child: child, archived: archived, hits: backoff)

    for id in [archived.id, child.id] {
      model.existingSession(id)?.updateThread { $0.archived = true }
    }
    keys.release(front: front, visible: long, child: child) { thread, query in hits(query).first { $0.chat.id == thread.id } }
    for id in [archived.id, child.id] { model.existingSession(id)?.updateThread { $0.archived = true } }
    keys.run(project: here, front: front, visible: long, archived: archived, unified: unified, child: child, cold: other) { thread, query in
      hits(query).first { $0.chat.id == thread.id }
    }
  }

  /// Pick results in a mounted window and look at where the transcript ends up.
  private static func opening(
    _ model: AppModel, front: ThreadInfo, long: ThreadInfo, child: ThreadInfo, archived: ThreadInfo,
    hits: [MessageSearch.Hit]
  ) {
    func hit(_ t: ThreadInfo) -> MessageSearch.Hit? { hits.first { $0.chat.id == t.id } }
    guard let inLong = hit(long), let inChild = hit(child), let inArchived = hit(archived) else {
      return check("found in every chat", false)
    }
    func arrived(_ hit: MessageSearch.Hit, _ query: String) -> Bool {
      guard let controller = TranscriptCommands.shared.controller(for: hit.chat.id),
        controller.find.open, controller.find.query == query, controller.find.currentMatch?.id == hit.item,
        let index = controller.rows.firstIndex(where: { $0.id == hit.item }), let window = controller.window,
        let offset = controller.scrollState.visibleOffset(
          ofRow: hit.item, in: TranscriptNavigation.location(of: index, rowCount: controller.rows.count).page)
      else { return false }
      return offset > -60 && offset < window.frame.height / 2
    }
    func state(_ t: ThreadInfo) -> String {
      let c = TranscriptCommands.shared.controller(for: t.id)
      return "open \(c?.find.open == true), match \(c?.find.currentMatch?.id ?? "none"), top \(c?.topRow()?.index ?? -1)"
    }
    /// Arrived, and still there once everything has settled.
    func lands(_ hit: MessageSearch.Hit, _ query: String) -> Bool {
      guard Snapshots.wait(upTo: 6, step: 0.05, until: { arrived(hit, query) }) else { return false }
      Snapshots.spin(1.2)
      return arrived(hit, query)
    }

    let window = LayoutSoakSnapshots.soakWindow(size: NSSize(width: 1100, height: 700), styleMask: [.titled])
    window.contentView = NSHostingView(rootView: RootView().environment(model))
    window.orderFrontRegardless()
    Snapshots.spin(0.6)
    let query = "exponential backoff"
    model.openMessage(inLong, query: query)
    check("opens a chat at the message", lands(inLong, query) && model.selection == long.id, state(long))
    // Already on screen, scrolled elsewhere and with another search in its bar.
    let controller = TranscriptCommands.shared.controller(for: long.id)
    controller?.find.query = "ordinary"
    controller?.scrollState.jumpToLatest()
    Snapshots.spin(0.6)
    model.openMessage(inLong, query: query)
    check("goes back to it in an open chat", lands(inLong, query), state(long))
    controller?.closeFind()
    // With a second match nearer the reader, from each state the bar can be in. The word itself
    // is on row 18, a longer one on row 200.
    if let word = MessageSearch.hits(
      "backoff", chats: [inLong.chat], index: nil, live: [long.id: model.session(for: long).items]).first {
      check("aims at the whole word", word.item == "row-18" && word.count == 2)
      for start in ["closed", "on another query", "on the same query"] {
        if start == "on another query" { controller?.find.query = "ordinary" }
        controller?.scrollState.jumpToLatest()
        Snapshots.spin(0.6)
        model.openMessage(word, query: "backoff")
        check("shows the picked match with the bar \(start)", lands(word, "backoff"), state(long))
      }
      controller?.closeFind()
    }

    model.openMessage(inArchived, query: query)
    check("restores an archived chat", model.threadInfo(for: archived.id)?.archived == false && model.selection == archived.id)
    check("opens the archived chat at the message", lands(inArchived, query), state(archived))
    window.contentView = nil
    window.close()

    // A sheet would show over the user's apps, so its content is mounted by itself.
    model.openMessage(inChild, query: query)
    check("a subagent opens over its chat",
      model.selection == long.id && SubagentNavigator.shared.ownerThreadID == long.id
        && SubagentNavigator.shared.path == [.session(threadID: child.id)])
    let sheet = LayoutSoakSnapshots.soakWindow(size: NSSize(width: 760, height: 640), styleMask: [.borderless])
    let owner = model.session(for: long)
    sheet.contentView = NSHostingView(rootView: SubagentDetailView(session: owner).environment(model))
    sheet.orderFrontRegardless()
    check("opens the subagent at the message", lands(inChild, query), state(child))
    SubagentNavigator.shared.close()
    sheet.contentView = nil
    sheet.close()

    // What an open chat says is found before it is saved.
    let session = model.session(for: long)
    session.items.append(ChatItem(id: "fresh", kind: .assistant, text: "Unsaved marmalade."))
    var found: [MessageSearch.Hit]?
    Task { found = await model.searchMessages("marmalade") }
    Snapshots.wait(upTo: 5, step: 0.01) { found != nil }
    check("an unsaved message is found", found?.map(\.item) == ["fresh"])
  }
}
