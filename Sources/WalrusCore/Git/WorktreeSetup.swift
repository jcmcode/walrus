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
  /// written outside `destination`, whatever the entries or symlinks in either tree say:
  /// the rules hold for where a path really leads, not for how it is spelled. Git's own
  /// files are never read or written. Synchronous: call off the main thread.
  public func apply(from source: String, to destination: String, cancelled: () -> Bool = { false }) -> Report {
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
        guard budget > 0, !cancelled() else { break }
        Self.copy(relative: match, src: src, dst: dst, budget: &budget, cancelled: cancelled, into: &report)
      }
      // Its thread was deleted: the rest is nobody's to report.
      if cancelled() { break }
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

  /// Off in tests, to exercise the plain copy that other volumes and file systems get.
  package nonisolated(unsafe) static var clonesFiles = true

  /// Copy one match: a file, a symlink to something inside the project, or a folder's files.
  private static func copy(
    relative rel: String, src: String, dst: String, budget: inout Int, cancelled: () -> Bool,
    into report: inout Report
  ) {
    let from = src + "/" + rel
    // A dangling link, or one that vanished since the glob: the same as a missing file.
    guard let real = realPath(from) else { return }
    guard isInside(real, src) else {
      report.problems.append("\(rel): it leads outside the project, so it wasn't copied")
      return
    }
    // The name passed `refusal`, but a link along it (`alias -> .git`) decides where it really is.
    guard !entersGit(real, under: src) else {
      report.problems.append("\(rel): it leads into Git's own files, so it wasn't copied")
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
      guard budget > 0, !cancelled() else { return }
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

  /// The folder `rel` will be created in, opened and verified, plus the name to create there.
  /// Everything is then made relative to that descriptor (`openat`, `symlinkat`), so swapping
  /// a folder on the way for a link after the check can't move the write somewhere else.
  private struct Target {
    let directory: Int32
    let leaf: String
  }

  /// Where `rel` may be written in the worktree, with its folder made; nil (and a report
  /// line) when it already exists or its folder leads out of the worktree. The caller closes
  /// `directory`.
  private static func target(_ rel: String, dst: String, into report: inout Report) -> Target? {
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
    let outside = "\(rel): its folder in the worktree leads outside the worktree"
    guard let realParent = realPath(existing), isInside(realParent, dst), !entersGit(realParent, under: dst) else {
      report.problems.append(outside)
      return nil
    }
    do {
      try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    } catch {
      report.problems.append("\(rel): \(error.localizedDescription)")
      return nil
    }
    // Checked again on the opened folder itself: that is the one the file is created in.
    let fd = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else {
      report.problems.append("\(rel): \(String(cString: strerror(errno)))")
      return nil
    }
    guard let opened = path(of: fd), isInside(opened, dst), !entersGit(opened, under: dst) else {
      close(fd)
      report.problems.append(outside)
      return nil
    }
    return Target(directory: fd, leaf: (to as NSString).lastPathComponent)
  }

  private static func copyFile(_ real: String, to rel: String, dst: String, into report: inout Report) {
    // `real` is already resolved, so a link here means the file was swapped since.
    let source = open(real, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard source >= 0 else {
      if errno != ENOENT { report.problems.append("\(rel): \(String(cString: strerror(errno)))") }
      return
    }
    defer { close(source) }
    var st = stat()
    guard fstat(source, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return }
    guard let target = target(rel, dst: dst, into: &report) else { return }
    defer { close(target.directory) }
    // A clone is instant and shares the blocks (`node_modules`). Like the plain copy below it
    // only ever creates: an existing name, even a dangling link, fails with EEXIST.
    if clonesFiles {
      if fclonefileat(source, target.directory, target.leaf, 0) == 0 {
        report.copied.append(rel)
        return
      }
      if errno == EEXIST {
        report.kept.append(rel)
        return
      }
    }
    let out = openat(target.directory, target.leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard out >= 0 else {
      if errno == EEXIST { report.kept.append(rel) } else { report.problems.append("\(rel): \(String(cString: strerror(errno)))") }
      return
    }
    defer { close(out) }
    // Contents, mode, times and extended attributes.
    if fcopyfile(source, out, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 {
      report.copied.append(rel)
    } else {
      let why = String(cString: strerror(errno))
      unlinkat(target.directory, target.leaf, 0)
      report.problems.append("\(rel): \(why)")
    }
  }

  /// A link inside a copied folder (`node_modules/.bin/*`) is recreated as it is, but only a
  /// relative one that stays inside the project: an absolute link, or one that climbs out,
  /// would hand the worktree a path into the rest of the disk. It is judged a second time
  /// from where it will live: the same `../x` can stay inside the project and still leave the
  /// worktree when a folder on the way is a link in one checkout and not in the other.
  private static func copyLink(_ path: String, to rel: String, src: String, dst: String, into report: inout Report) {
    guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return }
    // Dangling links are dropped quietly, like any missing file.
    guard let real = realPath(path) else { return }
    guard !link.hasPrefix("/"), isInside(real, src), !entersGit(real, under: src) else {
      report.problems.append("\(rel): it links outside the project, so it wasn't copied")
      return
    }
    guard let target = target(rel, dst: dst, into: &report) else { return }
    defer { close(target.directory) }
    guard let folder = self.path(of: target.directory), let lands = resolve(link, from: folder),
      isInside(lands, dst), !entersGit(lands, under: dst)
    else {
      report.problems.append("\(rel): in the worktree it would link outside the worktree, so it wasn't copied")
      return
    }
    // Never follows or replaces what is at the name.
    if symlinkat(link, target.directory, target.leaf) == 0 {
      report.copied.append(rel)
    } else if errno == EEXIST {
      report.kept.append(rel)
    } else {
      report.problems.append("\(rel): \(String(cString: strerror(errno)))")
    }
  }

  private static func isInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
  }

  /// True when `path` (resolved, inside `root`) passes through a `.git` below `root`.
  private static func entersGit(_ path: String, under root: String) -> Bool {
    guard path.hasPrefix(root + "/") else { return false }
    return path.dropFirst(root.count).split(separator: "/").contains { $0.lowercased() == ".git" }
  }

  /// `realpath(3)`: every symlink resolved, nil when the path doesn't exist.
  private static func realPath(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
  }

  /// The resolved path of an open folder. (Not for files: one with several hard links can
  /// report any of its names.)
  private static func path(of fd: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
    return String(cString: buffer)
  }

  /// Where the relative link `link` leads from the resolved folder `folder`, following every
  /// link that exists on the way. What doesn't exist yet (the file a `.bin` link points at
  /// may be copied later) is taken literally. Nil when it can't be told (a dangling link).
  package static func resolve(_ link: String, from folder: String) -> String? {
    var current = folder
    for part in link.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." { continue }
      if part == ".." {
        current = (current as NSString).deletingLastPathComponent
        continue
      }
      let next = current == "/" ? "/" + part : current + "/" + part
      var st = stat()
      if lstat(next, &st) == 0, st.st_mode & S_IFMT == S_IFLNK {
        guard let real = realPath(next) else { return nil }
        current = real
      } else {
        current = next
      }
    }
    return current
  }

  // MARK: Command

  /// How the setup command was started.
  public enum CommandStart: Sendable, Equatable {
    /// No command configured.
    case none
    /// Running in tmux window `window` (an id such as `@3`), which this call created; its
    /// exit status will be written to `statusFile`.
    case started(statusFile: String, window: String)
    case failed(String)
  }

  /// Run the command in a tmux window of its own in the thread's terminal session on Walrus's
  /// socket, so the user sees it by opening the thread's terminal. It doesn't wait: the
  /// agent's first prompt goes out meanwhile. `intro` is printed first (what was copied).
  /// Synchronous but quick; call off the main thread.
  ///
  /// Either way the window ends as a shell in the worktree. With no terminal yet, it is the
  /// session's first. If the user already opened the terminal, nothing is typed into it
  /// (their shell may be anywhere by now: another folder, ssh, an editor, half a command):
  /// setup gets a second window in front of theirs, and leaving its shell returns to theirs.
  public func startCommand(
    session: String, cwd: String, intro: String = "", socket: String = Tmux.socket
  ) -> CommandStart {
    guard let command = normalized.command else { return .none }
    guard let tmux = Shell.which("tmux") else {
      return .failed("tmux isn't installed, so the setup command didn't run.")
    }
    let statusFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-setup-\(UUID().uuidString.lowercased()).status").path
    // `sh` drives it so the wrapper reads the same whatever the user's shell is; the command
    // itself runs in their own login shell, interactive so version managers set up in their
    // rc file (nvm, mise) are on PATH, exactly as if they had typed it.
    let script =
      #"cd -- "$4" || exit 1; printf '%s\n' "$3"; "${SHELL:-/bin/zsh}" -lic "$1"; s=$?; "#
      + #"printf '\n[worktree setup finished with exit status %s]\n' "$s"; printf '%s\n' "$s" > "$2"; "#
      + #"if [ -n "$5" ]; then printf '%s\n' "$5"; fi; exec "${SHELL:-/bin/zsh}" -l"#
    let header = (["Walrus worktree setup", intro, "$ " + command] as [String])
      .filter { !$0.isEmpty }.joined(separator: "\n")
    let exists = Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + session]).ok
    // Program and arguments go to tmux one by one. Given several, tmux runs them itself; a
    // single string would be parsed again by its `default-shell`, and fish doesn't read
    // POSIX quoting the way zsh and bash do.
    let hint = exists ? "Setup ran in a window of its own. Exit this shell (Ctrl-D) to return to yours." : ""
    let program = ["/bin/sh", "-c", script, "walrus-setup", command, statusFile, header, cwd, hint]
      .map(Tmux.argument)
    let window = ["-P", "-F", "#{window_id}"]
    let made: Shell.Result
    if exists {
      made = Shell.run([tmux, "-L", socket, "new-window", "-t", "=" + session + ":", "-n", "setup"] + window + program, cwd: cwd)
    } else {
      Tmux.ensureConf()
      made = Shell.run(
        [tmux, "-L", socket, "-f", Tmux.confURL.path, "new-session", "-d", "-s", session] + window + program, cwd: cwd)
    }
    let id = made.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard made.ok, id.hasPrefix("@") else {
      let why = made.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed("The setup command couldn't start\(why.isEmpty ? "." : ": \(why)")")
    }
    return .started(statusFile: statusFile, window: id)
  }

  /// Block until a `started` command writes its exit status. Nil when its window went away
  /// first (the user closed it, the thread was deleted), `cancelled` turned true or `timeout`
  /// passed. The status file is removed whichever way it ends.
  public static func waitForExit(
    statusFile: String, window: String, timeout: TimeInterval = 3600, socket: String = Tmux.socket,
    cancelled: () -> Bool = { false }
  ) -> Int32? {
    let deadline = Date().addingTimeInterval(timeout)
    defer { try? FileManager.default.removeItem(atPath: statusFile) }
    var ticks = 0
    while Date() < deadline, !cancelled() {
      if let text = try? String(contentsOfFile: statusFile, encoding: .utf8),
        let status = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
        return status
      }
      // Once a second is plenty for tmux; a cancel is noticed sooner.
      if ticks % 5 == 0, !Tmux.hasWindow(window, socket: socket) { return nil }
      ticks += 1
      Thread.sleep(forTimeInterval: 0.2)
    }
    return nil
  }

  /// The whole setup for one new worktree: copy, then start the command. A cancelled setup
  /// (its thread was deleted) stops copying and never starts the command.
  public func run(
    from source: String, to worktree: String, session: String, socket: String = Tmux.socket,
    cancelled: () -> Bool = { false }
  ) -> (report: Report, command: CommandStart) {
    let report = apply(from: source, to: worktree, cancelled: cancelled)
    guard !cancelled() else { return (report, .none) }
    return (report, startCommand(session: session, cwd: worktree, intro: report.summary(), socket: socket))
  }
}

/// The setups in flight, one per thread, so deleting a thread can stop its setup and know
/// it has stopped before the thread's terminal is cleaned up. Untracked, a setup still
/// copying when its thread was deleted would go on to start the command, and with it a new
/// terminal for a thread that no longer exists.
public enum WorktreeSetupRuns {
  private final class Run: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var task: Task<Void, Never>?
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var runs: [UUID: Run] = [:]

  /// Copy, start the command and wait for it, off the caller's thread. `report` gets the
  /// lines worth telling the user (refused entries, a command that failed), possibly twice:
  /// the copy's problems as soon as the command starts, the command's when it ends. Nothing
  /// is reported for a cancelled setup.
  public static func start(
    thread: UUID, setup: WorktreeSetup, from source: String, to worktree: String,
    session: String, socket: String = Tmux.socket,
    report: @escaping @Sendable ([String]) async -> Void
  ) {
    let run = Run()
    lock.lock()
    let previous = runs.updateValue(run, forKey: thread)
    // Set under the lock: a setup that ends at once must find itself registered.
    run.task = Task.detached(priority: .userInitiated) {
      defer { finished(thread, run) }
      let cancelled = { run.isCancelled }
      let done = setup.run(from: source, to: worktree, session: session, socket: socket, cancelled: cancelled)
      var failures = done.report.problems
      switch done.command {
      case .none: break
      case .failed(let why): failures.append(why)
      case .started(let statusFile, let window):
        // Report the copy first: the command may run for minutes.
        if !failures.isEmpty, !run.isCancelled { await report(failures) }
        failures = []
        let status = WorktreeSetup.waitForExit(statusFile: statusFile, window: window, socket: socket, cancelled: cancelled)
        if run.isCancelled {
          // The deleter may have swept the thread's terminals before this window existed.
          Tmux.killWindow(window, socket: socket)
        } else if let status, status != 0 {
          failures = ["The setup command exited with status \(status). Its output is in the thread's terminal (⌘J)."]
        }
      }
      if !failures.isEmpty, !run.isCancelled { await report(failures) }
    }
    lock.unlock()
    previous?.cancel()
  }

  private static func finished(_ thread: UUID, _ run: Run) {
    lock.withLock { if runs[thread] === run { runs[thread] = nil } }
  }

  /// Stop these threads' setups. Returns at once; each setup ends within moments and removes
  /// the window it made.
  public static func cancel(_ threads: some Sequence<UUID>) {
    for run in lock.withLock({ threads.compactMap { runs[$0] } }) { run.cancel() }
  }

  /// Stop these threads' setups and return once they have ended: after this, none of them
  /// will create or touch a terminal.
  public static func cancelAndWait(_ threads: some Sequence<UUID>) async {
    let stopping = lock.withLock { threads.compactMap { runs[$0] } }
    for run in stopping { run.cancel() }
    for run in stopping { await run.task?.value }
  }

  package static func isRunning(_ thread: UUID) -> Bool {
    lock.withLock { runs[thread] != nil }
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
///
/// A note is a receipt for the checkout that was made, not for its path: it records which
/// folder that was (device, inode, creation time), and a claim only succeeds while the same
/// folder is still there. A launch that was rolled back forgets its note, and even a note
/// that was left behind can't be claimed by a checkout someone later makes at the same path.
public enum FreshWorktrees {
  /// Which folder a note is for.
  private struct Receipt: Equatable {
    let device: Int32
    let inode: UInt64
    let born: Int
    let bornNanos: Int

    init?(_ path: String) {
      var st = stat()
      guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
      device = st.st_dev
      inode = UInt64(st.st_ino)
      born = st.st_birthtimespec.tv_sec
      bornNanos = st.st_birthtimespec.tv_nsec
    }
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var receipts: [String: Receipt] = [:]

  package static func note(_ path: String) {
    let key = Git.canonicalPath(path)
    let receipt = Receipt(key)
    lock.lock()
    receipts[key] = receipt
    lock.unlock()
  }

  /// The checkout at `path` was rolled back, or is about to be: it is no longer new.
  package static func forget(_ path: String) {
    let key = Git.canonicalPath(path)
    lock.lock()
    receipts[key] = nil
    lock.unlock()
  }

  /// True once for a worktree made by this process, while it is still the folder that was made.
  public static func claim(_ path: String) -> Bool {
    let key = Git.canonicalPath(path)
    lock.lock()
    let receipt = receipts.removeValue(forKey: key)
    lock.unlock()
    guard let receipt else { return false }
    return Receipt(key) == receipt
  }
}
