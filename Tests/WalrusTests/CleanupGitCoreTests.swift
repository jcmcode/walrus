import Foundation
import WalrusCore

/// `Git.diffForCommitMessage` cuts the diff at a byte cap. The cut must fall between
/// characters: half of one would reach the agent as U+FFFD.
func cleanupGitCoreTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  func write(_ text: String) throws { try text.write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8) }
  try write("one\n")
  _ = Git.stageAll(dir)
  _ = Git.commit(dir, message: "init")
  try write("one\n" + String(repeating: "é", count: 200) + "\n")
  let whole = Git.diffForCommitMessage(dir)
  t.expect(whole.contains("éé") && !whole.contains("\u{FFFD}"), "the diff holds the two-byte characters")
  // Two caps one byte apart inside the run of two-byte characters: one of them is mid-character.
  let marker = "\n[diff truncated]\n"
  let inside = whole.utf8.count - 150
  for cap in [inside, inside + 1] {
    let cut = Git.diffForCommitMessage(dir, maxBytes: cap)
    t.expect(cut.hasSuffix(marker), "cut at \(cap) is marked")
    t.expect(!cut.contains("\u{FFFD}"), "cut at \(cap) splits no character")
    t.expect(whole.hasPrefix(String(cut.dropLast(marker.count))), "cut at \(cap) is a prefix of the diff")
    t.expect(cut.utf8.count - marker.utf8.count <= cap, "cut at \(cap) fits the cap")
  }

  // A `diff.external` tool never replaces the diff, and a large new file is named rather
  // than read whole.
  let tool = dir + "/.git/fake-ext-diff"
  try "#!/bin/sh\necho EXTERNAL-DIFF-RAN\n".write(toFile: tool, atomically: true, encoding: .utf8)
  chmod(tool, 0o755)
  sh(dir, ["config", "diff.external", tool])
  try "small new file\n".write(toFile: dir + "/new.txt", atomically: true, encoding: .utf8)
  try String(repeating: "x", count: 5_000).write(toFile: dir + "/big.log", atomically: true, encoding: .utf8)
  let ext = Git.diffForCommitMessage(dir, maxBytes: 4_000)
  t.expect(!ext.contains("EXTERNAL-DIFF-RAN"), "no external diff in the commit message diff")
  t.expect(ext.contains("+small new file"), "small untracked file diffed")
  t.expect(ext.contains("New file big.log (5000 bytes, not shown)") && !ext.contains("xxxxxxxx"), "large untracked file named only")
  _ = Git.stageAll(dir)
  t.expect(!Git.diffForCommitMessage(dir).contains("EXTERNAL-DIFF-RAN"), "no external diff for staged changes")
  t.expect(!Git.fileDiff(dir, change: GitFileChange(path: "new.txt", area: .untracked, status: "?")).contains("EXTERNAL"),
    "no external diff for an untracked file")
}
