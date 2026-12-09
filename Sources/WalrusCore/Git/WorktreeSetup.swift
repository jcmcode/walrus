import Foundation

/// What a project does to a worktree Walrus has just created, so an agent doesn't start in
/// a checkout that can't build: copy untracked files (`.env`) from the main checkout, then
/// run a shell command (`npm install`).
///
/// It is stored only in the user's own Walrus state (`Project.worktreeSetup`) and never read
/// from a file in the repository: a cloned repo must not be able to run code, or pull files
/// out of the main checkout, just because Walrus made a worktree for it.
public struct WorktreeSetup: Codable, Hashable, Sendable {
  /// Paths or globs relative to the main checkout, one file or folder each.
  public var copy: [String]
  /// Run in the new worktree by the user's login shell. Nil or blank runs nothing.
  public var command: String?

  public init(copy: [String] = [], command: String? = nil) {
    self.copy = copy
    self.command = command
  }

  /// A field another build wrote differently reads as unset; it must not cost the project.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    copy = ((try? c.decodeIfPresent([String].self, forKey: .copy)) ?? nil) ?? []
    command = (try? c.decodeIfPresent(String.self, forKey: .command)) ?? nil
  }

  /// Trimmed entries with blanks dropped, as the sheet saves them.
  public var normalized: WorktreeSetup {
    let cmd = command?.trimmingCharacters(in: .whitespacesAndNewlines)
    return WorktreeSetup(
      copy: copy.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
      command: cmd?.isEmpty == false ? cmd : nil)
  }

  public var isEmpty: Bool {
    let n = normalized
    return n.copy.isEmpty && n.command == nil
  }

  // MARK: Copying

  /// What `apply` did. Sources that don't exist are skipped without a line: a setup lists
  /// files that may or may not be there (`.env.local`).
  public struct Report: Sendable, Equatable {
    /// Paths relative to the worktree that were copied.
    public var copied: [String] = []
    /// Already present in the worktree (tracked, or made by a checkout hook): left alone.
    public var kept: [String] = []
    /// One readable line per entry that was refused or failed.
    public var problems: [String] = []

    public init() {}

    /// A few lines for the terminal or a notification.
    public func summary(limit: Int = 8) -> String {
      var lines: [String] = []
      if !copied.isEmpty {
        let shown = copied.prefix(limit).joined(separator: ", ")
        let more = copied.count > limit ? " and \(copied.count - limit) more" : ""
        lines.append("Copied \(shown)\(more).")
      }
      if !kept.isEmpty {
        let shown = kept.prefix(limit).joined(separator: ", ")
        let more = kept.count > limit ? " and \(kept.count - limit) more" : ""
        lines.append("Already there, left alone: \(shown)\(more).")
      }
      lines += problems.prefix(limit)
      if problems.count > limit { lines.append("… and \(problems.count - limit) more problems.") }
      return lines.joined(separator: "\n")
    }
  }

  /// A folder copy stops here: a mistyped entry (`*` at the root of a big repo) must not fill
  /// the disk or hold the setup command up for minutes.
  package static let maxFiles = 50_000

  /// Copy the listed files from `source` (the main checkout) into `destination` (the new
  /// worktree). Nothing is ever overwritten, and nothing is read from outside `source` or
  /// written outside `destination`, whatever the entries or symlinks in either tree say.
  /// Synchronous: call off the main thread.
  public func apply(from source: String, to destination: String) -> Report {
    var report = Report()
    let entries = normalized.copy
    guard !entries.isEmpty else { return report }
    guard let src = Self.realPath(source), let dst = Self.realPath(destination) else {
      report.problems.append("The project folder or the new worktree is missing; nothing was copied.")
      return report
    }
    guard src != dst else { return report }
    var budget = Self.maxFiles
    for entry in entries {
      if let refusal = Self.refusal(for: entry) {
        report.problems.append("\(entry): \(refusal)")
        continue
      }
      for match in Self.glob(entry, in: src) {
        guard budget > 0 else { break }
        Self.copy(relative: match, src: src, dst: dst, budget: &budget, into: &report)
      }
      if budget <= 0 {
        report.problems.append("Stopped after \(Self.maxFiles) files; the rest wasn't copied.")
        break
      }
    }
    return report
  }

  /// Why an entry can't be used at all, before the disk is looked at.
  package static func refusal(for entry: String) -> String? {
    if entry.hasPrefix("/") || entry.hasPrefix("~") { return "only paths inside the project can be copied" }
    let parts = entry.split(separator: "/", omittingEmptySubsequences: true)
    if parts.contains("..") { return "\"..\" isn't allowed" }
    if parts.contains(where: { $0.lowercased() == ".git" }) { return "Git's own files are never copied" }
    if parts.isEmpty || parts.allSatisfy({ $0 == "." }) { return "names the whole project" }
    return nil
  }

  /// Relative paths under `root` matching `pattern` (already vetted by `refusal`). A plain
  /// path is a pattern that matches itself, or nothing when it doesn't exist.
  private static func glob(_ pattern: String, in root: String) -> [String] {
    // The root is literal even if its own name has pattern characters in it.
    var escaped = ""
    for ch in root {
      if "\\*?[".contains(ch) { escaped.append("\\") }
      escaped.append(ch)
    }
    var g = glob_t()
    defer { globfree(&g) }
    guard Darwin.glob(escaped + "/" + pattern, 0, nil, &g) == 0, let paths = g.gl_pathv else { return [] }
    var out: [String] = []
    for i in 0..<Int(g.gl_pathc) {
      guard let p = paths[i] else { continue }
      var path = String(cString: p)
      while path.hasSuffix("/") { path.removeLast() }
      guard path.hasPrefix(root + "/") else { continue }
      let rel = String(path.dropFirst(root.count + 1))
      // A wildcard can still land on what a literal entry may not name (`.g*`).
      if refusal(for: rel) == nil { out.append(rel) }
    }
    return out
  }

  /// Copy one match: a file, a symlink to something inside the project, or a folder's files.
  private static func copy(relative rel: String, src: String, dst: String, budget: inout Int, into report: inout Report) {
    let from = src + "/" + rel
    // A dangling link, or one that vanished since the glob: the same as a missing file.
    guard let real = realPath(from) else { return }
    guard isInside(real, src) else {
      report.problems.append("\(rel): it leads outside the project, so it wasn't copied")
      return
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: real, isDirectory: &isDir) else { return }
    if !isDir.boolValue {
      budget -= 1
      copyFile(real, to: rel, dst: dst, into: &report)
      return
    }
    // Walk the folder ourselves instead of one recursive copy: every file is checked against
    // both trees, and files the worktree already has are kept while the rest still arrive.
    guard let walker = FileManager.default.enumerator(atPath: real) else { return }
    while let child = walker.nextObject() as? String {
      guard budget > 0 else { return }
      let childRel = rel + "/" + child
      if refusal(for: childRel) != nil {
        walker.skipDescendants()
        continue
      }
      let type = walker.fileAttributes?[.type] as? FileAttributeType
      if type == .typeDirectory { continue }
      budget -= 1
      if type == .typeSymbolicLink {
        copyLink(real + "/" + child, to: childRel, src: src, dst: dst, into: &report)
      } else if type == .typeRegular {
        copyFile(real + "/" + child, to: childRel, dst: dst, into: &report)
      }
    }
  }

  /// Where `rel` may be written in the worktree, with its folder made; nil (and a report
  /// line) when it already exists or its folder leads out of the worktree.
  private static func target(_ rel: String, dst: String, into report: inout Report) -> String? {
    let to = dst + "/" + rel
    // lstat, so a link that points nowhere still counts as something already there.
    var st = stat()
    if lstat(to, &st) == 0 {
      report.kept.append(rel)
      return nil
    }
    // The checkout can contain a tracked symlink to anywhere. Find the deepest folder that
    // exists and make sure it really is inside the worktree before creating anything under it.
    let parent = (to as NSString).deletingLastPathComponent
    var existing = parent
    while lstat(existing, &st) != 0, existing.count > dst.count {
      existing = (existing as NSString).deletingLastPathComponent
    }
    guard let realParent = realPath(existing), isInside(realParent, dst) else {
      report.problems.append("\(rel): its folder in the worktree leads outside the worktree")
      return nil
    }
    do {
      try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    } catch {
      report.problems.append("\(rel): \(error.localizedDescription)")
      return nil
    }
    return to
  }

  private static func copyFile(_ real: String, to rel: String, dst: String, into report: inout Report) {
    guard let to = target(rel, dst: dst, into: &report) else { return }
    do {
      try FileManager.default.copyItem(atPath: real, toPath: to)
      report.copied.append(rel)
    } catch {
      report.problems.append("\(rel): \(error.localizedDescription)")
    }
  }

  /// A link inside a copied folder (`node_modules/.bin/*`) is recreated as it is, but only a
  /// relative one that stays inside the project: an absolute link, or one that climbs out,
  /// would hand the worktree a path into the rest of the disk.
  private static func copyLink(_ path: String, to rel: String, src: String, dst: String, into report: inout Report) {
    guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return }
    // Dangling links are dropped quietly, like any missing file.
    guard let real = realPath(path) else { return }
    guard !link.hasPrefix("/"), isInside(real, src) else {
      report.problems.append("\(rel): it links outside the project, so it wasn't copied")
      return
    }
    guard let to = target(rel, dst: dst, into: &report) else { return }
    do {
      try FileManager.default.createSymbolicLink(atPath: to, withDestinationPath: link)
      report.copied.append(rel)
    } catch {
      report.problems.append("\(rel): \(error.localizedDescription)")
    }
  }

  private static func isInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
  }

  /// `realpath(3)`: every symlink resolved, nil when the path doesn't exist.
  private static func realPath(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
  }

  // MARK: Command

  /// How the setup command was started.
  public enum CommandStart: Sendable, Equatable {
    /// No command configured.
    case none
    /// Running in a new tmux session; its exit status will be written to this file.
    case started(statusFile: String)
    /// The thread's terminal already existed, so the command was typed into it.
    case typed
    case failed(String)
  }

  /// Run the command in the thread's terminal session on Walrus's tmux socket, so the user
  /// sees it by opening the thread's terminal and is left at a shell in the worktree after.
  /// It doesn't wait: the agent's first prompt goes out meanwhile. `intro` is printed first
  /// (what was copied). Synchronous but quick; call off the main thread.
  public func startCommand(
    session: String, cwd: String, intro: String = "", socket: String = Tmux.socket
  ) -> CommandStart {
    guard let command = normalized.command else { return .none }
    guard let tmux = Shell.which("tmux") else {
      return .failed("tmux isn't installed, so the setup command didn't run.")
    }
    let target = "=" + session + ":"
    if Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + session]).ok {
      // The user opened the terminal before we got here. Their shell is already running there.
      let typed = Shell.run([tmux, "-L", socket, "send-keys", "-t", target, "-l", command])
      guard typed.ok, Shell.run([tmux, "-L", socket, "send-keys", "-t", target, "Enter"]).ok else {
        return .failed("The setup command couldn't be sent to the thread's terminal.")
      }
      return .typed
    }
    let statusFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-setup-\(UUID().uuidString.lowercased()).status").path
    // `sh` drives it so the wrapper reads the same in zsh, bash and fish; the command itself
    // runs in the user's own login shell, interactive so version managers set up in their
    // rc file (nvm, mise) are on PATH, exactly as if they had typed it.
    let script =
      #"printf '%s\n' "$3"; "${SHELL:-/bin/zsh}" -lic "$1"; s=$?; "#
      + #"printf '\n[worktree setup finished with exit status %s]\n' "$s"; printf '%s\n' "$s" > "$2"; "#
      + #"exec "${SHELL:-/bin/zsh}" -l"#
    let header = (["Walrus worktree setup", intro, "$ " + command] as [String])
      .filter { !$0.isEmpty }.joined(separator: "\n")
    let line = ["/bin/sh", "-c", script, "walrus-setup", command, statusFile, header]
      .map(Shell.quote).joined(separator: " ")
    Tmux.ensureConf()
    let made = Shell.run(
      [tmux, "-L", socket, "-f", Tmux.confURL.path, "new-session", "-d", "-s", session, line], cwd: cwd)
    guard made.ok else {
      let why = made.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed("The setup command couldn't start\(why.isEmpty ? "." : ": \(why)")")
    }
    return .started(statusFile: statusFile)
  }

  /// Block until a `started` command writes its exit status. Nil when the terminal session
  /// went away first (the user closed it, the thread was deleted) or `timeout` passed.
  public static func waitForExit(
    statusFile: String, session: String, timeout: TimeInterval = 3600, socket: String = Tmux.socket
  ) -> Int32? {
    let deadline = Date().addingTimeInterval(timeout)
    defer { try? FileManager.default.removeItem(atPath: statusFile) }
    while Date() < deadline {
      if let text = try? String(contentsOfFile: statusFile, encoding: .utf8),
        let status = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
        return status
      }
      guard Shell.run(["tmux", "-L", socket, "has-session", "-t", "=" + session]).ok else { return nil }
      Thread.sleep(forTimeInterval: 1)
    }
    return nil
  }

  /// The whole setup for one new worktree: copy, then start the command.
  public func run(from source: String, to worktree: String, session: String, socket: String = Tmux.socket)
    -> (report: Report, command: CommandStart)
  {
    let report = apply(from: source, to: worktree)
    return (report, startCommand(session: session, cwd: worktree, intro: report.summary(), socket: socket))
  }
}

/// Worktrees this process created that no thread has claimed yet.
///
/// Setup must run once per worktree Walrus makes, and never for a checkout it merely reuses
/// (a Ramble relaunch, a GitHub item whose branch already has a worktree, a handoff that
/// shares a folder). Those decisions are made deep inside each creation path, so `Git` notes
/// every worktree it adds and the one place a thread is created claims it. Setup also has to
/// wait for that claim: an abandoned launch discards its checkout only while it is pristine,
/// and copied files would make it look used.
public enum FreshWorktrees {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var paths: Set<String> = []

  package static func note(_ path: String) {
    let key = Git.canonicalPath(path)
    lock.lock()
    paths.insert(key)
    lock.unlock()
  }

  /// True once for a worktree made by this process.
  public static func claim(_ path: String) -> Bool {
    let key = Git.canonicalPath(path)
    lock.lock()
    defer { lock.unlock() }
    return paths.remove(key) != nil
  }
}
