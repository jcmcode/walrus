import Darwin
import Foundation
import WalrusCore

/// The subprocess refuses anything except the caller's nonce-bearing temporary repository.
func interruptRemoval(_ repo: String, _ step: Git.RemovalStep) throws {
  let nonce = UUID().uuidString
  write(repo + "/.git", "removal-test", nonce)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
  process.arguments = ["--removal-worker", repo, nonce, step.rawValue]
  try process.run()
  process.waitUntilExit()
  guard process.terminationStatus == SIGKILL else { throw GitError("Did not reach \(step) (exit \(process.terminationStatus))") }
}

private func interrupted(_ step: Git.RemovalStep, _ check: (String, String, String, String) throws -> Void) throws {
  try withRemoval { repo, path, _ in
    write(path, "readme", "staged")
    try git(path, ["add", "readme"])
    write(path, "readme", "edited")
    write(path, ".env", "local")
    try interruptRemoval(repo, step)
    let fm = FileManager.default
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    let folder = repo + "/.git/worktree-removals"
    let record = try fm.contentsOfDirectory(atPath: folder).first { $0.hasSuffix(".json") }!
    let parked = try fm.contentsOfDirectory(atPath: repo + ".worktrees").first { $0.hasPrefix(".walrus-removing-") }
    try check(repo, path, repo + ".worktrees/" + (parked ?? ""), folder + "/" + record)
  }
}

func interruptedRemovalTests(_ t: T) throws {
  let fm = FileManager.default
  func checkBack(_ repo: String, _ path: String) throws {
    let messages = Git.recoverWorktreeRemovals()
    t.expect(!Git.removalPending(path), "\(messages)")
    try git(repo, ["worktree", "prune", "--expire", "now"])
    t.expect(Git.linkedWorktrees(repo).contains { $0.path == path && !$0.isLocked }, "\(messages)")
    t.eq(rev(path, ["show", ":readme"]), "staged")
    t.eq(try? String(contentsOfFile: path + "/readme"), "edited")
    t.eq(try? String(contentsOfFile: path + "/.env"), "local")
    t.expect(Git.recoverWorktreeRemovals().isEmpty)
  }
  for args in [["worktree", "prune", "--expire", "now"], ["gc", "--prune=now"]] {
    try interrupted(.unregistered) { repo, path, _, _ in
      try git(repo, args)
      t.expect(!fm.fileExists(atPath: repo + "/.git/worktrees"))
      try checkBack(repo, path)
    }
  }
  for step in [Git.RemovalStep.moved, .committed] {
    try interrupted(step) { repo, path, parked, record in
      let url = URL(fileURLWithPath: record)
      var job = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
      for field in ["rootID", "adminID", "parentID", "commonID"] {
        var identity = job[field] as! [String: Any]
        identity["device"] = 999
        job[field] = identity
      }
      try JSONSerialization.data(withJSONObject: job).write(to: url)
      if step == .moved { try checkBack(repo, path) }
      else {
        _ = Git.recoverWorktreeRemovals()
        t.expect(!fm.fileExists(atPath: parked) && !Git.removalPending(path), "committed after remount")
      }
    }
  }

  func notes(_ repo: String) -> String { rev(repo, ["for-each-ref", "refs/walrus/removed"]) }
  try interrupted(.committed) { repo, path, parked, record in
    let url = URL(fileURLWithPath: record)
    let data = try Data(contentsOf: url)
    var job = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    var old = job
    var parent = old["parentID"] as! [String: Any]
    parent["volume"] = nil
    old["parentID"] = parent
    try JSONSerialization.data(withJSONObject: old).write(to: url)
    t.expect(Git.recoverWorktreeRemovals().joined().contains("lacks disk identifiers"))
    t.expect(fm.fileExists(atPath: parked))
    var identity = job["rootID"] as! [String: Any]
    identity["volume"] = UUID().uuidString
    job["rootID"] = identity
    try JSONSerialization.data(withJSONObject: job).write(to: url)
    let refused = Git.recoverWorktreeRemovals(projects: [repo])
    t.expect(refused.contains { $0.reveal == parked } && Git.removalPending(path))
    t.eq(try String(contentsOfFile: parked + "/readme"), "edited")
    try data.write(to: url)
    _ = Git.recoverWorktreeRemovals()
    t.expect(!fm.fileExists(atPath: parked))
  }
  for delete in [true, false] {
    try withRemoval { repo, path, _ in
      write(path, "readme", "first chat")
      let saved = delete ? Git.removeWorktreeKeepingBranch(path: path) : Git.removeWorktreeKeepingThreads(path: path)
      let branch = try saved.get()!
      if delete { t.eq(notes(repo), "") }
      _ = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
      t.eq(notes(repo), "")
      try fm.removeItem(atPath: path)
      let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
      t.expect(!result.restoredChanges && rev(path, ["show", ":readme"]) == "original")
      t.eq(try String(contentsOfFile: path + "/readme"), "original\n")
      t.eq(rev(repo, ["show", branch + ":readme"]), "first chat")
    }
  }
  try withRemoval { repo, _, _ in
    let new = try Git.addWorktree(from: repo, newBranch: "unused", root: "sibling").get()
    _ = try Git.discardUnusedWorktree(new).get()
    t.eq(notes(repo), "")
  }
  try interrupted(.notes) { repo, path, _, _ in
    try git(repo, ["worktree", "move", path, path + "-moved"])
    _ = Git.recoverWorktreeRemovals()
    t.expect(!Git.removalPending(path) && notes(repo).isEmpty)
    t.eq(rev(path + "-moved", ["show", ":readme"]), "staged")
  }
  for step in [Git.RemovalStep.notes, .unregistered] {
    try interrupted(step) { repo, path, parked, _ in
      if step == .notes { try git(repo, ["worktree", "remove", "--force", path]) }
      try git(repo, ["worktree", "add", "-b", "another", path])
      let message = Git.recoverWorktreeRemovals().joined()
      t.expect(!Git.removalPending(path) && Git.linkedWorktrees(repo).contains { $0.path == path }, message)
      t.eq(Git.currentBranch(path), "another")
      t.expect(notes(repo).isEmpty)
      if step == .unregistered {
        t.expect(message.contains(parked) && message.contains("Try Again"))
        t.eq(try String(contentsOfFile: parked + "/readme"), "edited")
        try git(repo, ["worktree", "move", path, path + "-new"])
        try git(repo, ["worktree", "remove", path + "-new"])
        try checkBack(repo, path)
      } else { t.expect(Git.recoverWorktreeRemovals().isEmpty) }
    }
  }
  try interrupted(.moved) { repo, path, _, _ in
    try git(repo, ["worktree", "unlock", path])
    try git(repo, ["worktree", "prune", "--expire", "now"])
    try checkBack(repo, path)
  }

  try withRemoval { _, path, _ in
    let dir = path + "/build"
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: false)
    write(dir, "keep", "important")
    defer { _ = Shell.run(["chmod", "-N", dir, dir + "/keep"]) }
    t.expect(Shell.run(["chmod", "+a", "everyone deny delete", dir + "/keep"]).ok)
    t.expect(Shell.run(["chmod", "+a", "everyone deny delete_child", dir]).ok)
    t.expect(!Git.previewWorktreeRemoval(path).isOK)
    t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK)
    t.expect(!Git.removalPending(path) && fm.fileExists(atPath: dir + "/keep") && fm.fileExists(atPath: path + "/readme"))
    let parent = (path as NSString).deletingLastPathComponent
    for name in try fm.contentsOfDirectory(atPath: parent) where name.hasPrefix(".walrus-removing-") {
      let moved = parent + "/" + name + "/build"
      _ = Shell.run(["chmod", "-N", moved, moved + "/keep"])
    }
  }
  try interrupted(.committed) { repo, path, parked, _ in
    t.eq(chmod(parked, 0o555), 0)
    let messages = Git.recoverWorktreeRemovals()
    t.expect(messages.joined().contains(parked))
    t.expect(Git.recreateWorktree(repo: repo, path: path, branch: "topic").isOK)
    t.eq(chmod(parked, 0o755), 0)
    _ = Git.recoverWorktreeRemovals()
    t.eq(try? String(contentsOfFile: path + "/readme"), "edited")
    t.expect(!fm.fileExists(atPath: parked))
  }
  try interrupted(.moved) { repo, path, parked, _ in
    try git(parked, ["worktree", "repair"])
    try checkBack(repo, path)
  }
  try interrupted(.moved) { repo, path, parked, record in
    let folder = (record as NSString).deletingLastPathComponent
    for item in [folder, record + ".lock"] {
      t.eq(chmod(item, 0), 0)
      let message = Git.recoverWorktreeRemovals().joined()
      t.eq(chmod(item, item == folder ? 0o700 : 0o600), 0)
      t.expect(message.contains(item) && message.contains("Permission denied"), message)
    }
    let data = try Data(contentsOf: URL(fileURLWithPath: record))
    try fm.removeItem(atPath: record)
    let missing = Git.recoverWorktreeRemovals(projects: [repo])
    t.expect(missing.contains { $0.reveal == parked && $0.message.contains(parked) && $0.path == path })
    t.expect(Git.linkedWorktrees(repo).isEmpty)
    t.expect(!Git.addOrReuseWorktree(from: repo, newBranch: "topic", root: "sibling").isOK)
    if case .failure(let error) = Git.recreateWorktree(repo: repo, path: path, branch: "topic") {
      t.expect(error.message.contains(parked), error.message)
    } else { t.fail("recreated over a missing journal") }
    t.expect(fm.fileExists(atPath: parked))
    write(folder, (record as NSString).lastPathComponent, "{")
    t.expect(Git.recoverWorktreeRemovals(projects: [repo]).contains { $0.reveal == parked })
    t.expect(!Git.recoverWorktreeRemovals().isEmpty && fm.fileExists(atPath: parked))
    try data.write(to: URL(fileURLWithPath: record))
    try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
    let message = Git.recoverWorktreeRemovals().joined()
    t.expect(message.contains("File exists") && message.contains("Try Again"), message)
    try fm.removeItem(atPath: path)
    try checkBack(repo, path)
  }
  try withRemoval { _, path, _ in
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: path + "/state"))
    defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK)
    t.expect(!fm.fileExists(atPath: path + "/worktree-removals"))
  }
  try withRemoval { repo, path, _ in
    let file = "é.nb"
    write(path, file, "output\r\n")
    t.eq(chmod(path + "/" + file, 0o600), 0)
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.expect(result.restoredChanges && !result.restoreFailed)
    t.eq(try String(contentsOfFile: path + "/" + file), "output\r\n")
    var info = stat()
    t.eq(lstat(path + "/" + file, &info), 0)
    t.expect(info.st_mode & 0o777 == 0o600)
  }
  try withRemoval { repo, path, _ in
    let dir = rev(path, ["rev-parse", "--absolute-git-dir"])
    Git.removalCheckpoint = { if $0 == .notes { write(dir, "index.lock", "other") } }
    defer { Git.removalCheckpoint = nil }
    for value in ["one", "one", "one", "two"] {
      write(path, "readme", value)
      t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK)
      t.eq(try String(contentsOfFile: dir + "/index.lock"), "other")
      try fm.removeItem(atPath: dir + "/index.lock")
      t.eq(notes(repo), "")
      t.eq(rev(repo, ["branch", "--list", "walrus-wt-delete-*"]).split(separator: "\n").count, value == "one" ? 1 : 2)
    }
  }
}

/// Rollback drops the notes that say a subagent's checkout was removed. The one the user
/// put in its place must not pass for the subagent's afterwards.
func rollbackReplacementTests(_ t: T) throws {
  let fm = FileManager.default
  for step in [Git.RemovalStep.notes, .unregistered] {
    try withRemoval { repo, path, _ in
      try git(path, ["switch", "-qc", "subagent/x"])
      write(path, "readme", "from the subagent")
      try interruptRemoval(repo, step)
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      var thread = ThreadInfo(projectID: UUID(), agent: "test", cwd: path, branch: "subagent/x", isWorktree: true,
        parentThreadID: UUID(), subagentDepth: 1)
      thread.worktreePath = path
      if step == .notes { try git(repo, ["worktree", "remove", "--force", path]) }
      try git(repo, ["worktree", "add", "-q", path, "subagent/x"])
      write(path, ".env", "the user's")
      t.expect(!Git.isSubagentCheckout(repo: repo, thread: thread))
      for _ in 0..<2 {
        _ = Git.recoverWorktreeRemovals()
        t.expect(!Git.isSubagentCheckout(repo: repo, thread: thread), "\(step)")
      }
      t.eq(rev(repo, ["for-each-ref", "refs/walrus/removed"]), "")
      t.eq(try String(contentsOfFile: path + "/.env", encoding: .utf8), "the user's")
    }
  }
}
