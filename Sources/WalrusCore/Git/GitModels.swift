import Foundation

// MARK: - Models

public struct GitFileChange: Equatable, Hashable, Sendable, Identifiable {
  public enum Area: String, Sendable { case staged, unstaged, untracked }
  public var path: String
  /// Original path for renames/copies.
  public var origPath: String?
  /// A rename acts on both paths. A copy leaves its independently editable source alone.
  public var renamedFrom: String? { status == "R" ? origPath : nil }
  public var area: Area
  /// Status letter: M A D R C T U ? (untracked is "?").
  public var status: Character
  /// An unmerged path has no single index version to restore.
  package var canDiscard: Bool { area != .staged && status != "U" }
  public var id: String { "\(area.rawValue):\(path)" }
  public init(path: String, origPath: String? = nil, area: Area, status: Character) {
    self.path = path
    self.origPath = origPath
    self.area = area
    self.status = status
  }
}

public struct GitStatus: Equatable, Sendable {
  public var branch: String?  // nil when detached
  public var head: String?  // abbreviated oid
  public var upstream: String?
  public var ahead = 0
  public var behind = 0
  public var files: [GitFileChange] = []
  /// Number of distinct dirty paths.
  public var dirtyCount: Int { Set(files.lazy.map(\.path)).count }
  public init() {}
  public var displayBranch: String { branch ?? (head.map { "(\($0))" } ?? "HEAD") }
}

public struct GitWorktree: Equatable, Sendable {
  public var path: String
  public var head: String?
  public var branch: String?  // short name
  public var isBare = false
  public var isDetached = false
  public var isLocked = false
  /// A lost journal must never turn Walrus's own lock into an invitation
  /// to unlock and prune. The reason is a warning only, never proof of identity.
  var removalID: UUID?
  package var removalInProgress: Bool { removalID != nil || Git.removalPending(path) }
  public var isPrunable = false
  public init(path: String) { self.path = path }
}

public struct DiffLine: Equatable, Sendable {
  public enum Kind: Sendable { case hunk, context, add, del, note }
  public var kind: Kind
  public var text: String
  public var oldNo: Int?
  public var newNo: Int?

  package init(kind: Kind, text: String, oldNo: Int? = nil, newNo: Int? = nil) {
    self.kind = kind
    self.text = text
    self.oldNo = oldNo
    self.newNo = newNo
  }
}

public struct DiffHunk: Equatable, Sendable {
  public var header: String
  public var lines: [DiffLine]
}

public struct ParsedDiff: Equatable, Sendable {
  public var hunks: [DiffHunk] = []
  public var isBinary = false
  public var added = 0
  public var removed = 0
  /// Flat rows for rendering (hunk headers included).
  public var rows: [DiffLine] {
    hunks.flatMap { [DiffLine(kind: .hunk, text: $0.header)] + $0.lines }
  }
  public init() {}
}

// MARK: - Parsers (pure)

extension Git {
  /// Parse `git status --porcelain=v2 --branch -z` output.
  public static func parseStatus(_ out: String) -> GitStatus {
    var st = GitStatus()
    var records = out.split(separator: "\0").makeIterator()
    while let e = records.next() {
      // Git's ASCII field separator can share a Swift Character with a leading combining mark.
      let fields = e.unicodeScalars
      if e.hasPrefix("# branch.head ") {
        let b = String(e.dropFirst("# branch.head ".count))
        st.branch = b == "(detached)" ? nil : b
      } else if e.hasPrefix("# branch.oid ") {
        let o = String(e.dropFirst("# branch.oid ".count))
        if o != "(initial)" { st.head = String(o.prefix(7)) }
      } else if e.hasPrefix("# branch.upstream ") {
        st.upstream = String(e.dropFirst("# branch.upstream ".count))
      } else if e.hasPrefix("# branch.ab ") {
        for tok in e.split(separator: " ") {
          if tok.hasPrefix("+") { st.ahead = Int(tok.dropFirst()) ?? 0 }
          if tok.hasPrefix("-") { st.behind = Int(tok.dropFirst()) ?? 0 }
        }
      } else if e.hasPrefix("1 ") {
        let f = fields.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
        guard f.count == 9 else { continue }
        addXY(&st, xy: String(f[1]), path: String(f[8]), orig: nil)
      } else if e.hasPrefix("2 ") {
        let f = fields.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
        guard f.count == 10 else { continue }
        guard let orig = records.next() else { continue }
        addXY(&st, xy: String(f[1]), path: String(f[9]), orig: String(orig))
      } else if e.hasPrefix("u ") {
        let f = fields.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
        guard f.count == 11 else { continue }
        st.files.append(GitFileChange(path: String(f[10]), area: .unstaged, status: "U"))
      } else if fields.starts(with: "? ".unicodeScalars) {
        st.files.append(GitFileChange(path: String(fields.dropFirst(2)), area: .untracked, status: "?"))
      }
    }
    return st
  }

  private static func addXY(_ st: inout GitStatus, xy: String, path: String, orig: String?) {
    let c = Array(xy)
    guard c.count == 2 else { return }
    if c[0] != "." {
      st.files.append(GitFileChange(path: path, origPath: orig, area: .staged, status: c[0]))
    }
    if c[1] != "." {
      st.files.append(GitFileChange(path: path, origPath: orig, area: .unstaged, status: c[1]))
    }
  }

  /// Parse a unified diff (hunks of multiple files are concatenated).
  public static func parseDiff(_ text: String) -> ParsedDiff {
    var d = ParsedDiff()
    var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
    if lines.last?.isEmpty == true { lines.removeLast() }
    var cur: DiffHunk?
    var o = 0, n = 0
    for l in lines {
      if l.hasPrefix("@@") {
        if let c = cur { d.hunks.append(c) }
        (o, n) = hunkStart(l)
        // Use the same fallback as an unreadable start, keeping the hunk index intact.
        if o > Int.max - lines.count { o = 1 }
        if n > Int.max - lines.count { n = 1 }
        cur = DiffHunk(header: String(l), lines: [])
      } else if l.hasPrefix("diff --git") {
        if let c = cur { d.hunks.append(c) }
        cur = nil
      } else if cur == nil {
        if l.hasPrefix("Binary files") || l.hasPrefix("GIT binary patch") { d.isBinary = true }
      } else if l.unicodeScalars.first == "+" {
        cur!.lines.append(DiffLine(kind: .add, text: String(l.unicodeScalars.dropFirst()), newNo: n))
        n += 1
        d.added += 1
      } else if l.unicodeScalars.first == "-" {
        cur!.lines.append(DiffLine(kind: .del, text: String(l.unicodeScalars.dropFirst()), oldNo: o))
        o += 1
        d.removed += 1
      } else if l.hasPrefix("\\") {
        cur!.lines.append(DiffLine(kind: .note, text: String(l)))
      } else {
        cur!.lines.append(
          DiffLine(kind: .context, text: String(l.unicodeScalars.dropFirst()), oldNo: o, newNo: n))
        o += 1
        n += 1
      }
    }
    if let c = cur { d.hunks.append(c) }
    return d
  }

  /// "@@ -12,5 +14,6 @@ ctx" -> (12, 14)
  static func hunkStart(_ h: Substring) -> (Int, Int) {
    var o = 1, n = 1
    for tok in h.split(separator: " ").prefix(4) {
      if tok.hasPrefix("-") { o = Int(tok.dropFirst().split(separator: ",").first ?? "1") ?? 1 }
      if tok.hasPrefix("+") { n = Int(tok.dropFirst().split(separator: ",").first ?? "1") ?? 1 }
    }
    return (o, n)
  }

  /// Accept the NUL-delimited listing as well as older callers' line-delimited output.
  public static func parseWorktrees(_ out: String) -> [GitWorktree] {
    var res: [GitWorktree] = []
    var cur: GitWorktree?
    let separator: Character = out.contains("\0") ? "\0" : "\n"
    for l in out.split(separator: separator) {
      if l.hasPrefix("worktree ") {
        if let c = cur { res.append(c) }
        cur = GitWorktree(path: String(l.dropFirst(9)))
      } else if l.hasPrefix("HEAD ") {
        cur?.head = String(l.dropFirst(5))
      } else if l.hasPrefix("branch ") {
        var b = String(l.dropFirst(7))
        if b.hasPrefix("refs/heads/") { b = String(b.dropFirst(11)) }
        cur?.branch = b
      } else if l == "bare" {
        cur?.isBare = true
      } else if l == "detached" {
        cur?.isDetached = true
      } else if l.hasPrefix("locked") {
        cur?.isLocked = true
        let prefix = "locked Walrus removal "
        if l.hasPrefix(prefix) {
          cur?.removalID = UUID(uuidString: String(l.dropFirst(prefix.count)).trimmingCharacters(in: .newlines))
        }
      } else if l.hasPrefix("prunable") {
        cur?.isPrunable = true
      }
    }
    if let c = cur { res.append(c) }
    return res
  }

  /// Parse `git diff --numstat -z` into path -> (added, removed). Binary files give (0, 0).
  public static func parseNumstat(_ out: String) -> [String: [Int]] {
    parseRawNumstatZ(out, includesRaw: false).stats
  }

  /// A rename has an empty third field followed by two NUL-separated paths. The graph
  /// distinguishes a binary file from zero changes, so leave the counts as text here.
  static func numstatRow(_ token: Substring, rest: inout ArraySlice<Substring>)
    -> (path: String, added: Substring, removed: Substring)?
  {
    let fields = token.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
    guard fields.count == 3 else { return nil }
    var path = fields[2]
    if path.isEmpty {
      guard rest.popFirst() != nil, let destination = rest.popFirst() else { return nil }
      path = destination
    }
    return (String(path), fields[0], fields[1])
  }
}

// MARK: - Commands

extension Git {
  /// Paths here come from Git's own output, so pass them literally. A file named
  /// `*.txt` or `:(top)` must not be read as a pathspec pattern.
  static func git(_ cwd: String, _ args: [String], timeout: TimeInterval = 30) -> Shell.Result {
    Shell.run(["git", "--literal-pathspecs", "-c", "core.quotepath=off", "-C", cwd] + args, timeout: timeout)
  }

  private static func result(_ r: Shell.Result) -> Result<Void, GitError> {
    r.ok ? .success(()) : .failure(GitError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
  }

  /// Repo top-level directory, or nil when `cwd` isn't in a git work tree.
  public static func topLevel(_ cwd: String) -> String? {
    // An inherited GIT_DIR or GIT_WORK_TREE would name another repository's top.
    let r = Shell.runBytes(
      ["git", "--literal-pathspecs", "-c", "core.quotepath=off", "-C", cwd, "rev-parse", "--show-toplevel"],
      env: Shell.gitEnvironment()
    ).result
    // rev-parse appends one LF, even when the directory name itself ends in whitespace.
    guard r.ok, r.stdout.utf8.last == 10 else { return nil }
    return String(decoding: r.stdout.utf8.dropLast(), as: UTF8.self)
  }

  public static func isRepo(_ cwd: String) -> Bool { topLevel(cwd) != nil }

  /// Short branch name, or nil when detached / not a repo.
  public static func currentBranch(_ cwd: String) -> String? {
    output(git(cwd, ["symbolic-ref", "--quiet", "--short", "HEAD"]))
  }

  /// Summary polling can use Git's directory rollups. Per-file actions need individual paths.
  public static func statusRaw(_ cwd: String, expandUntracked: Bool = false) -> String? {
    let flags = ["--no-optional-locks", "status", "--porcelain=v2", "--branch", "-z"]
    let r = git(cwd, flags + (expandUntracked ? ["--untracked-files=all"] : []))
    return r.ok ? r.stdout : nil
  }

  public static func status(_ cwd: String) -> GitStatus? {
    statusRaw(cwd, expandUntracked: true).map(parseStatus)
  }

  /// Staged, unstaged and untracked changes.
  public static func changedFiles(_ cwd: String) -> [GitFileChange] { status(cwd)?.files ?? [] }

  /// +/- counts for tracked changes in one area, path -> [added, removed].
  public static func numstat(_ cwd: String, staged: Bool) -> [String: [Int]] {
    guard let root = topLevel(cwd) else { return [:] }
    return numstat(atRoot: root, staged: staged)
  }

  package static func numstat(atRoot root: String, staged: Bool) -> [String: [Int]] {
    let r = git(root, ["diff", "--numstat", "-z"] + (staged ? ["--cached"] : []))
    return r.ok ? parseNumstat(r.stdout) : [:]
  }

  /// The same patch text whatever the user's config says: `diff.noprefix`, mnemonic prefixes
  /// and external diff drivers would otherwise change what the parser and the hunk buttons see.
  /// The context is pinned too. With `diff.context=0` a hunk has no lines around it, and
  /// `git apply` reads a hunk with no trailing context as anchored to the end of the file:
  /// an insertion in the middle would be staged at the end, and a discard could remove the
  /// last matching line instead of the one on show. `diff.interHunkContext` merges hunks
  /// the user sees as one.
  package static let patchShapeFlags = [
    "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", "--unified=3", "--inter-hunk-context=0",
  ]

  /// Unified diff text for a change. Untracked files are shown as all-added.
  public static func fileDiff(_ cwd: String, change: GitFileChange) -> String {
    fileDiffChecked(cwd, change: change).text
  }

  /// `fileDiff`, plus whether the text holds exactly the bytes Git printed. It doesn't for a
  /// file that isn't UTF-8: the text then has U+FFFD where the file has other bytes, and a
  /// patch cut from it would write those into the file. The bytes decide, not the presence
  /// of U+FFFD, which a valid file (a Unicode test fixture) can contain.
  package static func fileDiffChecked(_ cwd: String, change: GitFileChange) -> (text: String, exact: Bool) {
    guard let root = topLevel(cwd) else { return ("", true) }
    if change.area == .untracked {
      return (untrackedDiff(root, path: change.path), false)
    }
    let flags =
      ["-c", "diff.suppressBlankEmpty=false", "diff"] + patchShapeFlags + (change.area == .staged ? ["--cached"] : [])
    let paths: [String]
    if change.status == "C", let source = change.origPath {
      // Git needs the source to recognize a copy, but its own staged edit belongs to a separate row.
      paths = ["-C", "--diff-filter=C", "--", source, change.path]
    } else {
      paths = ["-M", "--"] + changePaths(change.path, renamedFrom: change.renamedFrom)
    }
    let r = Shell.runBytes(
      ["git", "--literal-pathspecs", "-c", "core.quotepath=off", "-C", root] + flags + paths, env: Shell.gitEnvironment())
    return (r.result.stdout, Git.exactText(r.stdout) != nil)
  }

  /// `bytes` as text when they are valid UTF-8 and the text encodes back to the same bytes.
  static func exactText(_ bytes: Data) -> String? {
    guard let text = String(data: bytes, encoding: .utf8), Data(text.utf8) == bytes else { return nil }
    return text
  }

  /// In a no-index diff a lone "-" means stdin, even after the option terminator.
  /// `--no-ext-diff`: a `diff.external` tool (some open a window) would print its own format.
  static func untrackedDiff(_ root: String, path: String) -> String {
    git(root, ["diff", "--no-index", "--no-color", "--no-ext-diff", "--", "/dev/null", path == "-" ? "./-" : path]).stdout
  }

  public static func fileDiff(_ cwd: String, path: String, staged: Bool) -> String {
    fileDiff(cwd, change: GitFileChange(path: path, area: staged ? .staged : .unstaged, status: "M"))
  }

  static func changePaths(_ path: String, renamedFrom: String?) -> [String] {
    if let renamedFrom { return [renamedFrom, path] }
    return [path]
  }

  public static func stage(_ cwd: String, path: String, renamedFrom: String? = nil) -> Result<Void, GitError> {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    return result(git(root, ["add", "-A", "--"] + changePaths(path, renamedFrom: renamedFrom)))
  }

  /// Everything except the skill copies Walrus placed. A branch switched to elsewhere can show
  /// those to Git before a refresh takes them back. The result names what was left out without
  /// being sure, or although someone's work can be in it, and what was included but may be a copy
  /// Walrus lost track of. Nil when there is nothing to say.
  public static func stageAll(_ cwd: String) -> Result<String?, GitError> {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    let found: SkillStore.Claims, changed: [String]
    do {
      found = try skillClaims(root)
      changed = try found.ours.isEmpty ? [] : removalSkills?.changed(found.ours, in: root) ?? []
    } catch { return .failure(GitError(error.localizedDescription)) }
    let left = found.ours + found.leftovers + found.unclear
    let added = g(root, ["add", "-A", "--", "."] + left.map { ":(top,exclude,literal)" + $0 })
    guard added.ok else { return result(added).map { nil } }
    /// Every skill by name. A link to one is said with it.
    func list(_ paths: [String]) -> String {
      func link(_ path: String) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: root + "/" + path)) != nil }
      func partner(_ path: String, _ from: String, _ to: String) -> String? {
        path.contains(from) ? path.replacingOccurrences(of: from, with: to) : nil
      }
      let agents = ".agents/skills/", claude = ".claude/skills/"
      return paths.compactMap { path in
        if link(path), let skill = partner(path, claude, agents), paths.contains(skill) { return nil }
        guard let other = partner(path, agents, claude), paths.contains(other), link(other) else { return path }
        return path + " and its .claude/skills link"
      }.joined(separator: ", ")
    }
    var notes = [String]()
    if !changed.isEmpty { notes.append("Left out \(list(changed)). Walrus placed this, but it has changes. Keep them in Skills, or stage the files one by one.") }
    if !found.unclear.isEmpty { notes.append("Left out \(list(found.unclear)). Walrus can’t tell whether it or you put this there. If it’s yours, stage the files one by one.") }
    if !found.leftovers.isEmpty { notes.append("Left out \(list(found.leftovers)). These are old skill copies Walrus no longer keeps track of. Delete them if you don’t need them.") }
    if !found.alike.isEmpty { notes.append("Included \(list(found.alike)). The files match a skill in Walrus, so this may be a copy it left behind. If it isn’t yours, take it out again.") }
    return .success(notes.isEmpty ? nil : notes.joined(separator: "\n\n"))
  }

  /// Whose the skill folders and links are that `git add -A` would take in, relative to `root`.
  private static func skillClaims(_ root: String) throws -> SkillStore.Claims {
    guard let skills = removalSkills else { return SkillStore.Claims() }
    let listing = g(root, ["ls-files", "-z", "-t", "--cached", "--others", "--exclude-standard",
      "--", ":(top,icase,glob)**/.agents/**", ":(top,icase,glob)**/.claude/skills/**"])
    guard listing.ok else { throw fail(listing) }
    var tracked = [String](), added = [String]()
    for entry in listing.stdout.split(separator: "\0") {
      if entry.hasPrefix("? ") { added.append(String(entry.dropFirst(2))) } else { tracked.append(String(entry.dropFirst(2))) }
    }
    return try skills.claims(added, tracked: tracked, in: root)
  }

  public static func unstage(_ cwd: String, path: String, origPath: String? = nil)
    -> Result<Void, GitError>
  {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    let paths = changePaths(path, renamedFrom: origPath)
    var r = git(root, ["restore", "--staged", "--"] + paths)
    if !r.ok {  // e.g. no commits yet
      r = git(root, ["rm", "--cached", "-r", "-q", "--"] + paths)
    }
    return result(r)
  }

  public static func unstageAll(_ cwd: String) -> Result<Void, GitError> {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    let hasHead = git(root, ["rev-parse", "--verify", "--quiet", "HEAD"]).ok
    return result(git(root, hasHead ? ["restore", "--staged", "--", "."] : ["rm", "--cached", "-r", "-q", "."]))
  }

  public static func commit(_ cwd: String, message: String) -> Result<String, GitError> {
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .failure(GitError("commit message is empty")) }
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    // Commit hooks (linters, tests) often take longer than `Shell.run`'s 30 seconds; the
    // default would end the commit midway with only "exit 124" to show for it.
    let r = git(root, ["commit", "-m", trimmed], timeout: 600)
    if r.ok { return .success(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) }
    if r.status == 124 { return .failure(GitError("git commit timed out (a commit hook may still be running)")) }
    let msg = [r.stderr, r.stdout]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty } ?? "commit failed"
    return .failure(GitError(msg))
  }

  /// Commit what the user was looking at (`reviewed`), staging everything first when nothing was
  /// staged and they were told so. Agents write while a list is on screen, so it is read again
  /// here and a checkout that no longer matches is refused: staging all would otherwise take in
  /// files nobody has seen. The result says what staging everything left out (`stageAll`).
  public static func commit(
    _ cwd: String, message: String, reviewed: GitStatus, stageAllIfNone: Bool
  ) -> Result<String?, GitError> {
    guard let now = status(cwd) else { return .failure(GitError("not a git repository")) }
    func files(_ s: GitStatus, stagedOnly: Bool) -> Set<String> {
      Set(s.files.filter { !stagedOnly || $0.area == .staged }.map { "\($0.status) \($0.id)" })
    }
    let staged = reviewed.files.contains { $0.area == .staged }
    let stagesAll = stageAllIfNone && !staged
    // Staged files are all a plain commit takes; the rest may change as it likes.
    guard now.branch == reviewed.branch, files(now, stagedOnly: true) == files(reviewed, stagedOnly: true),
      !stagesAll || files(now, stagedOnly: false) == files(reviewed, stagedOnly: false)
    else {
      return .failure(GitError("The changes are not the ones shown any more, so nothing was committed. Look at the updated list and commit again."))
    }
    guard stagesAll else { return commit(cwd, message: message).map { _ in nil } }
    let left: String?
    switch stageAll(cwd) {
    case .failure(let e): return .failure(e)
    case .success(let note): left = note
    }
    // A merge that changes nothing still has to be committed.
    if git(cwd, ["diff", "--cached", "--quiet"]).ok, !git(cwd, ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]).ok {
      if let left { return .failure(GitError(left)) }
      // Git explains anything else that can't be staged, such as changes inside a submodule.
      if now.files.allSatisfy({ $0.area == .untracked }), let root = topLevel(cwd), (try? skillClaims(root).ours.isEmpty) == false {
        return .failure(GitError("There is nothing to commit except Walrus’s skill copies."))
      }
    }
    // The rest is staged now, so the next try wouldn't say it. First, as a hook can print a lot.
    return commit(cwd, message: message).map { _ in left }
      .mapError { error in left.map { GitError($0 + "\n\n" + error.message) } ?? error }
  }

  public static func branches(_ cwd: String) -> [String] {
    let r = git(cwd, ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"])
    guard r.ok else { return [] }
    return r.stdout.split(separator: "\n").map(String.init)
  }

  /// Restore tracked paths from the index or ask Git to clean a single untracked path.
  /// Destructive: callers must have confirmed with the user.
  public static func discard(_ cwd: String, path: String, untracked: Bool, renamedFrom: String? = nil)
    -> Result<Void, GitError>
  {
    guard let root = topLevel(cwd) else { return .failure(GitError("not a git repository")) }
    if untracked {
      // Status paths are relative to the root. A pathspec naming the root would clean the whole tree.
      let components = FileTree.components(path)
      guard path.unicodeScalars.first != "/", !path.utf8.contains(0), !components.contains(".."),
        components.contains(where: { $0 != "." })
      else {
        return .failure(GitError("expected a path inside the repository"))
      }
      // One -f preserves nested checkouts. Git consults the current index and ignore rules.
      return result(git(root, ["clean", "-fd", "--", path]))
    }
    return result(git(root, ["restore", "--worktree", "--"] + changePaths(path, renamedFrom: renamedFrom)))
  }

  public static func worktrees(_ cwd: String) -> [GitWorktree] {
    let r = git(cwd, ["--no-optional-locks", "worktree", "list", "--porcelain", "-z"])
    return r.ok ? placingMainFolder(parseWorktrees(r.stdout), seenFrom: cwd) : []
  }

  /// Git lists the main checkout by its git dir's place. That is another folder for a
  /// submodule, or a repository made with `--separate-git-dir`, and only the checkout itself
  /// knows where it is: seen from a linked worktree the entry stays as Git gave it.
  static func placingMainFolder(_ trees: [GitWorktree], seenFrom cwd: String) -> [GitWorktree] {
    guard let main = trees.first, !main.isBare, !FileManager.default.fileExists(atPath: main.path + "/.git") else { return trees }
    let dirs = git(cwd, ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"]).stdout.split(separator: "\n")
    guard dirs.count == 2, dirs[0] == dirs[1], let top = topLevel(cwd) else { return trees }
    var trees = trees
    trees[0].path = top
    return trees
  }

  public static func removeWorktree(repo: String, path: String, force: Bool = false)
    -> Result<Void, GitError>
  {
    guard let checkout = worktrees(repo).dropFirst().first(where: { $0.path == realPath(path) }) else {
      return .failure(GitError("This is not a linked worktree of the project."))
    }
    // Force permits saving edits. It never bypasses inventory or journal checks.
    return removeWorktreeSaving(path: path, cleanCheckout: force ? nil : checkout).map { _ in () }
  }
}

// MARK: - GitHub

public struct PullRequest: Equatable, Sendable {
  public enum CI: String, Codable, Sendable { case none, passing, failing, pending }
  public var number: Int
  public var title: String
  public var state: String  // OPEN | MERGED | CLOSED
  public var url: String
  public var ci: CI

  public init(number: Int, title: String, state: String, url: String, ci: CI) {
    self.number = number
    self.title = title
    self.state = state
    self.url = url
    self.ci = ci
  }
}

public enum GitHub {
  /// PR for `branch` via `gh`. Fails soft (nil) when gh is missing, unauthed or offline.
  public static func prForBranch(repo: String, branch: String) -> PullRequest? {
    guard Shell.which("gh") != nil else { return nil }
    let r = Shell.run(
      ["gh", "pr", "list", "--head", branch, "--state", "all", "--limit", "5", "--json",
       "number,title,state,url,statusCheckRollup"], cwd: repo, timeout: 15)
    guard r.ok else { return nil }
    return parsePRs(r.stdout)
  }

  /// Pick the best PR (open first) from `gh pr list --json` output.
  public static func parsePRs(_ json: String) -> PullRequest? {
    guard let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
    else { return nil }
    let prs = arr.compactMap { o -> PullRequest? in
      guard let n = o["number"] as? Int else { return nil }
      let checks = (o["statusCheckRollup"] as? [[String: Any]]) ?? []
      return PullRequest(
        number: n, title: o["title"] as? String ?? "", state: o["state"] as? String ?? "",
        url: o["url"] as? String ?? "", ci: summarize(checks))
    }
    return prs.first(where: { $0.state == "OPEN" }) ?? prs.first
  }

  static func summarize(_ checks: [[String: Any]]) -> PullRequest.CI {
    if checks.isEmpty { return .none }
    var pending = false
    for c in checks {
      let up = { (k: String) in (c[k] as? String ?? "").uppercased() }
      let word = [up("conclusion"), up("state")].first { !$0.isEmpty } ?? ""
      switch word {
      case "FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE":
        return .failing
      case "SUCCESS", "NEUTRAL", "SKIPPED", "STALE": break
      default: pending = true
      }
    }
    return pending ? .pending : .passing
  }
}

// MARK: - Who writes a commit message

extension CommitMessageAI {
  /// The agents `commands(agent:)` has a command line of their own for. Any other id gets
  /// its fallback, which runs Claude: for a custom agent that would send the diff to a
  /// provider the user did not pick, so callers must not ask for one.
  package static let supportedAgents: Set<String> = ["claude", "codex", "agy", "grok", "cursor"]

  /// The agent whose CLI may write a commit message for a thread running `agent`, or nil when
  /// the button must not be offered. `available` is the agents that are on and installed.
  package static func generator(for agent: String, available: [AgentSpec]) -> AgentSpec? {
    supportedAgents.contains(agent) ? available.first { $0.id == agent } : nil
  }
}
