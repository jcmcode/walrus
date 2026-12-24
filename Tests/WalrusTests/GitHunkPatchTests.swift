import Foundation
import WalrusCore

private func read(_ dir: String, _ name: String) -> String {
  (try? String(contentsOfFile: dir + "/" + name, encoding: .utf8)) ?? ""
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
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 1, action: .stage).isOK)
  var staged = Git.fileDiff(dir, path: "f.txt", staged: true)
  var unstaged = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.expect(staged.contains("+line twenty-eight") && !staged.contains("line two"))
  t.expect(unstaged.contains("+line two") && !unstaged.contains("twenty-eight"))
  t.eq(read(dir, "f.txt"), edited)  // staging leaves the file alone
  t.expect(!Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 1, action: .stage).isOK, "already staged")
  // The diff on show only picks the hunk: a hunk of some other file's diff is not applied here.
  t.expect(!Git.applyHunk(dir, path: "other.txt", shown: raw, hunk: 0, action: .stage).isOK, "wrong file")
  t.expect(!Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 5, action: .stage).isOK, "no such hunk")

  // Unstage it again from the staged diff.
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: staged, hunk: 0, action: .unstage).isOK)
  staged = Git.fileDiff(dir, path: "f.txt", staged: true)
  t.eq(staged, "")
  t.eq(read(dir, "f.txt"), edited)

  // A patch from a diff that has gone stale fails and changes nothing: the working tree
  // moved on under a discard, the index under a stage.
  let moved = edited.replacingOccurrences(of: "line twenty-eight", with: "line XXVIII")
  write(dir, "f.txt", moved)
  if case .failure(let e) = Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 1, action: .discard) {
    t.expect(e.message.contains("no longer matches"), e.message)
  } else {
    t.fail("stale discard applied")
  }
  t.eq(read(dir, "f.txt"), moved)
  try git(dir, ["add", "f.txt"])
  let index = try git(dir, ["rev-parse", ":f.txt"])
  if case .failure(let e) = Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 1, action: .stage) {
    t.expect(e.message.contains("no longer matches"), e.message)
  } else {
    t.fail("stale stage applied")
  }
  t.eq(try git(dir, ["rev-parse", ":f.txt"]), index)
  try git(dir, ["restore", "--staged", "f.txt"])
  write(dir, "f.txt", edited)

  // Discard the first hunk; the second stays in the working tree.
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 0, action: .discard).isOK)
  t.eq(read(dir, "f.txt"), edited.replacingOccurrences(of: "line two\n", with: "line 2\n"))
  unstaged = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.eq(Git.parseDiff(unstaged).hunks.count, 1)
  // The first hunk swapped one line for one, so the second is still where the old diff says.
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 1, action: .discard).isOK)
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
  t.expect(Git.applyHunk(dir, path: "crlf.txt", shown: crlf, hunk: 0, action: .stage).isOK)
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
  t.expect(!Git.applyHunk(dir + "/definitely-missing", path: "f.txt", shown: raw, hunk: 0, action: .stage).isOK)
  try gitHunkPlacementTests(t)
  try gitHunkPathTests(t)
  try gitHunkContextTests(t)
  try gitHunkDiscardRaceTests(t)
  try gitHunkDiscardInPlaceTests(t)
}

/// Discard is applied to the exact content its diff was read from and written only if the
/// file still is that content, so a writer racing it can't make Git undo an identical block
/// elsewhere in the file.
private func gitHunkDiscardRaceTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  func block(_ tag: String, _ mid: String) -> String {
    "ctx a\nctx b\nctx c\n\(mid)\nctx d\nctx e\nctx f\n" + (1...8).map { "\(tag) filler \($0)" }.joined(separator: "\n") + "\n"
  }
  let original = block("one", "old") + block("two", "old").replacingOccurrences(of: "two filler", with: "one filler")
  // Two hunks with identical bodies: the only difference is where they are.
  let edited = original.replacingOccurrences(of: "\nold\n", with: "\nnew\n")
  write(dir, "r.txt", original)
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])
  write(dir, "r.txt", edited)
  let raw = Git.fileDiff(dir, path: "r.txt", staged: false)
  t.eq(Git.parseDiff(raw).hunks.count, 2)

  // The agent drops the first block while the discard of that block is under way. Applied
  // to the file, the patch would find the second, identical block and undo that one.
  let racing = String(edited.dropFirst(block("one", "new").count))
  if case .failure(let e) = Git.applyHunk(
    dir, path: "r.txt", shown: raw, hunk: 0, action: .discard, beforeWrite: { write(dir, "r.txt", racing) })
  {
    t.expect(e.message.contains("no longer matches"), e.message)
  } else {
    t.fail("discarded into a file that changed underneath")
  }
  t.eq(read(dir, "r.txt"), racing)

  // Undisturbed, the same discard changes the first block only, and keeps the file's mode.
  write(dir, "r.txt", original)  // update-index reads the file too
  try git(dir, ["update-index", "--chmod=+x", "r.txt"])
  try git(dir, ["commit", "-q", "-m", "exec"])
  write(dir, "r.txt", edited)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/r.txt")
  let undisturbed = Git.applyHunk(dir, path: "r.txt", shown: raw, hunk: 0, action: .discard, beforeWrite: {})
  t.expect(undisturbed.isOK, "\(undisturbed)")
  t.eq(read(dir, "r.txt"), block("one", "old") + String(edited.dropFirst(block("one", "new").count)))
  let mode = (try FileManager.default.attributesOfItem(atPath: dir + "/r.txt")[.posixPermissions] as? NSNumber)?.intValue
  t.eq(mode.map { $0 & 0o100 }, 0o100)

  // Line-ending conversion goes through Git both ways: a CRLF working copy of an LF blob.
  try git(dir, ["config", "core.autocrlf", "true"])
  write(dir, "w.txt", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n")
  try git(dir, ["add", "w.txt"])
  try git(dir, ["commit", "-q", "-m", "lf"])
  write(dir, "w.txt", "a\r\nB\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh\r\ni\r\nj\r\nK\r\nl\r\n")
  let crlf = Git.fileDiff(dir, path: "w.txt", staged: false)
  t.eq(Git.parseDiff(crlf).hunks.count, 2)
  t.expect(Git.applyHunk(dir, path: "w.txt", shown: crlf, hunk: 1, action: .discard).isOK)
  t.eq(read(dir, "w.txt"), "a\r\nB\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh\r\ni\r\nj\r\nk\r\nl\r\n")
}

/// `diff.context=0` must not reach the hunk buttons. A hunk with no context after it is one
/// `git apply` anchors to the end of the file, so an insertion in the middle would be staged
/// at the end and a discard could undo the last matching line instead of the one on show.
private func gitHunkContextTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let original = "a\nb\nc\nd\ne\nf\ng\nh\ni\nsame\n"
  write(dir, "f.txt", original)
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])
  try git(dir, ["config", "diff.context", "0"])
  try git(dir, ["config", "diff.interHunkContext", "50"])

  // An insertion in the middle is staged in the middle.
  let inserted = original.replacingOccurrences(of: "b\n", with: "b\nNEW\n")
  write(dir, "f.txt", inserted)
  var raw = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.expect(raw.contains("\n a\n b\n+NEW\n c\n d\n e\n"), "three lines of context whatever the config: \(raw)")
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 0, action: .stage).isOK)
  t.eq(try git(dir, ["show", ":f.txt"]), inserted)
  // The staged side is read with the same shape, and unstaging puts the index back.
  raw = Git.fileDiff(dir, path: "f.txt", staged: true)
  t.expect(raw.contains("\n b\n+NEW\n c\n"))
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 0, action: .unstage).isOK)
  t.eq(try git(dir, ["show", ":f.txt"]), original)

  // An edit in the middle whose new text is also the file's last line: Discard undoes the
  // edit, not the last line.
  let edited = original.replacingOccurrences(of: "\ne\n", with: "\nsame\n")
  write(dir, "f.txt", edited)
  raw = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 0, action: .discard).isOK)
  t.eq(read(dir, "f.txt"), original)

  // Two edits six lines apart stay two hunks (`diff.interHunkContext` would join them),
  // and each is discarded on its own.
  let twice = original.replacingOccurrences(of: "a\n", with: "A\n").replacingOccurrences(of: "i\n", with: "I\n")
  write(dir, "f.txt", twice)
  raw = Git.fileDiff(dir, path: "f.txt", staged: false)
  t.eq(Git.parseDiff(raw).hunks.count, 2)
  t.expect(Git.applyHunk(dir, path: "f.txt", shown: raw, hunk: 1, action: .discard).isOK)
  t.eq(read(dir, "f.txt"), original.replacingOccurrences(of: "a\n", with: "A\n"))

  // A zero-context diff from anywhere else is not what is applied: the hunk is looked up
  // in a diff read with context, where it doesn't exist.
  write(dir, "f.txt", edited)
  let zero = try git(dir, ["diff", "--no-ext-diff", "-U0", "--", "f.txt"])
  t.expect(zero.contains("@@ -5 +5 @@"), zero)
  t.expect(!Git.applyHunk(dir, path: "f.txt", shown: zero, hunk: 0, action: .discard).isOK)
  t.eq(read(dir, "f.txt"), edited)
}

/// A hunk applied without the hunks before it, in a file where the same block repeats.
private func gitHunkPlacementTests(_ t: T) throws {
  t.eq(Git.standaloneHeader("@@ -25,7 +33,7 @@ func x()", for: .stage), "@@ -25,7 +25,7 @@ func x()")
  t.eq(Git.standaloneHeader("@@ -25,7 +33,7 @@ func x()", for: .unstage), "@@ -33,7 +33,7 @@ func x()")
  t.eq(Git.standaloneHeader("@@ -25,7 +33,7 @@", for: .discard), "@@ -33,7 +33,7 @@")
  t.eq(Git.standaloneHeader("@@ -9 +12 @@", for: .stage), "@@ -9 +9 @@")
  // An empty side names the line before it.
  t.eq(Git.standaloneHeader("@@ -5,0 +9,2 @@", for: .stage), "@@ -5,0 +6,2 @@")
  t.eq(Git.standaloneHeader("@@ -5,0 +9,2 @@", for: .discard), "@@ -8,0 +9,2 @@")
  t.eq(Git.standaloneHeader("@@ -5,2 +8,0 @@", for: .stage), "@@ -5,2 +4,0 @@")
  t.eq(Git.standaloneHeader("@@ -5,2 +8,0 @@", for: .unstage), "@@ -9,2 +8,0 @@")
  t.eq(Git.standaloneHeader("@@ -0,0 +1,3 @@", for: .discard), "@@ -0,0 +1,3 @@")
  t.eq(Git.standaloneHeader("@@ nonsense", for: .stage), nil)
  t.eq(Git.standaloneHeader("@@ -a,1 +2,1 @@", for: .stage), nil)

  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  // Eight identical blocks of eight lines. The edit adds eight lines on top, which shifts
  // everything below by exactly one block, and makes the same change in blocks 3 and 4.
  let block = ["a", "b", "c", "d", "e", "f", "g", "h"]
  func file(top: Bool, changed: Set<Int>) -> String {
    var lines = top ? (1...8).map { "new \($0)" } : []
    for k in 1...8 { lines += changed.contains(k) ? block.map { $0 == "d" ? "D" : $0 } : block }
    return lines.joined(separator: "\n") + "\n"
  }
  let original = file(top: false, changed: [])
  let edited = file(top: true, changed: [3, 4])
  write(dir, "p.txt", original)
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])
  write(dir, "p.txt", edited)
  let raw = Git.fileDiff(dir, path: "p.txt", staged: false)
  t.eq(Git.parseDiff(raw).hunks.count, 3)
  t.expect(Git.hunkPatch(raw, hunk: 2)?.contains("\n@@ -25,7 +33,7 @@") == true, "as Git printed it")
  t.expect(Git.hunkPatch(raw, hunk: 2, for: .stage)?.contains("\n@@ -25,7 +25,7 @@") == true)
  t.expect(Git.hunkPatch(raw, hunk: 2, for: .discard)?.contains("\n@@ -33,7 +33,7 @@") == true)

  // Stage the last hunk alone: block 4 changes in the index, not block 5 one shift further down.
  t.expect(Git.applyHunk(dir, path: "p.txt", shown: raw, hunk: 2, action: .stage).isOK)
  t.eq(try git(dir, ["show", ":p.txt"]), file(top: false, changed: [4]))
  t.eq(read(dir, "p.txt"), edited)
  try git(dir, ["reset", "-q"])

  // Unstage it alone from a fully staged file: block 3 keeps its change.
  try git(dir, ["add", "p.txt"])
  let staged = Git.fileDiff(dir, path: "p.txt", staged: true)
  t.expect(Git.applyHunk(dir, path: "p.txt", shown: staged, hunk: 2, action: .unstage).isOK)
  t.eq(try git(dir, ["show", ":p.txt"]), file(top: true, changed: [3]))
  t.eq(read(dir, "p.txt"), edited)
  try git(dir, ["reset", "-q"])

  // A discard confirmation that sat open while the file changed: the same edit now sits one
  // block further down, with the same lines around it. It is a different hunk and is refused.
  let elsewhere = file(top: true, changed: [3, 5])
  write(dir, "p.txt", elsewhere)
  if case .failure(let e) = Git.applyHunk(dir, path: "p.txt", shown: raw, hunk: 2, action: .discard) {
    t.expect(e.message.contains("no longer matches"), e.message)
  } else {
    t.fail("stale discard hit another block")
  }
  t.eq(read(dir, "p.txt"), elsewhere)

  // Discard the last hunk alone: block 4 goes back, block 3 and the new lines stay.
  write(dir, "p.txt", edited)
  t.expect(Git.applyHunk(dir, path: "p.txt", shown: raw, hunk: 2, action: .discard).isOK)
  t.eq(read(dir, "p.txt"), file(top: true, changed: [3]))
  t.eq(try git(dir, ["show", ":p.txt"]), original)
}

/// The patch must land on the selected file whatever the config and the file's bytes are.
private func gitHunkPathTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try FileManager.default.createDirectory(atPath: dir + "/Sources", withIntermediateDirectories: true)
  let names = ["Sources/config", "config", "sp ace.txt", "q\"uo\tte.txt", "latin.txt"]
  for name in names { write(dir, name, "one\ntwo\nthree\n") }
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])

  // With `diff.noprefix` a patch for Sources/config names `Sources/config`, and `git apply`
  // strips the first component: it would land on the identical root-level `config`.
  var committed = "one\ntwo\nthree\n"
  for (key, action) in [("diff.noprefix", HunkAction.stage), ("diff.mnemonicPrefix", .discard)] {
    try git(dir, ["config", key, "true"])
    let edit = "one\n\(key)\nthree\n"
    write(dir, "Sources/config", edit)
    let raw = Git.fileDiff(dir, path: "Sources/config", staged: false)
    t.expect(raw.hasPrefix("diff --git a/Sources/config b/Sources/config\n"), "\(key): \(raw.prefix(60))")
    t.expect(Git.applyHunk(dir, path: "Sources/config", shown: raw, hunk: 0, action: action).isOK, key)
    if action == .stage {
      t.eq(try git(dir, ["diff", "--cached", "--name-only"]), "Sources/config\n")
      try git(dir, ["commit", "-q", "-m", "two"])
      committed = edit
    }
    t.eq(read(dir, "Sources/config"), committed)
    t.eq(read(dir, "config"), "one\ntwo\nthree\n")
    t.eq(try git(dir, ["status", "--porcelain"]), "")
    try git(dir, ["config", "--unset", key])
  }

  // Names Git writes with a trailing tab or in C quotes still check out as the selected file.
  for name in ["sp ace.txt", "q\"uo\tte.txt"] {
    write(dir, name, "one\nTWO\nthree\n")
    let raw = Git.fileDiff(dir, path: name, staged: false)
    t.expect(Git.patchPaths(raw).map { $0.new == Array("b/\(name)".utf8) } == true, "decoded \(name)")
    t.expect(Git.applyHunk(dir, path: name, shown: raw, hunk: 0, action: .stage).isOK, name)
  }
  t.eq(try git(dir, ["diff", "--name-only"]), "")
  let quoted = "diff --git \"a/q\\303\\251\" \"b/x\\\\y\"\n--- \"a/q\\303\\251\"\n+++ \"b/x\\\\y\"\n@@ -1 +1 @@\n-a\n+b\n"
  t.eq(Git.patchPaths(quoted)?.old, Array("a/qé".utf8))
  t.eq(Git.patchPaths(quoted)?.new, Array("b/x\\y".utf8))
  t.expect(Git.patchPaths("diff --git a/x b/x\n--- \"a/x\\q\"\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n") == nil, "bad escape")

  // A Latin-1 byte is not UTF-8. Reading the diff as text turns it into U+FFFD, and a patch
  // made from that text would put U+FFFD in the index. No hunk patch is made for such a file.
  try git(dir, ["commit", "-q", "-am", "names"])
  let latin = Data("one\ncaf".utf8) + Data([0xE9]) + Data("\nthree\n".utf8)
  try latin.write(to: URL(fileURLWithPath: dir + "/latin.txt"))
  let latinChange = GitFileChange(path: "latin.txt", area: .unstaged, status: "M")
  let raw = Git.fileDiff(dir, path: "latin.txt", staged: false)
  t.expect(raw.contains("+caf"), "shown as text")
  t.expect(!Git.fileDiffChecked(dir, change: latinChange).exact, "the text is not the file's bytes")
  t.expect(!Git.applyHunk(dir, path: "latin.txt", shown: raw, hunk: 0, action: .stage).isOK)
  // Even when the diff on show is clean text, the one read at apply time is checked too.
  let clean = raw.replacingOccurrences(of: "\u{FFFD}", with: "e")
  t.expect(Git.hunkPatch(clean, hunk: 0) != nil)
  t.expect(!Git.applyHunk(dir, path: "latin.txt", shown: clean, hunk: 0, action: .stage).isOK)
  t.eq(try git(dir, ["diff", "--cached", "--name-only"]), "")
  t.eq(try Data(contentsOf: URL(fileURLWithPath: dir + "/latin.txt")), latin)

  // A valid UTF-8 file that really contains U+FFFD (a Unicode fixture) is ordinary text:
  // its hunks are offered and applied byte for byte.
  let fixture = "one\ncaf\u{FFFD}\nthree\n"
  write(dir, "latin.txt", fixture)
  let valid = Git.fileDiffChecked(dir, change: latinChange)
  t.expect(valid.exact && valid.text.contains("+caf\u{FFFD}"))
  t.expect(Git.applyHunk(dir, path: "latin.txt", shown: valid.text, hunk: 0, action: .stage).isOK)
  t.eq(try git(dir, ["show", ":latin.txt"]), fixture)
  // The earlier, inexact text names a hunk that looks the same. It is applied from the
  // bytes read now, which are valid, so nothing can be corrupted by it.
  try git(dir, ["reset", "-q", "--", "latin.txt"])
  t.expect(Git.applyHunk(dir, path: "latin.txt", shown: raw, hunk: 0, action: .stage).isOK)
  t.eq(try git(dir, ["show", ":latin.txt"]), fixture)
}

/// Discard changes only the hunk's bytes, in the file itself: other lines keep their
/// endings, the file keeps its mode and inode, no smudge filter runs, and nothing is added
/// to the object database. A filter that changes more than line endings is refused.
private func gitHunkDiscardInPlaceTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let fm = FileManager.default
  func bytes(_ name: String) -> String {
    String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: dir + "/" + name))) ?? Data(), as: UTF8.self)
  }
  func objects() -> String {
    // Loose and packed counts; a discard writes neither.
    (try? git(dir, ["count-objects", "-v"]))?.split(separator: "\n")
      .filter { $0.hasPrefix("count:") || $0.hasPrefix("in-pack:") }.joined(separator: " ") ?? ""
  }
  func inode(_ name: String) -> Int? {
    (try? fm.attributesOfItem(atPath: dir + "/" + name)[.systemFileNumber] as? NSNumber)?.intValue
  }
  let lines = (1...14).map { "line \($0)" }
  func ending(_ ls: [String]) -> String { ls.enumerated().map { i, l in i % 3 == 0 ? l + "\r\n" : l + "\n" }.joined() }
  let base = ending(lines)
  write(dir, "m.txt", base)
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])

  // Mixed endings committed as they are (no conversion): the CR LF lines outside the hunk
  // stay CR LF, a 0600 file stays 0600 and the same inode, and the object database doesn't grow.
  var edited = lines
  edited[1] = "line two"
  edited[11] = "line twelve"
  let mixed = ending(edited)
  write(dir, "m.txt", mixed)
  try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dir + "/m.txt")
  let ino = inode("m.txt")
  var shown = Git.fileDiff(dir, path: "m.txt", staged: false)
  t.eq(Git.parseDiff(shown).hunks.count, 2)
  var count = objects()
  var r = Git.applyHunk(dir, path: "m.txt", shown: shown, hunk: 1, action: .discard)
  t.expect(r.isOK, "\(r)")
  t.eq(bytes("m.txt"), mixed.replacingOccurrences(of: "line twelve\n", with: "line 12\n"))
  let mode = (try fm.attributesOfItem(atPath: dir + "/m.txt")[.posixPermissions] as? NSNumber)?.intValue
  t.eq(mode, 0o600)
  t.eq(inode("m.txt"), ino)
  t.eq(objects(), count)
  // A refused discard (the hunk is gone) writes nothing either.
  r = Git.applyHunk(dir, path: "m.txt", shown: shown, hunk: 1, action: .discard)
  t.expect(!r.isOK)
  t.eq(objects(), count)

  // `text eol=lf` over an LF blob: Git cleans every CR LF, and the hunk is still found and
  // reversed with the other lines' endings left as they were.
  write(dir, "m.txt", lines.joined(separator: "\n") + "\n")
  try git(dir, ["commit", "-q", "-am", "lf"])
  try "m.txt text eol=lf\n".write(toFile: dir + "/.gitattributes", atomically: true, encoding: .utf8)
  write(dir, "m.txt", mixed)
  shown = Git.fileDiff(dir, path: "m.txt", staged: false)
  t.eq(Git.parseDiff(shown).hunks.count, 2)
  count = objects()
  r = Git.applyHunk(dir, path: "m.txt", shown: shown, hunk: 0, action: .discard)
  t.expect(r.isOK, "\(r)")
  t.eq(bytes("m.txt"), mixed.replacingOccurrences(of: "line two\n", with: "line 2\n"))
  t.eq(objects(), count)

  // A required smudge filter that fails: nothing goes through it, so the file is not lost.
  try "m.txt filter=broken\n".write(toFile: dir + "/.gitattributes", atomically: true, encoding: .utf8)
  try git(dir, ["config", "filter.broken.clean", "cat"])
  try git(dir, ["config", "filter.broken.smudge", "false"])
  try git(dir, ["config", "filter.broken.required", "true"])
  let lfEdited = edited.joined(separator: "\n") + "\n"
  write(dir, "m.txt", lfEdited)
  shown = Git.fileDiff(dir, path: "m.txt", staged: false)
  t.eq(Git.parseDiff(shown).hunks.count, 2)
  r = Git.applyHunk(dir, path: "m.txt", shown: shown, hunk: 0, action: .discard)
  t.expect(r.isOK, "\(r)")
  t.eq(bytes("m.txt"), lfEdited.replacingOccurrences(of: "line two\n", with: "line 2\n"))

  // A clean filter that rewrites content can't be mapped line for line: refused, untouched.
  try git(dir, ["config", "filter.broken.clean", "sed s/line/LINE/"])
  write(dir, "m.txt", mixed)
  shown = Git.fileDiff(dir, path: "m.txt", staged: false)
  r = Git.applyHunk(dir, path: "m.txt", shown: shown, hunk: 0, action: .discard)
  if case .failure(let e) = r { t.expect(e.message.contains("filter"), e.message) } else { t.fail("discarded through a lossy filter") }
  t.eq(bytes("m.txt"), mixed)
  try fm.removeItem(atPath: dir + "/.gitattributes")

  // A write that fails partway (the file-size limit stands in for a full disk) leaves the
  // file as it was, not half old and half new, and no saved copy behind.
  let longLines = (1...8).map { "a long line number \($0) of the committed text" }
  write(dir, "h.txt", longLines.joined(separator: "\n") + "\n")
  try git(dir, ["add", "h.txt"])
  try git(dir, ["commit", "-q", "-m", "long"])
  var shortened = longLines
  shortened[3] = "short"
  let shortText = shortened.joined(separator: "\n") + "\n"
  write(dir, "h.txt", shortText)
  shown = Git.fileDiff(dir, path: "h.txt", staged: false)
  var limit = rlimit()
  getrlimit(RLIMIT_FSIZE, &limit)
  let saved = limit
  signal(SIGXFSZ, SIG_IGN)
  r = Git.applyHunk(dir, path: "h.txt", shown: shown, hunk: 0, action: .discard, beforeWrite: {
    var small = saved
    small.rlim_cur = rlim_t(shortText.utf8.count + 4)
    setrlimit(RLIMIT_FSIZE, &small)
  })
  var restored = saved
  setrlimit(RLIMIT_FSIZE, &restored)
  signal(SIGXFSZ, SIG_DFL)
  if case .failure(let e) = r { t.expect(e.message.contains("left as it was"), e.message) } else { t.fail("wrote past the limit") }
  t.eq(bytes("h.txt"), shortText)
  t.eq(try fm.contentsOfDirectory(atPath: dir).filter { $0.contains("walrus-discard") }, [])
  // Another program saves the file in place while the copy is being made: its save stays,
  // nothing is discarded, and no copy is left.
  let inPlace = shortText.replacingOccurrences(of: "short", with: "saved meanwhile")
  r = Git.applyHunk(dir, path: "h.txt", shown: shown, hunk: 0, action: .discard, afterBackup: {
    if let h = FileHandle(forUpdatingAtPath: dir + "/h.txt") {
      h.truncateFile(atOffset: 0)
      h.write(Data(inPlace.utf8))
      h.closeFile()
    }
  })
  if case .failure(let e) = r { t.expect(e.message.contains("no longer matches"), e.message) } else { t.fail("overwrote an in-place save") }
  t.eq(bytes("h.txt"), inPlace)
  t.eq(try fm.contentsOfDirectory(atPath: dir).filter { $0.contains("walrus-discard") }, [])
  write(dir, "h.txt", shortText)
  // A file with another hard link: discarding in place would change both names. Refused.
  try fm.linkItem(atPath: dir + "/h.txt", toPath: dir + "/h-link.txt")
  r = Git.applyHunk(dir, path: "h.txt", shown: shown, hunk: 0, action: .discard)
  if case .failure(let e) = r { t.expect(e.message.contains("hard links"), e.message) } else { t.fail("rewrote a hard-linked file") }
  t.eq(bytes("h-link.txt"), shortText)
  try fm.removeItem(atPath: dir + "/h-link.txt")
  r = Git.applyHunk(dir, path: "h.txt", shown: shown, hunk: 0, action: .discard)
  t.expect(r.isOK, "\(r)")
  t.eq(bytes("h.txt"), longLines.joined(separator: "\n") + "\n")

  // The splice on its own: only the hunk's bytes move, at the line the header names.
  let file = Array("a\r\nb\nX\r\nd\n".utf8)
  let hunk = ["@@ -1,4 +1,4 @@", " a", " b", "-c", "+X", " d"].map { Array($0.utf8) }
  t.eq(Git.reversedHunk(file, hunk: hunk, mapping: .exact), nil)  // " a" is "a\r" on disk
  t.eq(Git.reversedHunk(file, hunk: hunk, mapping: .crlf).map { String(decoding: $0, as: UTF8.self) }, "a\r\nb\nc\r\nd\n")
  let moved = ["@@ -2,3 +2,3 @@", " b", "-c", "+X", " d"].map { Array($0.utf8) }
  t.eq(Git.reversedHunk(file, hunk: moved, mapping: .crlf).map { String(decoding: $0, as: UTF8.self) }, "a\r\nb\nc\r\nd\n")
  let wrongLine = ["@@ -1,3 +1,3 @@", " b", "-c", "+X", " d"].map { Array($0.utf8) }
  t.eq(Git.reversedHunk(file, hunk: wrongLine, mapping: .crlf), nil)
  let block = ["@@ -1,4 +1,3 @@", " a", "-b", "-c", "-d", "+x", "+y"].map { Array($0.utf8) }
  let restoredBlock = Git.reversedHunk(Array("a\r\nx\ny\r\n".utf8), hunk: block, mapping: .crlf)
  t.eq(restoredBlock, Array("a\r\nb\nc\r\nd\r\n".utf8))
  let overflow = ["@@ -1 +2,\(Int.max) @@", " a"].map { Array($0.utf8) }
  t.eq(Git.reversedHunk(file, hunk: overflow, mapping: .exact), nil)
  t.eq(Git.standaloneHeader("@@ -\(Int.max),0 +1 @@", for: .stage), nil)
  let noEOL = ["@@ -1,2 +1,2 @@", " a", "-b", "\\ No newline at end of file", "+b"].map { Array($0.utf8) }
  t.eq(Git.reversedHunk(Array("a\nb\n".utf8), hunk: noEOL, mapping: .exact).map { String(decoding: $0, as: UTF8.self) }, "a\nb")

  // `GIT_DIFF_OPTS=--unified=0` in Walrus's environment doesn't reach the hunk diffs.
  write(dir, "m.txt", edited.joined(separator: "\n") + "\n")
  let env = Shell.gitEnvironment(Shell.environment.merging(["GIT_DIFF_OPTS": "--unified=0", "GIT_EXTERNAL_DIFF": "false"]) { $1 })
  t.eq(env["GIT_DIFF_OPTS"], nil)
  t.eq(env["GIT_EXTERNAL_DIFF"], nil)
  t.eq(Shell.gitEnvironment(["GIT_CONFIG_KEY_0": "diff.context", "GIT_CONFIG_COUNT": "1", "HOME": "/h"]), ["HOME": "/h"])
  let zero = Shell.runBytes(
    ["git", "-C", dir, "diff"] + Git.patchShapeFlags + ["--", "m.txt"],
    env: Shell.environment.merging(["GIT_DIFF_OPTS": "--unified=0"]) { $1 })
  let pinned = Shell.runBytes(
    ["git", "-C", dir, "diff"] + Git.patchShapeFlags + ["--", "m.txt"],
    env: Shell.gitEnvironment(Shell.environment.merging(["GIT_DIFF_OPTS": "--unified=0"]) { $1 }))
  t.expect(zero.result.stdout.contains("@@ -2 +2 @@"), "the variable does override --unified=3: \(zero.result.stdout)")
  t.expect(pinned.result.stdout.contains("@@ -1,5 +1,5 @@"), pinned.result.stdout)
}
