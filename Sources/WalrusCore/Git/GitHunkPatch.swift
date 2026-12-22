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
        + patchShapeFlags + ["--no-textconv", "--no-renames"] + (staged ? ["--cached"] : []) + ["--", path],
      env: Shell.gitEnvironment())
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
  /// same time. It changes only the hunk's bytes, in the file itself (`discardInPlace`):
  /// the file is read before and after the diff is read again, and equal bytes prove the
  /// diff describes them. `afterBackup`, also for the tests, runs once the copy of the old
  /// bytes is saved, before the file is looked at a last time. `beforeWrite` is for the tests: it runs between working out the
  /// result and the last look at the file.
  package static func applyHunk(
    _ cwd: String, path: String, shown: String, hunk index: Int, action: HunkAction,
    beforeWrite: (() -> Void)? = nil, afterBackup: (() -> Void)? = nil
  ) -> Result<Void, GitError> {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    guard let exe = Shell.which("git") else { return .failure(GitError("git not found in PATH")) }
    let alone = GitError("This hunk can't be changed on its own. Use the file's Stage, Unstage or Discard instead.")
    guard let wanted = filePatch(shown), wanted.hunks.indices.contains(index) else { return .failure(alone) }
    let file = root + "/" + path
    var before: WorkingFile?
    if action == .discard {
      guard let f = WorkingFile.read(file) else { return .failure(GitError(staleHunk)) }
      before = f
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
    if let before {
      return discardInPlace(
        exe, root: root, path: path, hunk: current.hunks[matches[0]].map { Array($0) }, before: before,
        beforeWrite: beforeWrite, afterBackup: afterBackup)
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
    let r = Shell.runWithInput(exe, args + ["-"], input: patch, cwd: root, timeout: 30, env: Shell.gitEnvironment())
    if r.ok { return .success(()) }
    let e = fail(r)
    if e.message.contains("patch does not apply") || e.message.contains("patch failed") {
      return .failure(GitError("\(staleHunk)\n\n\(e.message)"))
    }
    return .failure(e)
  }

  /// A regular file's bytes and identity, read through one descriptor that doesn't follow a
  /// link and doesn't wait on a FIFO.
  struct WorkingFile: Equatable {
    var bytes: [UInt8]
    var device: dev_t
    var inode: ino_t

    static func read(_ path: String) -> WorkingFile? {
      let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { return nil }
      defer { close(fd) }
      return read(fd: fd)
    }

    static func read(fd: Int32) -> WorkingFile? {
      var st = stat()
      guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
      var bytes: [UInt8] = []
      var chunk = [UInt8](repeating: 0, count: 64 * 1024)
      var offset: off_t = 0
      while true {
        let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
        if n < 0, errno == EINTR { continue }
        guard n >= 0 else { return nil }
        if n == 0 { break }
        bytes += chunk[0..<n]
        offset += off_t(n)
      }
      return WorkingFile(bytes: bytes, device: st.st_dev, inode: st.st_ino)
    }
  }

  /// How the bytes on disk relate to the text Git diffs: the same bytes, or the same with
  /// CRLF turned into LF (`core.autocrlf`, `text`/`eol` attributes). Any other filter is a
  /// change Discard can't map line for line.
  package enum LineMapping { case exact, crlf }

  /// `bytes` with every CR LF made LF, as Git's end-of-line conversion cleans a file.
  static func crlfToLF(_ bytes: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
      if bytes[i] == 13, i + 1 < bytes.count, bytes[i + 1] == 10 {
        out.append(10)
        i += 2
      } else {
        out.append(bytes[i])
        i += 1
      }
    }
    return out
  }

  /// The file's bytes with hunk `hunk` (header and body lines of a working-tree diff, as
  /// Git printed them) reversed, and nothing else changed: lines outside it, their endings,
  /// and the context lines inside it are copied as they are. The hunk's `+` side must be at
  /// the line its header names, line for line, or the answer is nil. Under `.crlf` a line put
  /// back takes the ending (CR LF or LF) of the line that replaced it, the k-th `-` of a run
  /// the k-th `+` after it, else of the line before it.
  package static func reversedHunk(_ bytes: [UInt8], hunk: [[UInt8]], mapping: LineMapping) -> [UInt8]? {
    guard let header = hunk.first, let text = String(bytes: header, encoding: .utf8) else { return nil }
    let parts = text.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count >= 3, parts[2].hasPrefix("+") else { return nil }
    let n = parts[2].dropFirst().split(separator: ",", omittingEmptySubsequences: false)
    guard n.count == 1 || n.count == 2, let start = Int(n[0]), start >= 0 else { return nil }
    let count = n.count == 2 ? Int(n[1]) : 1
    guard let count, count >= 0 else { return nil }
    // The file's lines, each with its LF when it has one.
    var lines: [ArraySlice<UInt8>] = []
    var from = 0
    for (i, b) in bytes.enumerated() where b == 10 {
      lines.append(bytes[from...i])
      from = i + 1
    }
    if from < bytes.count { lines.append(bytes[from...]) }
    let first = count == 0 ? start : start - 1
    guard first >= 0, first + count <= lines.count else { return nil }
    func usesCR(_ line: ArraySlice<UInt8>) -> Bool { line.count >= 2 && line.suffix(2).elementsEqual([13, 10]) }
    var cr = mapping == .crlf && (first > 0 ? usesCR(lines[first - 1]) : lines.indices.contains(first) && usesCR(lines[first]))
    var out: [UInt8] = []
    var cursor = first
    let body = Array(hunk.dropFirst())
    for (i, line) in body.enumerated() {
      guard let tag = line.first else { return nil }
      if tag == 92 { continue }  // "\ No newline at end of file", read with the line before it
      let content = Array(line.dropFirst())
      let noNewline = i + 1 < body.count && body[i + 1].first == 92
      switch tag {
      case 32, 43:  // context, or a line the working tree added
        guard cursor < lines.count else { return nil }
        let raw = lines[cursor]
        let hasLF = raw.last == 10
        guard hasLF != noNewline else { return nil }
        var visible = Array(hasLF ? raw.dropLast() : raw)
        let lineCR = mapping == .crlf && hasLF && visible.last == 13 && content.last != 13
        if lineCR { visible.removeLast() }
        guard visible == content else { return nil }
        cr = mapping == .crlf && lineCR
        if tag == 32 { out += raw }
        cursor += 1
      case 45:  // a line the working tree removed: put it back
        var k = 0
        var j = i - 1
        while j >= 0, body[j].first == 45 || body[j].first == 92 {
          if body[j].first == 45 { k += 1 }
          j -= 1
        }
        var plus = 0
        j = i + 1
        while j < body.count, body[j].first == 45 || body[j].first == 92 { j += 1 }
        while j < body.count, body[j].first == 43 || body[j].first == 92 {
          if body[j].first == 43 { plus += 1 }
          j += 1
        }
        var lineCR = cr
        if mapping == .crlf, k < plus, cursor + k < lines.count { lineCR = usesCR(lines[cursor + k]) }
        out += content
        if !noNewline { out += lineCR ? [13, 10] : [10] }
      default:
        return nil
      }
    }
    guard cursor == first + count else { return nil }
    return Array(lines[..<first].joined()) + out + Array(lines[cursor...].joined())
  }

  /// Git's blob id for `bytes` as if they were `path`'s working copy: with `filters`, after
  /// its clean filters and line-ending rules; without, as they are. Nothing is written to
  /// the object database.
  private static func blobID(_ exe: String, root: String, path: String, bytes: [UInt8], filters: Bool) -> String? {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-hunk-\(UUID().uuidString)").path
    guard FileManager.default.createFile(atPath: tmp, contents: Data(bytes), attributes: [.posixPermissions: 0o600])
    else { return nil }
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    let how = filters ? ["--path=\(path)"] : ["--no-filters"]
    let r = Shell.run(["/usr/bin/env"] + envUnset + [exe, "-C", root, "hash-object"] + how + ["--", tmp])
    let id = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && id.count >= 40 && id.allSatisfy(\.isHexDigit) ? id : nil
  }

  /// `env -u` for every variable `Shell.gitEnvironment` drops, for calls made through `Shell.run`.
  private static var envUnset: [String] {
    Shell.environment.keys.filter { Shell.gitEnvironment([$0: ""]).isEmpty }.sorted().flatMap { ["-u", $0] }
  }

  /// Writes all of `bytes` over the file from the start and cuts it to their length. Nil when
  /// it worked, else why not.
  private static func overwrite(_ fd: Int32, with bytes: [UInt8]) -> String? {
    var written = 0
    while written < bytes.count {
      let n = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress! + written, $0.count - written, off_t(written)) }
      if n < 0, errno == EINTR { continue }
      guard n > 0 else { return n == 0 ? "nothing was written" : String(cString: strerror(errno)) }
      written += n
    }
    guard ftruncate(fd, off_t(bytes.count)) == 0, fsync(fd) == 0 else { return String(cString: strerror(errno)) }
    return nil
  }

  /// A private copy of `bytes` beside `file`, read back before it is trusted. Its path.
  private static func writeBackup(_ bytes: [UInt8], beside file: String) -> Result<String, GitError> {
    let name = (file as NSString).lastPathComponent
    let path = (file as NSString).deletingLastPathComponent + "/.\(name).walrus-discard-\(UUID().uuidString.prefix(8)).bak"
    let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      return .failure(GitError("Couldn't save a copy of \(name) before changing it (\(String(cString: strerror(errno)))). Nothing was changed."))
    }
    defer { close(fd) }
    if let why = overwrite(fd, with: bytes) {
      unlink(path)
      return .failure(GitError("Couldn't save a copy of \(name) before changing it (\(why)). Nothing was changed."))
    }
    guard WorkingFile.read(fd: fd)?.bytes == bytes else {
      unlink(path)
      return .failure(GitError("The copy of \(name) saved before changing it didn't read back the same. Nothing was changed."))
    }
    return .success(path)
  }

  /// Discard by rewriting the file through one descriptor, changing only the hunk's bytes.
  ///
  /// Proofs, in order: the file read before the diff and again now are the same bytes, so
  /// the diff describes them; the hunk's working-tree side is at the line it names
  /// (`reversedHunk`); Git's clean of the file is the bytes themselves or their CR LF made LF,
  /// and the same holds for the result, so Git will see exactly the diff minus this hunk.
  /// Then the file is opened for writing, read once more through that descriptor, and
  /// written only if it is still those bytes in that file. Mode, owner, links and the other
  /// lines are untouched, no smudge filter runs, and nothing enters the object database.
  ///
  /// What remains: a writer that changes the same file between that last read and the
  /// write (microseconds) is overwritten. A writer that replaces the file (most editors'
  /// save) in that moment keeps its version, and this reports that nothing was discarded.
  ///
  /// The write keeps the inode (and so the owner, flags, extended attributes and anyone's
  /// open descriptor) rather than swapping in a new file, so it can't be atomic. Instead a
  /// copy of the old bytes is written next to the file and read back before the file is
  /// touched; a write that fails partway (a full disk) puts the old bytes back, and if even
  /// that fails the message names the copy. The copy is removed once the file is right. A
  /// file with more than one hard link is refused: rewriting it would change every name.
  private static func discardInPlace(
    _ exe: String, root: String, path: String, hunk: [[UInt8]], before: WorkingFile, beforeWrite: (() -> Void)?,
    afterBackup: (() -> Void)?
  ) -> Result<Void, GitError> {
    let file = root + "/" + path
    guard WorkingFile.read(file) == before else { return .failure(GitError(staleHunk)) }
    let filtered = GitError(
      "This file goes through a Git filter that changes more than line endings, so one hunk can't be discarded on its own. Use the file's Discard instead.")
    guard let clean = blobID(exe, root: root, path: path, bytes: before.bytes, filters: true) else {
      return .failure(filtered)
    }
    let mapping: LineMapping
    if blobID(exe, root: root, path: path, bytes: before.bytes, filters: false) == clean {
      mapping = .exact
    } else if blobID(exe, root: root, path: path, bytes: crlfToLF(before.bytes), filters: false) == clean {
      mapping = .crlf
    } else {
      return .failure(filtered)
    }
    guard let result = reversedHunk(before.bytes, hunk: hunk, mapping: mapping) else {
      return .failure(GitError(staleHunk))
    }
    let expected = mapping == .exact ? result : crlfToLF(result)
    guard let seen = blobID(exe, root: root, path: path, bytes: result, filters: true),
      seen == blobID(exe, root: root, path: path, bytes: expected, filters: false)
    else { return .failure(filtered) }

    beforeWrite?()
    let fd = open(file, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return .failure(GitError(staleHunk)) }
    defer { close(fd) }
    var links = stat()
    guard fstat(fd, &links) == 0, links.st_nlink <= 1 else {
      return .failure(
        GitError(
          "\(path) has other hard links, and discarding a hunk in place would change every one of them. Use the file's Discard instead."))
    }
    guard let now = WorkingFile.read(fd: fd), now == before else { return .failure(GitError(staleHunk)) }
    let backup: String
    switch Self.writeBackup(before.bytes, beside: file) {
    case .failure(let e): return .failure(e)
    case .success(let made): backup = made
    }
    // Saving and reading back the copy takes a moment: a program that saved the file in
    // place meanwhile would be overwritten, and the copy wouldn't hold its bytes. Looked at
    // again last, through the same descriptor, right before the write.
    afterBackup?()
    guard let last = WorkingFile.read(fd: fd), last == before else {
      unlink(backup)
      return .failure(GitError(staleHunk))
    }
    let why = { String(cString: strerror(errno)) }
    if let failure = Self.overwrite(fd, with: result) {
      // Partly written: the old bytes go back, from memory, then the copy is no longer needed.
      if Self.overwrite(fd, with: before.bytes) == nil, WorkingFile.read(fd: fd)?.bytes == before.bytes {
        unlink(backup)
        return .failure(GitError("Couldn't write \(path) (\(failure)), so it was left as it was."))
      }
      return .failure(
        GitError(
          "Couldn't write \(path) (\(failure)), and couldn't put it back as it was (\(why())). Its old contents are saved in \(backup)."))
    }
    unlink(backup)
    var st = stat()
    guard lstat(file, &st) == 0, st.st_dev == before.device, st.st_ino == before.inode else {
      return .failure(GitError("\(path) was replaced while the hunk was being discarded, so the new file was left as it is."))
    }
    return .success(())
  }
}
