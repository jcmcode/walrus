import Foundation
import WalrusCore

/// A subagent sheet, a managed checkout, and a similarly named CSV outside it exercise
/// the same document and draft routing used by the viewer.
@MainActor
enum CSVChatChecks {
  static func run() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-csv-chat-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
      let fm = FileManager.default
      let repo = dir.appendingPathComponent("project")
      let linked = dir.appendingPathComponent("worktree")
      let external = dir.appendingPathComponent("external")
      try fm.createDirectory(at: repo, withIntermediateDirectories: true)
      func git(_ arguments: [String]) throws {
        let result = Shell.run(["git", "-c", "core.hooksPath=/dev/null"] + arguments, cwd: repo.path)
        if !result.ok { throw GitError(result.stderr) }
      }
      try git(["init", "-q", "-b", "main"])
      try git(["worktree", "add", "--orphan", "-b", "inventory", linked.path])
      try git(["worktree", "add", "--orphan", "-b", "unmanaged", external.path])
      let csv = linked.appendingPathComponent("counts.csv")
      let outside = repo.appendingPathComponent("counts.csv")
      try "item,count\nPin,4".write(to: csv, atomically: true, encoding: .utf8)
      try "item,count\nRail,8".write(to: outside, atomically: true, encoding: .utf8)
      let link = linked.appendingPathComponent("outside.csv")
      try fm.createSymbolicLink(at: link, withDestinationURL: outside)
      let model = Snapshots.scratchModel(in: dir)
      var project = Project(name: "Parts", path: repo.path)
      let owner = ThreadInfo(projectID: project.id, agent: "codex", cwd: linked.path,
        branch: "old-name", isWorktree: true, worktreePath: linked.path)
      var child = ThreadInfo(projectID: project.id, agent: "claude", cwd: linked.path)
      child.parentThreadID = owner.id
      project.worktreeSetup = WorktreeSetup(withheld: [owner.id])
      model.projects = [project]
      model.threads = [owner, child]
      model.selection = owner.id
      let navigator = SubagentNavigator.shared
      navigator.open(.session(threadID: child.id), owner: owner.id)
      defer { navigator.close() }
      model.openFile("counts.csv", in: child.id)
      guard navigator.path.isEmpty, navigator.ownerThreadID == nil,
        let dock = model.markdownDock, dock.isShown, let doc = dock.selected,
        doc.discussionThread == child.id, doc.text.contains("Pin,4")
      else { throw GitError("A child's file link stayed behind its sheet or lost its chat.") }
      defer { doc.close() }
      model.insertCSVSelection("Explain B2.", in: child.id)
      guard model.selection == child.id, model.drafts[child.id] == "Explain B2.", model.drafts[owner.id] == nil
      else { throw GitError("The subagent's question landed in the wrong draft.") }

      func start(for url: URL, from source: ThreadInfo) throws -> ThreadInfo {
        var result: Result<ThreadInfo, Error>?
        Task {
          do { result = .success(try await model.startCSVChat("Check B2.", path: url.path,
            in: project, agent: "codex", from: source.id)) }
          catch { result = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(10)
        while result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        guard let result else { throw GitError("The CSV chat did not start.") }
        return try result.get()
      }

      child.terminalHandoff = true
      model.threads = [owner, child]
      let shared = try start(for: csv, from: child)
      guard shared.cwd == linked.path, shared.isWorktree, shared.branch == "inventory",
        shared.worktreePath.map(Git.canonicalPath) == Git.canonicalPath(linked.path),
        model.isWorktreeSetupWithheld(shared), model.drafts[shared.id] == "Check B2.",
        model.existingSession(shared.id)?.items.isEmpty != false,
        ThreadDeletion(deletingThread: owner.id, from: model.threads, projects: model.projects).worktrees().isEmpty
      else { throw GitError("A CSV chat lost its source checkout, its ownership, or its setup restrictions.") }
      let separate = try start(for: link, from: child)
      guard separate.cwd == repo.path, !separate.isWorktree, !model.isWorktreeSetupWithheld(separate)
      else { throw GitError("A file outside the source checkout inherited the worktree.") }
      let independent = ThreadInfo(projectID: project.id, agent: "claude", cwd: external.path)
      let externalCSV = external.appendingPathComponent("unmanaged.csv")
      try "x,y".write(to: externalCSV, atomically: true, encoding: .utf8)
      model.threads.append(independent)
      let unowned = try start(for: externalCSV, from: independent)
      guard unowned.cwd == external.path, !unowned.isWorktree, unowned.worktreePath == nil
      else { throw GitError("A new chat took ownership of an external checkout.") }
      print("PASS CSV subagent sheet, originating draft, shared and external checkout routing")
    } catch {
      print("FAIL CSV chat \((error as? GitError)?.message ?? error.localizedDescription)")
      exit(EXIT_FAILURE)
    }
  }
}
