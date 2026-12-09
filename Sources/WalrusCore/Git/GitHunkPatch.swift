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
  private typealias Bytes = Substring.UTF8View

  /// The unified diff of ONE modified text file: its `diff --git`, `---` and `+++` lines, and
  /// each hunk from its `@@` line on, byte for byte.
  private struct FilePatch {
    var header: [Bytes] = []
    var hunks: [[Bytes]] = []
  }

  /// `parseDiff` drops the file header, so a patch is rebuilt from the raw text. Nil for
  /// anything a lone hunk can't express safely: several files, a new or deleted file, a rename
  /// or copy, a binary or combined diff. `raw` must hold Git's bytes exactly: see
  /// `fileDiffChecked` and `hunkSourceDiff` for a file that isn't UTF-8.
  private static func filePatch(_ raw: String) -> FilePatch? {
    // Split on LF bytes: Swift treats CR LF as one Character, which would hide the break.
    var lines = raw.utf8.split(separator: 10, omittingEmptySubsequences: false)
    if lines.last?.isEmpty == true { lines.removeLast() }
    func has(_ line: Bytes, _ prefix: String) -> Bool { line.starts(with: prefix.utf8) }
    let refused = [
      "new file mode", "deleted file mode", "rename ", "copy ", "similarity ", "dissimilarity ",
      "Binary files", "GIT binary patch", "diff --cc", "diff --combined", "@@@",
    ]
    var out = FilePatch()
    var files = 0, sides = 0
    for line in lines {
      if out.hunks.isEmpty {
        if has(line, "diff --git ") {
          files += 1
          if files > 1 { return nil }
          out.header.append(line)
          continue
        }
        if refused.contains(where: { has(line, $0) }) { return nil }
        if has(line, "--- ") || has(line, "+++ ") {
          sides += 1
          out.header.append(line)
          continue
        }
        if !has(line, "@@ ") { continue }  // index, old mode, new mode
      }
      // Inside hunks every line starts with " ", "+", "-" or "\", so these are real boundaries.
      if has(line, "diff --git ") { return nil }
      if has(line, "@@ ") { out.hunks.append([]) }
      out.hunks[out.hunks.count - 1].append(line)
    }
    guard files == 1, sides == 2, !out.hunks.isEmpty else { return nil }
    return out
  }

  /// `@@ -12,7 +14,8 @@ func x()` with the start line a hunk needs when it is applied without
  /// the hunks before it, which is what `git add -p` does for the hunks it leaves out.
  ///
  /// Git writes each hunk's coordinates as if every earlier hunk were applied too, and
  /// `git apply` looks for the hunk at the line its target side names before trying nearby
  /// lines. Alone, that line is off by whatever the earlier hunks added or removed, and in a
  /// file with repeated code the search can then settle on a different, identical block.
  /// Staging applies forward to a file without the earlier hunks, so the new side starts
  /// where the old side does. Unstaging and discarding apply in reverse to a file that still
  /// has them, so the old side starts where the new side does. Nil if the line isn't a header.
  package static func standaloneHeader(_ line: String, for action: HunkAction) -> String? {
    let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count >= 4, parts[0] == "@@", parts[1].hasPrefix("-"), parts[2].hasPrefix("+"),
      parts[3] == "@@" || parts[3].hasPrefix("@@ ")
    else { return nil }
    func range(_ s: Substring) -> (start: Int, count: Int, short: Bool)? {
      let n = s.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
      guard n.count == 1 || n.count == 2, let start = Int(n[0]), start >= 0 else { return nil }
      guard n.count == 2 else { return (start, 1, true) }
      guard let count = Int(n[1]), count >= 0 else { return nil }
      return (start, count, false)
    }
    guard var old = range(parts[1]), var new = range(parts[2]) else { return nil }
    // An empty side names the line before it; a side with lines names its first line.
    func before(_ r: (start: Int, count: Int, short: Bool)) -> Int { r.count == 0 ? r.start : r.start - 1 }
    func start(_ count: Int, after lines: Int) -> Int { count == 0 ? lines : lines + 1 }
    switch action {
    case .stage: new.start = start(new.count, after: before(old))
    case .unstage, .discard: old.start = start(old.count, after: before(new))
    }
    func text(_ r: (start: Int, count: Int, short: Bool)) -> String {
      r.short ? "\(r.start)" : "\(r.start),\(r.count)"
    }
    return "@@ -\(text(old)) +\(text(new)) \(parts[3])"
  }

  /// A patch holding just hunk `index` of `raw`, the unified diff of ONE modified text file
  /// (CRLF line endings and "\ No newline" markers included). With `action` the hunk header
  /// is rewritten to stand alone (`standaloneHeader`); without it the hunk is as Git printed
  /// it. Nil for a diff a lone hunk can't be taken from (`filePatch`): those keep the
  /// whole-file buttons.
  package static func hunkPatch(_ raw: String, hunk index: Int, for action: HunkAction? = nil) -> String? {
    guard let patch = filePatch(raw), patch.hunks.indices.contains(index) else { return nil }
    var lines = (patch.header + patch.hunks[index]).map { String(decoding: $0, as: UTF8.self) }
    if let action {
      guard let header = standaloneHeader(lines[patch.header.count], for: action) else { return nil }
      lines[patch.header.count] = header
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// The old and new file names in a patch's `---` and `+++` lines, prefix included, as
  /// bytes. Git puts a name with control characters, quotes or backslashes in C quotes, and
  /// ends a name that has a space with a tab.
  package static func patchPaths(_ raw: String) -> (old: [UInt8], new: [UInt8])? {
    guard let patch = filePatch(raw), patch.header.count == 3 else { return nil }
    func name(_ line: Bytes, _ marker: String) -> [UInt8]? {
      guard line.starts(with: marker.utf8) else { return nil }
      var bytes = Array(line.dropFirst(marker.utf8.count))
      if bytes.last == 9 { bytes.removeLast() }
      guard bytes.first == 34 else { return bytes }
      guard bytes.count >= 2, bytes.last == 34 else { return nil }
      var out: [UInt8] = []
      var i = 1
      let end = bytes.count - 1
      let escapes: [UInt8: UInt8] = [97: 7, 98: 8, 102: 12, 110: 10, 114: 13, 116: 9, 118: 11, 92: 92, 34: 34]
      while i < end {
        guard bytes[i] == 92 else {
          out.append(bytes[i])
          i += 1
          continue
        }
        guard i + 1 < end else { return nil }
        if let plain = escapes[bytes[i + 1]] {
          out.append(plain)
          i += 2
        } else if i + 3 < end, bytes[(i + 1)...(i + 3)].allSatisfy({ (48...55).contains($0) }) {
          let value = bytes[(i + 1)...(i + 3)].reduce(0) { $0 * 8 + Int($1 - 48) }
          guard value < 256 else { return nil }
          out.append(UInt8(value))
          i += 4
        } else {
          return nil
        }
      }
      return out
    }
    guard let old = name(patch.header[1], "--- "), let new = name(patch.header[2], "+++ ") else { return nil }
    return (old, new)
  }

  /// The diff a hunk patch is cut from. The options pin the shape of the patch whatever the
  /// user's Git config says: `diff.noprefix` or `diff.mnemonicPrefix` would change the path
  /// `git apply` strips a component from, so a patch for `Sources/config` could land on a
  /// root-level `config`; an external diff or a textconv filter prints something that is not
  /// a patch of the file's own bytes; `diff.context=0` makes hunks `git apply` would anchor
  /// to the end of the file (`patchShapeFlags`).
  ///
  /// `text` is nil when Git's output is not valid UTF-8. `Shell` decodes with replacement,
  /// and a patch built from that text would write U+FFFD into the user's file in place of
  /// their bytes. A file that really contains U+FFFD decodes exactly and is fine.
  static func hunkSourceDiff(atRoot root: String, path: String, staged: Bool) -> (result: Shell.Result, text: String?) {
    let r = Shell.runBytes(
      ["git", "--literal-pathspecs", "-c", "core.quotepath=off", "-c", "diff.suppressBlankEmpty=false", "-C", root, "diff"]
        + patchShapeFlags + ["--no-textconv", "--no-renames"] + (staged ? ["--cached"] : []) + ["--", path])
    return (r.result, exactText(r.stdout))
  }

  private static let staleHunk = "This hunk no longer matches the file. Nothing was changed."

  /// Stage, unstage or discard hunk `index` of `shown`, the diff of `path` the user is looking
  /// at (`path` is relative to the repository root).
  ///
  /// `shown` only says which hunk is meant. The patch is cut from a diff read again now, with
  /// its shape pinned (`hunkSourceDiff`): that diff must name `path` and no other file, and
  /// must still hold the hunk byte for byte, header included, or nothing is applied. So a
  /// confirmation that sat open while the file changed can't discard a different block that
  /// happens to look the same. Git then checks the whole patch before changing anything.
  ///
  /// Discard is the one that can't be undone, and the agent may be writing the file at the
  /// same time. `git apply` on the file would look for the hunk again in whatever the file
  /// holds by then and could undo an identical block elsewhere, so the patch is applied to a
  /// copy of the exact bytes the diff was read from (`discardHunk`), and the result is written
  /// only if the file still hashes the same. `beforeWrite` is for the tests: it runs between
  /// working out the result and that last check.
  package static func applyHunk(
    _ cwd: String, path: String, shown: String, hunk index: Int, action: HunkAction,
    beforeWrite: (() -> Void)? = nil
  ) -> Result<Void, GitError> {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    guard let exe = Shell.which("git") else { return .failure(GitError("git not found in PATH")) }
    let alone = GitError("This hunk can't be changed on its own. Use the file's Stage, Unstage or Discard instead.")
    guard let wanted = filePatch(shown), wanted.hunks.indices.contains(index) else { return .failure(alone) }
    // For a discard, the file's content (as Git stores it) before and after the diff is read:
    // equal means the diff describes exactly that content. `-w` keeps it for the copy.
    var preimage: (blob: String, mode: String)?
    if action == .discard {
      switch workingBlob(exe, root: root, path: path, write: true) {
      case .failure(let e): return .failure(e)
      case .success(let b): preimage = b
      }
    }
    let source = hunkSourceDiff(atRoot: root, path: path, staged: action == .unstage)
    guard source.result.ok else { return .failure(fail(source.result)) }
    guard let now = source.text else { return .failure(alone) }
    guard !now.isEmpty else { return .failure(GitError(staleHunk)) }
    guard let current = filePatch(now), let names = patchPaths(now) else { return .failure(alone) }
    guard names.old == Array("a/\(path)".utf8), names.new == Array("b/\(path)".utf8) else {
      return .failure(GitError("Git described a different file than \(path). Nothing was changed."))
    }
    let target = wanted.hunks[index]
    let matches = current.hunks.indices.filter { i in
      current.hunks[i].count == target.count && zip(current.hunks[i], target).allSatisfy { $0.elementsEqual($1) }
    }
    guard matches.count == 1, let patch = hunkPatch(now, hunk: matches[0], for: action) else {
      return .failure(GitError(staleHunk))
    }
    if let preimage {
      guard case .success(let again) = workingBlob(exe, root: root, path: path, write: false), again == preimage
      else { return .failure(GitError(staleHunk)) }
      return discardHunk(exe, root: root, path: path, patch: patch, preimage: preimage, beforeWrite: beforeWrite)
    }
    // No `--unidiff-zero` and no `-C<n>`: every context line has to match. `-p1` and the
    // `apply.*` settings are pinned for the same reason the diff's prefixes are.
    var args = [
      "-c", "apply.ignoreWhitespace=no", "-c", "apply.whitespace=nowarn", "-C", root,
      "apply", "--whitespace=nowarn", "-p1",
    ]
    switch action {
    case .stage: args += ["--cached"]
    case .unstage: args += ["--cached", "-R"]
    case .discard: args += ["-R"]
    }
    let r = Shell.runWithInput(exe, args + ["-"], input: patch, cwd: root, timeout: 30)
    if r.ok { return .success(()) }
    let e = fail(r)
    if e.message.contains("patch does not apply") || e.message.contains("patch failed") {
      return .failure(GitError("\(staleHunk)\n\n\(e.message)"))
    }
    return .failure(e)
  }

  /// The blob id of `path`'s working copy after Git's clean filters, and the mode a checkout
  /// of it should have. Only a regular file: anything else isn't a hunk Discard can write.
  private static func workingBlob(_ exe: String, root: String, path: String, write: Bool)
    -> Result<(blob: String, mode: String), GitError>
  {
    var st = stat()
    guard lstat(root + "/" + path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
      return .failure(GitError(staleHunk))
    }
    let r = Shell.run([exe, "-C", root, "hash-object"] + (write ? ["-w"] : []) + ["--", path])
    let blob = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard r.ok, blob.count >= 40, blob.allSatisfy(\.isHexDigit) else { return .failure(fail(r)) }
    return .success((blob, st.st_mode & S_IXUSR != 0 ? "100755" : "100644"))
  }

  /// Discard on a copy: a scratch index holds `path` at the verified preimage blob, the
  /// reversed hunk is applied there (to exactly the content it was cut from, so at the line
  /// it names), and the result is checked out over the file only if the file still hashes
  /// to the preimage. What remains is the moment between that hash and the write, against
  /// a writer that changes the file in between; no file system offers a compare-and-swap.
  private static func discardHunk(
    _ exe: String, root: String, path: String, patch: String, preimage: (blob: String, mode: String),
    beforeWrite: (() -> Void)?
  ) -> Result<Void, GitError> {
    let index = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-hunk-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: index) }
    let scratch = ["GIT_INDEX_FILE=\(index)", exe, "-c", "core.hooksPath=/dev/null", "-C", root]
    func run(_ args: [String]) -> Shell.Result { Shell.run(["/usr/bin/env"] + scratch + args, timeout: 30) }
    let add = run(["update-index", "--add", "--cacheinfo", "\(preimage.mode),\(preimage.blob),\(path)"])
    guard add.ok else { return .failure(fail(add)) }
    let apply = Shell.runWithInput(
      "/usr/bin/env",
      scratch + [
        "-c", "apply.ignoreWhitespace=no", "-c", "apply.whitespace=nowarn", "apply", "--cached", "-R",
        "--whitespace=nowarn", "-p1", "-",
      ], input: patch, cwd: root, timeout: 30)
    guard apply.ok else {
      let e = fail(apply)
      return .failure(GitError("\(staleHunk)\n\n\(e.message)"))
    }
    beforeWrite?()
    guard case .success(let now) = workingBlob(exe, root: root, path: path, write: false), now == preimage else {
      return .failure(GitError(staleHunk))
    }
    // Writes the result through Git's smudge filters and line-ending rules, like a checkout.
    let out = run(["checkout-index", "-f", "--", path])
    return out.ok ? .success(()) : .failure(fail(out))
  }
}
