import Foundation
import WalrusCore

private func write(_ dir: String, _ name: String, _ text: String) {
  try? text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
}

private func read(_ dir: String, _ name: String) -> String {
  (try? String(contentsOfFile: dir + "/" + name, encoding: .utf8)) ?? ""
}

extension Result {
  fileprivate var ok: Bool { if case .success = self { return true } else { return false } }
}

func gitHunkPatchTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let original = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
  let edited = original.replacingOccurrences(of: "line 2\n", with: "line two\n")
    .replacingOccurrences(of: "line 28\n", with: "line twenty-eight\nextra\n")
  write(dir, "f.txt", original)
  write(dir, "other.txt", "o\n")
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])
  write(dir, "f.txt", edited)

  let raw = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.eq(Git.parseDiff(raw).hunks.count, 2)
  guard let top = Git.hunkPatch(raw, hunk: 0), let bottom = Git.hunkPatch(raw, hunk: 1) else {
    t.fail("hunkPatch")
    return
  }
  t.expect(top.hasPrefix("diff --git a/f.txt b/f.txt\n--- a/f.txt\n+++ b/f.txt\n@@ "), "file header kept")
  t.expect(top.contains("+line two") && !top.contains("twenty-eight"))
  t.expect(bottom.contains("+line twenty-eight") && !bottom.contains("line two"))
  t.eq(Git.parseDiff(bottom).hunks, [Git.parseDiff(raw).hunks[1]])
  t.eq(Git.hunkPatch(raw, hunk: 2), nil)
  t.eq(Git.hunkPatch(raw, hunk: -1), nil)
  t.eq(Git.hunkPatch("", hunk: 0), nil)

  // Stage the second hunk only.
  t.expect(Git.applyHunk(dir, patch: bottom, action: .stage).ok)
  var staged = Git.fileDiff(dir, path: "f.txt", staged: true)
  var unstaged = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.expect(staged.contains("+line twenty-eight") && !staged.contains("line two"))
  t.expect(unstaged.contains("+line two") && !unstaged.contains("twenty-eight"))
  t.eq(read(dir, "f.txt"), edited)  // staging leaves the file alone
  t.expect(!Git.applyHunk(dir, patch: bottom, action: .stage).ok, "already staged")

  // Unstage it again from the staged diff.
  guard let stagedHunk = Git.hunkPatch(staged, hunk: 0) else { t.fail("staged hunk"); return }
  t.expect(Git.applyHunk(dir, patch: stagedHunk, action: .unstage).ok)
  staged = Git.fileDiff(dir, path: "f.txt", staged: true)
  t.eq(staged, "")
  t.eq(read(dir, "f.txt"), edited)

  // A patch from a diff that has gone stale fails and changes nothing: the working tree
  // moved on under a discard, the index under a stage.
  let moved = edited.replacingOccurrences(of: "line twenty-eight", with: "line XXVIII")
  write(dir, "f.txt", moved)
  if case .failure(let e) = Git.applyHunk(dir, patch: bottom, action: .discard) {
    t.expect(e.message.contains("no longer matches"), e.message)
  } else {
    t.fail("stale discard applied")
  }
  t.eq(read(dir, "f.txt"), moved)
  try git(dir, ["add", "f.txt"])
  let index = try git(dir, ["rev-parse", ":f.txt"])
  if case .failure(let e) = Git.applyHunk(dir, patch: bottom, action: .stage) {
    t.expect(e.message.contains("no longer matches"), e.message)
  } else {
    t.fail("stale stage applied")
  }
  t.eq(try git(dir, ["rev-parse", ":f.txt"]), index)
  try git(dir, ["restore", "--staged", "f.txt"])
  write(dir, "f.txt", edited)

  // Discard the first hunk; the second stays in the working tree.
  t.expect(Git.applyHunk(dir, patch: top, action: .discard).ok)
  t.eq(read(dir, "f.txt"), edited.replacingOccurrences(of: "line two\n", with: "line 2\n"))
  unstaged = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.eq(Git.parseDiff(unstaged).hunks.count, 1)
  // The patch taken before the first hunk went away still fits the second.
  t.expect(Git.applyHunk(dir, patch: bottom, action: .discard).ok)
  t.eq(read(dir, "f.txt"), original)

  // CRLF line endings and a missing final newline survive the round trip.
  try git(dir, ["config", "core.autocrlf", "false"])
  write(dir, "crlf.txt", "a\r\nb\r\nc")
  try git(dir, ["add", "crlf.txt"])
  try git(dir, ["commit", "-q", "-m", "crlf"])
  write(dir, "crlf.txt", "a\r\nB\r\nc\r\nd")
  let crlf = Git.fileDiff(dir, path: "crlf.txt", staged: false)
  guard let crlfPatch = Git.hunkPatch(crlf, hunk: 0) else { t.fail("crlf patch"); return }
  t.eq(crlfPatch, crlf.components(separatedBy: "\n").filter { !$0.hasPrefix("index ") }.joined(separator: "\n"))
  t.expect(Git.applyHunk(dir, patch: crlfPatch, action: .stage).ok)
  t.eq(Git.fileDiff(dir, path: "crlf.txt", staged: false), "")
  try git(dir, ["commit", "-q", "-m", "crlf edit"])

  // Shapes a lone hunk can't express are refused.
  write(dir, "new.txt", "n\n")
  let untracked = Git.fileDiff(dir, change: GitFileChange(path: "new.txt", area: .untracked, status: "?"))
  t.expect(untracked.contains("+n"))
  t.eq(Git.hunkPatch(untracked, hunk: 0), nil)  // new file
  try git(dir, ["rm", "-q", "other.txt"])
  t.eq(Git.hunkPatch(Git.fileDiff(dir, path: "other.txt", staged: true), hunk: 0), nil)  // deleted file
  let twoFiles = raw + raw
  t.eq(Git.hunkPatch(twoFiles, hunk: 0), nil)  // two files
  t.eq(
    Git.hunkPatch(
      "diff --git a/x b/y\nsimilarity index 80%\nrename from x\nrename to y\n--- a/x\n+++ b/y\n@@ -1 +1 @@\n-a\n+b\n",
      hunk: 0), nil)  // rename
  t.eq(Git.hunkPatch("diff --git a/x b/x\nBinary files a/x and b/x differ\n", hunk: 0), nil)  // binary
  t.eq(
    Git.hunkPatch("diff --cc x\nindex 1,2..3\n--- a/x\n+++ b/x\n@@@ -1,1 -1,1 +1,1 @@@\n  a\n", hunk: 0), nil)  // combined
  // A mode change rides along with an edit; the hunk patch carries only the content.
  t.eq(
    Git.hunkPatch(
      "diff --git a/x b/x\nold mode 100644\nnew mode 100755\nindex 1..2\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n",
      hunk: 0),
    "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n")
  // Removed lines that look like headers stay inside their hunk.
  let tricky = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n--- old\n+++ new\n ctx\n@@ -9 +9 @@\n-a\n+b\n"
  t.eq(Git.hunkPatch(tricky, hunk: 0), "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n--- old\n+++ new\n ctx\n")
  t.eq(Git.hunkPatch(tricky, hunk: 1), "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -9 +9 @@\n-a\n+b\n")
  t.expect(!Git.applyHunk(dir + "/definitely-missing", patch: top, action: .stage).ok)
}
