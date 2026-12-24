import Foundation
import WalrusCore

private let fm = FileManager.default
private let everyCase = ProcessInfo.processInfo.environment["WALRUS_REMOVAL_STRESS"] == "1"

/// Everything someone can see of a checkout: each file's kind, permissions and bytes, what is
/// staged, and what `git status` says. Git doesn't keep empty folders, so neither does this.
private func look(_ path: String) -> [String: String] {
  var seen = [String: String]()
  for case let name as String in fm.enumerator(atPath: path)! where name != ".git" && !name.hasPrefix(".git/") {
    var info = stat()
    lstat(path + "/" + name, &info)
    switch info.st_mode & S_IFMT {
    case S_IFDIR: continue
    case S_IFLNK: seen[name] = "link " + (try! fm.destinationOfSymbolicLink(atPath: path + "/" + name))
    default:
      seen[name] = String(info.st_mode & 0o777, radix: 8) + " " + (try! Data(contentsOf: URL(fileURLWithPath: path + "/" + name))).base64EncodedString()
    }
  }
  // Git calls a file changed when only its size isn't what the index noted. A fresh index has
  // no such notes, so this is about the contents.
  let index = NSTemporaryDirectory() + "walrus-look-" + UUID().uuidString
  defer { unlink(index) }
  let fresh = ["/usr/bin/env", "GIT_INDEX_FILE=" + index, "git", "-C", path]
  _ = Shell.run(fresh + ["read-tree", rev(path, ["write-tree"])])
  for (key, args) in [("<index>", ["git", "-C", path, "ls-files", "--stage", "-z"]), ("<status>", fresh + ["status", "--porcelain=v1", "-z", "-uall"])] {
    seen[key] = Shell.run(args).stdout.replacingOccurrences(of: "\0", with: "|")
  }
  return seen
}

private func differences(_ a: [String: String], _ b: [String: String]) -> String {
  Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.sorted().map { "\($0.debugDescription): \(a[$0] ?? "-") => \(b[$0] ?? "-")" }.joined(separator: "; ")
}

private struct Tree {
  let path: String
  func put(_ name: String, _ body: String, mode: mode_t = 0o644) throws {
    let file = path + "/" + name
    try fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try body.write(toFile: file, atomically: false, encoding: .utf8)
    chmod(file, mode)
  }
  func link(_ name: String, _ target: String) throws {
    try fm.createDirectory(atPath: ((path + "/" + name) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: path + "/" + name, withDestinationPath: target)
  }
  func drop(_ name: String) throws { try fm.removeItem(atPath: path + "/" + name) }
  func git(_ args: String...) throws { _ = try WalrusTests.git(path, ["--literal-pathspecs"] + args) }
}

private let oddNames = ["two words", "-dash", ":colon", ":(top)magic", "star*", "q?", "[set]", "back\\slash", "new\nline", "tab\there", "quote\"s", "é accent", "#hash", "!bang"]

private func matrixRepo(_ body: (String, Tree) throws -> Void) throws {
  let repo = Git.canonicalPath(makeRepo())
  defer { removeCheckout(repo) }
  let main = Tree(path: repo)
  try main.put("swap/one", "one\n")
  try main.put("swap/two", "two\n")
  try main.put("swap/deep/three", "three\n")
  try main.put("file", "file\n")
  try main.put("other/file", "nested file\n")
  try main.put("other/folder/a", "a\n")
  try main.put("other/folder/b", "b\n")
  try main.put("plain", "plain\n")
  try main.put("second", "second\n")
  try main.put("untouched", "untouched\n")
  try main.put("tool.sh", "#!/bin/sh\n", mode: 0o755)
  try main.put("Case.txt", "case\n")
  try main.put("Folder/Inner.txt", "inner\n")
  try main.link("link", "plain")
  try main.link("other/link", "../plain")
  for name in oddNames { try main.put("odd/" + name, name + "\n") }
  try main.put("eol/.gitattributes", "*.txt text eol=crlf\n")
  for name in ["edited", "unix", "mixed", "same"] { try main.put("eol/\(name).txt", name + "\r\n") }
  try main.put(".gitignore", "*.log\n")
  try main.git("commit", "--allow-empty", "-qm", "first")
  try main.git("add", "-A")
  for name in ["module/a", "module/b", "module/c"] {
    try main.git("update-index", "--add", "--cacheinfo", "160000,\(rev(repo, ["rev-parse", "HEAD"])),\(name)")
  }
  try main.git("commit", "-qm", "base")
  Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
  defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
  let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
  try body(repo, Tree(path: path))
}

/// Swaps of one kind of thing for another. Each runs unstaged, staged, and staged with more
/// edits on top.
private let swaps: [(String, (Tree) throws -> Void)] = [
  ("folder to file", { try $0.drop("swap"); try $0.put("swap", "now a file\n") }),
  ("folder to link", { try $0.drop("swap"); try $0.link("swap", "other") }),
  ("folder to broken link", { try $0.drop("swap"); try $0.link("swap", "nowhere/at all") }),
  ("file to folder", { try $0.drop("file"); try $0.put("file/a", "a\n"); try $0.put("file/b/c", "c\n") }),
  ("link to folder", { try $0.drop("link"); try $0.put("link/a", "a\n"); try $0.put("link/b/c", "c\n") }),
  ("file to link", { try $0.drop("file"); try $0.link("file", "plain") }),
  ("link to file", { try $0.drop("link"); try $0.put("link", "now a file\n") }),
  ("link elsewhere", { try $0.drop("link"); try $0.link("link", "swap/one") }),
  ("nested folder to file", { try $0.drop("other/folder"); try $0.put("other/folder", "now a file\n") }),
  ("nested folder to link", { try $0.drop("other/folder"); try $0.link("other/folder", "../swap") }),
  ("nested file to folder", { try $0.drop("other/file"); try $0.put("other/file/x/y", "y\n") }),
  ("nested link to folder", { try $0.drop("other/link"); try $0.put("other/link/x/y", "y\n") }),
  ("parent of a nested folder to file", { try $0.drop("other"); try $0.put("other", "now a file\n") }),
  ("two at once", {
    try $0.drop("swap"); try $0.put("swap", "now a file\n")
    try $0.drop("file"); try $0.put("file/swap/one", "one\n")
  }),
  ("moved into each other", {
    try fm.moveItem(atPath: $0.path + "/swap", toPath: $0.path + "/aside")
    try fm.moveItem(atPath: $0.path + "/file", toPath: $0.path + "/swap")
    try fm.moveItem(atPath: $0.path + "/aside", toPath: $0.path + "/file")
  }),
  ("inside a kept folder", { try $0.drop("swap/one"); try $0.drop("swap/deep"); try $0.put("swap/deep", "now a file\n") }),
  ("folder gone", { try $0.drop("swap") }),
  ("everything gone but one", { try $0.drop("swap"); try $0.drop("other"); try $0.drop("odd"); try $0.drop("file") }),
  ("renames", {
    try fm.moveItem(atPath: $0.path + "/plain", toPath: $0.path + "/renamed")
    try fm.moveItem(atPath: $0.path + "/swap", toPath: $0.path + "/moved")
    try fm.moveItem(atPath: $0.path + "/second", toPath: $0.path + "/plain")
  }),
  ("modes", { chmod($0.path + "/plain", 0o755); chmod($0.path + "/tool.sh", 0o644); chmod($0.path + "/second", 0o600) }),
  ("empty files", { try $0.put("plain", ""); try $0.put("empty", "") }),
  ("odd names edited", { tree in for name in oddNames { try tree.put("odd/" + name, "edited " + name) } }),
  ("odd names gone", { tree in for name in oddNames { try tree.drop("odd/" + name) } }),
  ("odd names added", { tree in for name in oddNames { try tree.put(name, "new " + name); try tree.put("in " + name + "/" + name, "deep") } }),
  ("odd names to folders", { tree in for name in oddNames { try tree.drop("odd/" + name); try tree.put("odd/" + name + "/" + name, "deep") } }),
  ("glob beside what it matches", { try $0.put("odd/star*", "edited\n"); try $0.put("odd/starfish", "new\n"); try $0.drop("odd/[set]"); try $0.put("odd/s", "new\n") }),
  ("case of a file", { try fm.moveItem(atPath: $0.path + "/Case.txt", toPath: $0.path + "/case.txt") }),
  ("case of a folder", { try fm.moveItem(atPath: $0.path + "/Folder", toPath: $0.path + "/folder") }),
  ("case with git mv", { try $0.git("mv", "Case.txt", "case.txt"); try $0.git("mv", "Folder/Inner.txt", "Folder/INNER.txt") }),
  ("case of a folder with git mv", { try $0.git("mv", "Folder", "renaming"); try $0.git("mv", "renaming", "FOLDER"); try $0.put("FOLDER/new", "new\n") }),
  ("case with git mv, then edited", { try $0.git("mv", "Case.txt", "case.txt"); try $0.put("case.txt", "edited\n") }),
  ("submodules", { tree in
    // Removal refuses one with files in it, so these are only the entries Git keeps.
    let id = rev(tree.path, ["rev-parse", "HEAD"])
    try tree.git("update-index", "--add", "--cacheinfo", "160000,\(id),sub/new")
    try fm.createDirectory(atPath: tree.path + "/sub/new", withIntermediateDirectories: true)
    try tree.drop("file")
    try fm.createDirectory(atPath: tree.path + "/file", withIntermediateDirectories: true)
    try tree.git("rm", "-q", "--cached", "file")
    try tree.git("update-index", "--add", "--cacheinfo", "160000,\(id),file")
    // One that was committed: moved on, removed, and replaced by a file.
    for name in ["module/a", "module/b", "module/c"] { try fm.createDirectory(atPath: tree.path + "/" + name, withIntermediateDirectories: true) }
    try tree.git("update-index", "--cacheinfo", "160000,\(id),module/a")
    try tree.git("rm", "-q", "--cached", "module/b")
    try tree.drop("module/b")
    try tree.git("rm", "-q", "--cached", "module/c")
    try tree.drop("module/c")
    try tree.put("module/c", "now a file\n")
  }),
  ("line endings", { tree in
    try tree.put("eol/edited.txt", "edited\r\n")
    try tree.put("eol/unix.txt", "only\nline feeds\n")
    try tree.put("eol/mixed.txt", "one\r\ntwo\n")
    try tree.put("eol/new.txt", "new\n")
  }),
  ("attributes changed too", { tree in
    try tree.put("eol/.gitattributes", "*.txt -text\n")
    try tree.put("eol/edited.txt", "edited\n")
    try tree.put("eol/new.txt", "new\r\n")
  }),
  ("case of an edited file", {
    try fm.moveItem(atPath: $0.path + "/Case.txt", toPath: $0.path + "/CASE.txt")
    try $0.put("CASE.txt", "edited\n")
  }),
]

func recreateMatrixTests(_ t: T) throws {
  let stagings: [(String, (Tree) throws -> Void, (Tree) throws -> Void)] = [
    ("unstaged", { _ in }, { _ in }),
    ("staged", { _ in }, { try $0.git("add", "-A") }),
    // Other work of every sort around it.
    ("mixed", { tree in
      try tree.put("mixed/staged", "staged\n")
      try tree.put("mixed/both", "first\n")
      try tree.git("add", "-A")
    }, { tree in
      try tree.put("mixed/both", "second\n")
      try tree.put("mixed/untracked", "untracked\n", mode: 0o600)
      try tree.put("mixed/run", "#!/bin/sh\n", mode: 0o755)
      try tree.link("mixed/link", "untracked")
    }),
    ("staged, then undone on disk", { _ in }, { tree in
      try tree.git("add", "-A")
      try tree.git("checkout", "-q", "HEAD", "--", "untouched")
      try tree.put("untouched", "edited after\n")
    }),
  ]
  for (i, (name, change)) in swaps.enumerated() {
    // Each on its own and each among other work is some minutes of Git. By default the second,
    // and one of the others in turn.
    for (j, (how, before, after)) in stagings.enumerated() where everyCase || how == "mixed" || j == [0, 1, 3][i % 3] {
      try matrixRepo { repo, tree in
        try before(tree)
        try change(tree)
        try after(tree)
        let want = look(tree.path), label = "\(name), \(how)"
        guard case .success = Git.removeWorktreeKeepingThreads(path: tree.path) else { return t.fail("\(label): not removed") }
        let result = Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic")
        guard case .success(let done) = result else { return t.fail("\(label): \(result)") }
        let now = look(tree.path)
        t.expect(now == want, "\(label): \(differences(want, now))")
        t.expect(!done.restoreFailed && done.recoveryBranch == nil, "\(label): \(done)")
        t.expect(rev(repo, ["for-each-ref", "refs/walrus/removed"]) == "", label)
      }
    }
  }
}

/// Cut off before or after the files are back, which recovery then finishes.
func recreateCutMatrixTests(_ t: T) throws {
  for name in ["case of a file", "case of a folder", "case of a folder with git mv", "folder to file", "folder to link", "file to folder", "moved into each other", "line endings", "attributes changed too", "submodules"] {
    for step in ["added", "written", "restored"] {
      try matrixRepo { repo, tree in
        try swaps.first { $0.0 == name }!.1(tree)
        let want = look(tree.path), nonce = UUID().uuidString
        _ = try Git.removeWorktreeKeepingThreads(path: tree.path).get()
        write(repo + "/.git", "removal-test", nonce)
        _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-" + step])
        let said = Git.recoverWorktreeRemovals()
        let now = look(tree.path)
        t.expect(now == want, "\(name), \(step): \(differences(want, now)) \(said)")
        t.expect(!Git.removalPending(tree.path) && Git.recoverWorktreeRemovals().isEmpty, "\(name), \(step)")
      }
    }
  }
}

/// Several of the changes above in one checkout, some staged on the way.
func recreateMixTests(_ t: T) throws {
  var seed: UInt64 = 20261224
  func random(_ below: Int) -> Int {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return Int((seed >> 33) % UInt64(below))
  }
  for round in 0..<(everyCase ? 60 : 15) {
    try matrixRepo { repo, tree in
      var done = [String]()
      for _ in 0..<(2 + random(5)) {
        let (name, change) = swaps[random(swaps.count)]
        // One can take away what the next one needs. What it did until then still counts.
        try? change(tree)
        done.append(name)
        if random(3) == 0 { try? tree.git("add", "-A"); done.append("add") }
        if random(6) == 0 { try? tree.git("reset", "-q", "--", "swap", "other"); done.append("reset") }
        if random(8) == 0 { try? tree.git("rm", "-rq", "--cached", "odd"); done.append("untrack odd") }
      }
      let want = look(tree.path), label = "round \(round): \(done.joined(separator: ", "))"
      let removed = Git.removeWorktreeKeepingThreads(path: tree.path)
      guard case .success = removed else {
        // Files can end up in a submodule's folder, which Walrus rightly won't take away.
        return t.expect("\(removed)".contains("submodule") && look(tree.path) == want, "\(label): \(removed)")
      }
      let result = Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic")
      guard case .success(let back) = result else { return t.fail("\(label): \(result)") }
      let now = look(tree.path)
      t.expect(now == want, "\(label): \(differences(want, now))")
      t.expect(!back.restoreFailed && back.recoveryBranch == nil, "\(label): \(back)")
    }
  }
}

/// A `post-checkout` hook, or someone quick, can be in the way of a path. Only of that one.
func recreateObstacleTests(_ t: T) throws {
  func hook(_ repo: String, _ body: String) throws {
    try fm.createDirectory(atPath: repo + "/.git/hooks", withIntermediateDirectories: true)
    try ("#!/bin/sh\n" + body + "\n").write(toFile: repo + "/.git/hooks/post-checkout", atomically: true, encoding: .utf8)
    chmod(repo + "/.git/hooks/post-checkout", 0o755)
  }
  func work(_ tree: Tree) throws {
    try tree.drop("swap")
    try tree.put("swap", "now a file\n")
    try tree.drop("second")
    try tree.put("plain", "staged\n")
    try tree.git("add", "plain")
    try tree.put("plain", "edited\n")
    try tree.put("new", "untracked\n")
  }
  // These change nothing about the result.
  for (name, body) in [
    ("staged a deletion", "git rm -q --cached second; rm second"),
    ("staged another deletion", "git rm -q --cached untouched"),
    ("staged an edit", "echo hook > plain; git add plain"),
    ("deleted the folder", "rm -r swap"),
    ("replaced the folder", "rm -r swap; ln -s other swap"),
    ("made the new file", "echo hook > new"),
    ("made empty folders", "rm swap/one; mkdir swap/one"),
  ] {
    try matrixRepo { repo, tree in
      try work(tree)
      let want = look(tree.path)
      _ = try Git.removeWorktreeKeepingThreads(path: tree.path).get()
      try hook(repo, body)
      let done = try Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic").get()
      let now = look(tree.path)
      t.expect(now == want, "\(name): \(differences(want, now))")
      t.expect(done.unrestored == [] && done.recoveryBranch == nil, "\(name): \(done)")
    }
  }
  // These are in the way. Their files stay, and so does everything needed to get the rest.
  for (name, body, blocked, extra) in [
    ("file in the folder", "echo hook > swap/generated", ["swap"], ["swap/generated"]),
    ("folder for a file", "mkdir new; echo hook > new/generated", ["new"], ["new/generated"]),
    ("both", "echo hook > swap/generated; mkdir new; echo hook > new/generated", ["new", "swap"], ["swap/generated", "new/generated"]),
    ("locked folder", "mkdir -p other/locked; chmod 500 other", ["other/file"], []),
  ] {
    try matrixRepo { repo, tree in
      try work(tree)
      if name == "locked folder" { try tree.drop("other/file"); try tree.link("other/file", "folder/a") }
      let want = look(tree.path)
      _ = try Git.removeWorktreeKeepingThreads(path: tree.path).get()
      try hook(repo, body)
      let done = try Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic").get()
      chmod(tree.path + "/other", 0o755)
      t.expect(done.unrestored.sorted() == blocked && done.restoreFailed && done.recoveryBranch == "walrus-wt-delete-1", "\(name): \(done)")
      let now = look(tree.path)
      for (file, seen) in want where !blocked.contains(file) && file != "<status>" { t.expect(now[file] == seen, "\(name), \(file): \(seen) => \(now[file] ?? "-")") }
      for file in extra { t.expect(now[file] == "644 " + Data("hook\n".utf8).base64EncodedString(), "\(name), \(file)") }
      t.expect(Git.unrestoredMessage(done.unrestored, branch: done.recoveryBranch, commit: nil).contains("“\(blocked[0])”"))
      t.expect(rev(repo, ["for-each-ref", "--format=%(refname)", "refs/walrus/removed"]).contains("/work"), "\(name): notes dropped")
      t.expect(!Git.removalPending(tree.path) && Git.recoverWorktreeRemovals().isEmpty, name)
      // It isn't forgotten by the next round either.
      try hook(repo, "true")
      _ = try Git.removeWorktreeKeepingThreads(path: tree.path).get()
      t.expect(try Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic").get().earlierBranches == ["walrus-wt-delete-1"], name)
    }
  }
  // A filter that is gone, and is required, stops Git for every file.
  try matrixRepo { repo, tree in
    try WalrusTests.git(repo, ["config", "filter.tr.clean", "tr a-z A-Z"])
    try WalrusTests.git(repo, ["config", "filter.tr.smudge", "tr A-Z a-z"])
    try work(tree)
    try tree.put(".gitattributes", "*.tr filter=tr\n")
    try tree.put("a.tr", "lower\n")
    try tree.put("b.tr", "Mixed Case\n")
    let want = look(tree.path)
    _ = try Git.removeWorktreeKeepingThreads(path: tree.path).get()
    try WalrusTests.git(repo, ["config", "filter.tr.smudge", "false"])
    try WalrusTests.git(repo, ["config", "filter.tr.required", "true"])
    let done = try Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic").get()
    t.expect(done.unrestored == [], "\(done)")
    try WalrusTests.git(repo, ["config", "filter.tr.smudge", "tr A-Z a-z"])
    let now = look(tree.path)
    t.expect(now == want, "filter: \(differences(want, now))")
  }
  // Files without changes keep even their inode, in a folder that has others with changes.
  try matrixRepo { repo, tree in
    try tree.drop("swap/one")
    try tree.put("other/file", "edited\n")
    try tree.drop("eol/edited.txt")
    _ = try Git.removeWorktreeKeepingThreads(path: tree.path).get()
    func ids() -> [String: UInt64] {
      Dictionary(uniqueKeysWithValues: (fm.enumerator(atPath: tree.path)!.allObjects as! [String]).filter { !$0.hasPrefix(".git") }.map { name in
        var info = stat()
        lstat(tree.path + "/" + name, &info)
        return (name, UInt64(info.st_ino) &* 1_000_003 &+ UInt64(info.st_mtimespec.tv_nsec) &+ UInt64(info.st_mode & S_IFMT == S_IFDIR ? 0 : info.st_size))
      })
    }
    var fresh = [String: UInt64]()
    Git.recreateCheckpoint = { if $0 == .added { fresh = ids() } }
    defer { Git.recreateCheckpoint = nil }
    _ = try Git.recreateWorktree(repo: repo, path: tree.path, branch: "topic").get()
    let now = ids()
    for name in fresh.keys where !["swap", "swap/one", "other", "other/file", "eol", "eol/edited.txt"].contains(name) {
      t.expect(now[name] == fresh[name], "\(name) was written again")
    }
  }
}
