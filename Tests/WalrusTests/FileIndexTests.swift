import Foundation
import WalrusCore

func fileIndexTests(_ t: T) throws {
  let initialPaths = ["a.swift", "foo/b.swift", "c.swift"]
  t.eq(FileIndex.matches(initialPaths, query: "", limit: 2, showInitial: true).map(\.path), ["a.swift", "foo/b.swift"])
  t.eq(FileIndex.matches(initialPaths, query: "fb", limit: 8).map(\.path), ["foo/b.swift"])
  try withDirectory("paths") { dir in
    let tracked = "雪\t\"quoted\"\\name\nend.txt"
    let untracked = "sub/\u{301}new\r\nfile.txt"
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
    for name in [tracked, untracked, "ignored"] {
      try "hello".write(to: dir.appendingPathComponent(name), atomically: false, encoding: .utf8)
    }
    let plain = FileIndex.list(cwd: dir.path)
    t.eq(Set(plain), [tracked, untracked, "ignored"])
    t.eq(FileIndex.list(cwd: dir.path, limit: 1).count, 1)
    t.eq(FileIndex.list(cwd: dir.path, limit: 0), [])
    t.eq(FileIndex.list(cwd: dir.path, limit: -1), [])

    try git(dir, "init", "-q")
    try "ignored\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: false, encoding: .utf8)
    try git(dir, "add", "--", tracked, ".gitignore")
    let indexed = FileIndex.list(cwd: dir.path)
    t.eq(Set(indexed), [tracked, untracked, ".gitignore"])
    t.expect(indexed.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) })
    for limit in [0, 1, indexed.count, indexed.count + 1] {
      t.eq(FileIndex.list(cwd: dir.path, limit: limit), Array(indexed.prefix(limit)))
    }
    t.eq(FileIndex.list(cwd: dir.path, limit: Int.min), [])
    let sub = dir.appendingPathComponent("sub")
    t.eq(FileIndex.list(cwd: sub.path), ["\u{301}new\r\nfile.txt"])
    t.eq(FileTree.build(indexed).first?.children.first?.path, untracked)
    t.eq(FileTree.ancestors(untracked), ["sub"])
    t.eq(FileReference.relativePath(of: dir.appendingPathComponent(untracked), inside: sub),
      "\u{301}new\r\nfile.txt")
  }
  // git failing inside a repository surfaces a reason and never falls back to a walk.
  try withDirectory("broken-git") { dir in
    try "SECRET=1".write(to: dir.appendingPathComponent(".env"), atomically: false, encoding: .utf8)
    try "not a gitfile".write(to: dir.appendingPathComponent(".git"), atomically: false, encoding: .utf8)
    let broken = FileIndex.listing(cwd: dir.path)
    t.eq(broken.files, [])
    t.expect(broken.error?.hasPrefix("Couldn't list files: ") == true, "error surfaced: \(broken.error ?? "nil")")
    t.eq(FileIndex.list(cwd: dir.path), [])
  }
  try withDirectory("plain-listing") { dir in
    try "x".write(to: dir.appendingPathComponent("a.txt"), atomically: false, encoding: .utf8)
    t.eq(FileIndex.listing(cwd: dir.path), FileIndex.Listing(files: ["a.txt"], error: nil))
  }
  t.eq(FileIndex.failureMessage(Shell.Result(status: 124, stdout: "", stderr: "")), "Listing files timed out")
  t.eq(FileIndex.failureMessage(Shell.Result(status: 128, stdout: "", stderr: "\nfatal: bad index\nmore\n")),
    "Couldn't list files: fatal: bad index")
  t.eq(FileIndex.failureMessage(Shell.Result(status: 1, stdout: "", stderr: "")),
    "Couldn't list files: git exited with status 1")
  t.eq(FileIndex.score("Éb", "dir/e\u{301}B"), 9)
  t.eq(FileIndex.score("ab", "Ab/file"), 5)
  t.eq(FileIndex.score("z", "abcdefghijklmnopqrst/z"), 2)
  t.eq(FileIndex.score("aa", "a"), nil)
  t.eq(FileTree.filter(["a"], query: "a", limit: -1), [])
  let paths = (0..<200).map { "sources/\($0)/Feature.swift" } + ["sf", "sF", "SF"]
  let sorted = paths.compactMap { path in FileIndex.score("sf", path).map { (path, $0) } }
    .sorted { $0.1 > $1.1 }.map(\.0)
  for limit in [1, 2, 8, 80, Int.max] {
    t.eq(FileTree.filter(paths, query: "sf", limit: limit), Array(sorted.prefix(limit)))
  }
}

func gitLiteralPathsTests(_ t: T) throws {
  try withDirectory("paths") { parent in
    let dir = parent.appendingPathComponent("repo\nend \r")
    let sub = dir.appendingPathComponent("sub")
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    try git(dir, "init", "-q")
    let root = Git.topLevel(sub.path)
    t.eq(root.map { URL(fileURLWithPath: $0).lastPathComponent }, dir.lastPathComponent)
    t.eq(Git.worktrees(sub.path).first?.path, root)

    func write(_ name: String, _ contents: String) throws {
      try contents.write(to: dir.appendingPathComponent(name), atomically: false, encoding: .utf8)
    }
    let original = "\u{301}old\t雪\\name\n[1]"
    let destination = ":(glob)*.txt"
    try write(original, "rename me\n")
    try write("other.txt", "other\n")
    try git(dir, "add", "-A")
    try git(dir, "commit", "-qm", "baseline")
    try write("other.txt", "sibling edit\n")
    try write("-", "dash file\n")
    try write("sub/file", "nested\n")
    let combining = "\u{301}untracked"
    try write(combining, "combining\n")
    let changes = Git.changedFiles(sub.path)
    t.expect(changes.contains(GitFileChange(path: "sub/file", area: .untracked, status: "?")))
    t.expect(changes.contains(GitFileChange(path: combining, area: .untracked, status: "?")))
    try Git.discard(sub.path, path: combining, untracked: true).get()
    t.expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(combining).path))
    let dash = GitFileChange(path: "-", area: .untracked, status: "?")
    t.expect(Git.fileDiff(sub.path, change: dash).contains("+dash file"))
    t.expect(Git.diffForCommitMessage(sub.path).contains("+dash file"))

    try FileManager.default.moveItem(at: dir.appendingPathComponent(original),
      to: dir.appendingPathComponent(destination))
    try git(dir, "add", "-N", "--", destination)
    let rename = GitFileChange(path: destination, origPath: original, area: .unstaged, status: "R")
    t.expect(Git.changedFiles(sub.path).contains(rename))
    let diff = Git.fileDiff(sub.path, change: rename)
    t.expect(diff.contains("rename from"))
    t.expect(!diff.contains("sibling edit"))
    try Git.discard(sub.path, path: rename.path, untracked: false, renamedFrom: rename.renamedFrom).get()
    let originalFile = dir.appendingPathComponent(original)
    t.eq(try String(contentsOf: originalFile, encoding: .utf8), "rename me\n")
    // Reapply the move and stage it using the same pair of literal paths.
    try FileManager.default.removeItem(at: originalFile)
    try write(destination, "rename me\n")
    try Git.stage(sub.path, path: rename.path, renamedFrom: rename.renamedFrom).get()
    t.eq(Git.numstat(sub.path, staged: true), [destination: [0, 0]])
    try Git.unstage(sub.path, path: rename.path, origPath: rename.renamedFrom).get()
    t.eq(Git.numstat(sub.path, staged: true), [:])
    try Git.discard(sub.path, path: original, untracked: false).get()
    t.eq(try String(contentsOf: dir.appendingPathComponent(original), encoding: .utf8), "rename me\n")

    // A copy's source can have a separate staged edit.
    try git(dir, "config", "status.renames", "copies")
    try write(original, "source edit\n")
    try git(dir, "add", "--", original, destination)
    let copy = GitFileChange(path: destination, origPath: original, area: .staged, status: "C")
    t.expect(Git.changedFiles(dir.path).contains(copy))
    let copyDiff = Git.fileDiff(dir.path, change: copy)
    t.expect(copyDiff.contains("copy from"))
    t.expect(!copyDiff.contains("source edit"))
    try Git.unstage(dir.path, path: copy.path, origPath: copy.renamedFrom).get()
    t.eq(Git.numstat(dir.path, staged: true), [original: [1, 1]])
    t.eq(try String(contentsOf: dir.appendingPathComponent("other.txt"), encoding: .utf8), "sibling edit\n")
  }
}

func gitUntrackedDiscardTests(_ t: T) throws {
  try withDirectory("paths") { parent in
    let fm = FileManager.default
    let repo = parent.appendingPathComponent("repo")
    let selected = "group[1]"
    let nested = repo.appendingPathComponent(selected + "/nested")
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    try fm.createDirectory(at: repo.appendingPathComponent("group1"), withIntermediateDirectories: true)
    try git(repo, "init", "-q")
    try git(nested, "init", "-q")
    func write(_ path: String, _ text: String) throws {
      try text.write(to: repo.appendingPathComponent(path), atomically: false, encoding: .utf8)
    }
    func read(_ path: String) throws -> String {
      try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
    }
    try write(".gitignore", "*.ignored\n")
    try git(repo, "add", "--", ".gitignore")
    try write("late", "staged content")
    guard let stale = Git.changedFiles(repo.path).first(where: { $0.path == "late" && $0.area == .untracked }) else {
      t.fail("expected an untracked row before staging")
      return
    }
    try git(repo, "add", "--", stale.path)
    try write(stale.path, "working copy edited after staging")
    try Git.discard(repo.path, path: stale.path, untracked: true).get()
    t.eq(try read(stale.path), "working copy edited after staging")
    t.eq(Shell.run(["git", "-C", repo.path, "show", ":late"]).stdout, "staged content")

    try write(selected + "/visible", "remove")
    try write(selected + "/keep.ignored", "ignored sibling")
    try write(selected + "/nested/local", "nested work")
    try write("group1/visible", "outside the literal selection")
    try Git.discard(repo.path, path: selected + "/", untracked: true).get()
    t.expect(!fm.fileExists(atPath: repo.appendingPathComponent(selected + "/visible").path))
    t.eq(try read(selected + "/keep.ignored"), "ignored sibling")
    t.expect(fm.fileExists(atPath: nested.appendingPathComponent(".git").path))
    t.eq(try read(selected + "/nested/local"), "nested work")
    t.eq(try read("group1/visible"), "outside the literal selection")

    let outside = parent.appendingPathComponent("outside")
    try "outside".write(to: outside, atomically: false, encoding: .utf8)
    for path in ["", ".", "./", "././", selected + "/..", "group1/../.", "/", repo.path, "../outside", ".\0suffix"] {
      t.expect((try? Git.discard(repo.path, path: path, untracked: true).get()) == nil,
        "expected rejection for \(path.debugDescription)")
    }
    t.eq(try read("group1/visible"), "outside the literal selection")
    t.eq(try String(contentsOf: outside, encoding: .utf8), "outside")
  }
}
