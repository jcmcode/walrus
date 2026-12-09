import Foundation

// MARK: - Per-hunk stage / unstage / discard

package enum HunkAction: Sendable {
  /// Apply an unstaged hunk to the index.
  case stage
  /// Take a staged hunk back out of the index.
  case unstage
  /// Remove an unstaged hunk from the working tree. Cannot be undone.
  case discard
}

extension Git {
  /// A patch holding just hunk `index` of `raw`, the unified diff of ONE modified text file.
  ///
  /// `parseDiff` drops the file header, so the patch is rebuilt from the raw text: the
  /// `diff --git`, `---` and `+++` lines plus the hunk, byte for byte (CRLF line endings and
  /// "\ No newline" markers included). Nil for anything a lone hunk can't express safely:
  /// several files, a new or deleted file, a rename or copy, a binary or combined diff.
  /// Those keep the whole-file buttons.
  package static func hunkPatch(_ raw: String, hunk index: Int) -> String? {
    // Split on LF bytes: Swift treats CR LF as one Character, which would hide the break.
    var lines = raw.utf8.split(separator: 10, omittingEmptySubsequences: false)
    if lines.last?.isEmpty == true { lines.removeLast() }
    func has(_ line: Substring.UTF8View, _ prefix: String) -> Bool { line.starts(with: prefix.utf8) }
    let refused = [
      "new file mode", "deleted file mode", "rename ", "copy ", "similarity ", "dissimilarity ",
      "Binary files", "GIT binary patch", "diff --cc", "diff --combined", "@@@",
    ]
    var header: [Substring.UTF8View] = []
    var wanted: [Substring.UTF8View] = []
    var files = 0, hunk = -1, sides = 0
    for line in lines {
      if hunk < 0 {
        if has(line, "diff --git ") {
          files += 1
          if files > 1 { return nil }
          header.append(line)
          continue
        }
        if refused.contains(where: { has(line, $0) }) { return nil }
        if has(line, "--- ") || has(line, "+++ ") {
          sides += 1
          header.append(line)
          continue
        }
        if !has(line, "@@ ") { continue }  // index, old mode, new mode
      }
      // Inside hunks every line starts with " ", "+", "-" or "\", so these are real boundaries.
      if has(line, "diff --git ") { return nil }
      if has(line, "@@ ") { hunk += 1 }
      if hunk == index { wanted.append(line) }
    }
    guard files == 1, sides == 2, index >= 0, !wanted.isEmpty else { return nil }
    return (header + wanted).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n"
  }

  /// Apply a `hunkPatch` on stdin. Git checks the whole patch before changing anything, so a
  /// patch built from a diff that has since gone stale fails and leaves the file alone.
  package static func applyHunk(_ cwd: String, patch: String, action: HunkAction) -> Result<Void, GitError> {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    guard let exe = Shell.which("git") else { return .failure(GitError("git not found in PATH")) }
    var args = ["-C", root, "apply", "--whitespace=nowarn"]
    switch action {
    case .stage: args += ["--cached"]
    case .unstage: args += ["--cached", "-R"]
    case .discard: args += ["-R"]
    }
    let r = Shell.runWithInput(exe, args + ["-"], input: patch, cwd: root, timeout: 30)
    if r.ok { return .success(()) }
    let e = fail(r)
    if e.message.contains("patch does not apply") || e.message.contains("patch failed") {
      return .failure(GitError("This hunk no longer matches the file. Nothing was changed.\n\n\(e.message)"))
    }
    return .failure(e)
  }
}
