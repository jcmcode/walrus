import Foundation
import WalrusCore

private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
private func hook(_ repo: String, _ body: String?) throws {
  let file = repo + "/.git/hooks/post-checkout"
  try? FileManager.default.removeItem(atPath: file)
  guard let body else { return }
  try FileManager.default.createDirectory(atPath: repo + "/.git/hooks", withIntermediateDirectories: true)
  try ("#!/bin/sh\n" + body + "\n").write(toFile: file, atomically: true, encoding: .utf8)
  chmod(file, 0o755)
}

/// The removal tests' repository with staged and unstaged edits, removed.
private func removed(_ body: (String, String) throws -> Void) throws {
  try withRemoval { repo, path, _ in
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    write(path, "readme", "staged")
    try git(path, ["add", "readme"])
    write(path, "readme", "edited")
    write(path, "new.txt", "untracked")
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    try body(repo, path)
  }
}

private func isBack(_ t: T, _ repo: String, _ path: String, line: UInt = #line) {
  t.eq(text(path + "/readme"), "edited", line: line)
  t.eq(text(path + "/new.txt"), "untracked", line: line)
  t.eq(rev(path, ["show", ":readme"]), "staged", line: line)
  t.eq(rev(repo, ["for-each-ref", "refs/walrus/removed"]), "", line: line)
  t.eq(rev(repo, ["branch", "--list", "walrus-wt-delete-*"]), "", line: line)
  t.expect(!Git.removalPending(path), line: line)
}

/// Git keeps a checkout whose post-checkout hook failed, and only then reports the failure.
func recreateHookTests(_ t: T) throws {
  try removed { repo, path in
    try hook(repo, "echo broken hook >&2; exit 2")
    let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.expect(result.restoredChanges && result.recoveryBranch == nil)
    isBack(t, repo, path)
    t.expect(result.hookError?.contains("broken hook") == true, "\(result)")
  }
  // Really no checkout: nothing is recorded as done, and the next try works.
  try removed { repo, path in
    try git(repo, ["worktree", "add", "-q", repo + ".other", "topic"])
    defer { try? FileManager.default.removeItem(atPath: repo + ".other") }
    t.expect(!Git.recreateWorktree(repo: repo, path: path, branch: "topic").isOK)
    t.expect(!FileManager.default.fileExists(atPath: path) && !Git.removalPending(path))
    try git(repo, ["worktree", "remove", repo + ".other"])
    _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    isBack(t, repo, path)
  }
  // A checkout made by hand, or by an older build that lost its way, stands over old notes.
  // Archiving it must not make the saved work unmentioned.
  for edited in [false, true] {
    try removed { repo, path in
      try git(repo, ["worktree", "add", "-q", path, "topic"])
      if edited { write(path, "readme", "second") }
      for _ in 0..<2 {
        let saved = try Git.removeWorktreeKeepingThreads(path: path).get()
        t.eq(saved != nil, edited)
        if edited { break }
        try git(repo, ["worktree", "add", "-q", path, "topic"])
      }
      if !edited { try git(repo, ["worktree", "remove", path]) }
      let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
      t.eq(result.earlierBranches, ["walrus-wt-delete-1"])
      t.eq(text(path + "/readme"), edited ? "second" : "original\n")
      t.eq(rev(repo, ["show", "walrus-wt-delete-1:readme"]), "edited")
      // Told once. A later round has nothing to add.
      _ = try Git.removeWorktreeKeepingThreads(path: path).get()
      t.eq(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().earlierBranches, [])
    }
  }
  try removed { repo, path in
    try git(repo, ["worktree", "add", "-q", path, "topic"])
    t.eq(try Git.removeWorktreeKeepingBranch(path: path).get(), "walrus-wt-delete-1")
  }
}

func recreateCrashTests(_ t: T) throws {
  func run(_ repo: String, _ action: String) throws -> (status: Int32, out: String) {
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    p.arguments = ["--removal-worker", repo, nonce, action]
    p.standardOutput = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
  }
  for step in Git.RecreateStep.allCases {
    // Finished by recovery, by asking again, or by a removal that comes first.
    for next in ["recover", "recreate", "archive"] {
      try removed { repo, path in
        t.expect(try run(repo, "recreate-" + step.rawValue).status == SIGKILL, "\(step)")
        t.expect(Git.removalPending(path), "\(step)")
        switch next {
        case "recover": t.expect(!Git.recoverWorktreeRemovals().isEmpty || step == .started, "\(step)")
        case "archive": if step != .started { _ = try Git.removeWorktreeKeepingThreads(path: path).get() }
        default: break
        }
        if next != "recover" || step == .started {
          _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
        }
        isBack(t, repo, path)
        t.expect(Git.recoverWorktreeRemovals().isEmpty, "\(step)")
      }
    }
  }
  // Someone worked in it before recovery ran: leave that alone and say where the rest is.
  try removed { repo, path in
    _ = try run(repo, "recreate-added")
    write(path, "readme", "typed since")
    let notices = Git.recoverWorktreeRemovals()
    t.expect(notices.count == 1 && notices[0].contains("walrus-wt-delete-1"), "\(notices)")
    t.eq(text(path + "/readme"), "typed since")
    t.expect(!Git.removalPending(path) && Git.recoverWorktreeRemovals().isEmpty)
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.eq(result.earlierBranches, ["walrus-wt-delete-1"])
    t.eq(text(path + "/readme"), "typed since")
  }
}
