import Foundation

/// What a project does to a new worktree so an agent doesn't start in a checkout that can't build:
/// copy untracked files (`.env`) from the main checkout, then run a shell command.
///
/// Stored only in the user's own Walrus state (`Project.worktreeSetup`), never read from the
/// repository: a cloned repo must not be able to run code, or pull files out of the main checkout.
public struct WorktreeSetup: Codable, Hashable, Sendable {
  /// Paths or globs relative to the main checkout.
  public var copy: [String]
  /// Run in the new worktree by the user's login shell. Nil or blank runs nothing.
  public var command: String?
  /// Threads started on a pull request from a fork: neither their worktrees nor any derived from
  /// them get this setup, which would copy the user's local files next to a contributor's code and
  /// run it. Kept with the setup so it reaches the session host. Recorded even without a setup, as
  /// one may be added later. Older builds omit it.
  public var withheld: [UUID]?

  public init(copy: [String] = [], command: String? = nil, withheld: [UUID]? = nil) {
    self.copy = copy
    self.command = command
    self.withheld = withheld
  }

  /// An unreadable field reads as unset; it must not cost the project.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    copy = ((try? c.decodeIfPresent([String].self, forKey: .copy)) ?? nil) ?? []
    command = (try? c.decodeIfPresent(String.self, forKey: .command)) ?? nil
    withheld = (try? c.decodeIfPresent([UUID].self, forKey: .withheld)) ?? nil
  }

  /// Trimmed, with blanks dropped.
  public var normalized: WorktreeSetup {
    let cmd = command?.trimmingCharacters(in: .whitespacesAndNewlines)
    return WorktreeSetup(
      copy: copy.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
      command: cmd?.isEmpty == false ? cmd : nil,
      withheld: withheld?.isEmpty == false ? withheld : nil)
  }

  /// Nothing to copy or run.
  public var isEmpty: Bool {
    let n = normalized
    return n.copy.isEmpty && n.command == nil
  }

  /// Nothing worth storing at all.
  public var isBlank: Bool { isEmpty && withheld?.isEmpty != false }

  // MARK: Withholding

  /// Past this, the oldest marks of threads that no longer exist go first; a thread that exists
  /// always keeps its mark.
  package static let maxWithheld = 2_000

  public mutating func withhold(_ thread: UUID, isLive: (UUID) -> Bool = { _ in false }) {
    var list = withheld ?? []
    guard !list.contains(thread) else { return }
    list.append(thread)
    var excess = list.count - Self.maxWithheld
    if excess > 0 {
      list.removeAll { id in
        guard excess > 0, id != thread, !isLive(id) else { return false }
        excess -= 1
        return true
      }
    }
    withheld = list
  }

  /// `thread`, or any thread it descends from, had setup withheld. The owner chain is followed by
  /// id, so a deleted parent still counts.
  public func isWithheld(for thread: ThreadInfo, lookup: (UUID) -> ThreadInfo?) -> Bool {
    guard let list = withheld, !list.isEmpty else { return false }
    var current = thread
    // A damaged index could make the chain a loop.
    for _ in 0..<64 {
      if list.contains(current.id) { return true }
      guard let parent = current.parentThreadID else { return false }
      if list.contains(parent) { return true }
      guard let next = lookup(parent) else { return false }
      current = next
    }
    return false
  }

  // MARK: Copying

  /// Sources that don't exist are skipped without a line: a setup lists files that may not be there
  /// (`.env.local`).
  public struct Report: Sendable, Equatable {
    /// Relative to the worktree.
    public var copied: [String] = []
    /// Already present in the worktree (tracked, or made by a checkout hook).
    public var kept: [String] = []
    /// One readable line per refused or failed entry.
    public var problems: [String] = []
    /// The folder at the worktree's path isn't the one that was claimed: nothing was copied, and
    /// the command must not run.
    public var folderReplaced = false

    public init() {}

    public func summary(limit: Int = 8) -> String {
      var lines: [String] = []
      func list(_ paths: [String]) -> String {
        paths.prefix(limit).joined(separator: ", ") + (paths.count > limit ? " and \(paths.count - limit) more" : "")
      }
      if !copied.isEmpty { lines.append("Copied \(list(copied)).") }
      if !kept.isEmpty { lines.append("Already there, left alone: \(list(kept)).") }
      lines += problems.prefix(limit)
      if problems.count > limit { lines.append("… and \(problems.count - limit) more problems.") }
      return lines.joined(separator: "\n")
    }
  }

  /// A mistyped entry (`*` at the root of a big repo) must not fill the disk or hold the command
  /// up.
  package static let maxFiles = 50_000

  /// Copy the listed files from `source` (the main checkout) into `destination` (the new worktree).
  /// Nothing is overwritten, read from outside `source` or written outside `destination`, judged by
  /// where a path really leads, not its spelling. Git's own files are never read or written.
  /// Synchronous: call off the main thread.
  ///
  /// The folder opened must be `folder`, the claimed worktree's receipt
  /// (`FreshWorktrees.claimedFolder`): one moved since gets nothing (`Report.folderReplaced`).
  public func apply(
    from source: String, to destination: String, folder: FreshWorktrees.Folder? = nil,
    excluding: [String] = [], cancelled: () -> Bool = { false }
  ) -> Report {
    var report = Report()
    let entries = normalized.copy
    guard !entries.isEmpty else { return report }
    guard let src = Git.existingRealPath(source), let dst = Git.existingRealPath(destination) else {
      report.problems.append("The project folder or the new worktree is missing; nothing was copied.")
      return report
    }
    guard src != dst else { return report }
    let trees = Trees(
      src: open(src, O_RDONLY | O_DIRECTORY | O_CLOEXEC), srcPath: src,
      dst: open(dst, O_RDONLY | O_DIRECTORY | O_CLOEXEC), dstPath: dst, excluding: excluding)
    defer {
      if trees.src >= 0 { close(trees.src) }
      if trees.dst >= 0 { close(trees.dst) }
    }
    // A root swapped since it was resolved is caught here.
    guard trees.src >= 0, trees.dst >= 0, Self.path(of: trees.src) == src, Self.path(of: trees.dst) == dst else {
      report.problems.append("The project folder or the new worktree is missing; nothing was copied.")
      return report
    }
    if let folder, !folder.matches(trees.dst) {
      report.folderReplaced = true
      report.problems.append(Self.folderReplacedMessage(destination))
      return report
    }
    var budget = Self.maxFiles
    for entry in entries {
      if let refusal = Self.refusal(for: entry) {
        report.problems.append("\(entry): \(refusal)")
        continue
      }
      for match in Self.glob(entry, in: src) {
        guard budget > 0, !cancelled() else { break }
        Self.copy(relative: match, trees: trees, budget: &budget, cancelled: cancelled, into: &report)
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

  /// Follows `path` wherever it leads.
  private static func opens(_ path: String, as folder: FreshWorktrees.Folder) -> Bool {
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return folder.matches(fd)
  }

  package static func folderReplacedMessage(_ path: String) -> String {
    "The new worktree at \(path) was moved or replaced before its setup started, so nothing was copied and the setup command didn't run."
  }

  /// Before looking at the disk.
  package static func refusal(for entry: String) -> String? {
    if entry.hasPrefix("/") || entry.hasPrefix("~") { return "only paths inside the project can be copied" }
    let parts = entry.split(separator: "/", omittingEmptySubsequences: true)
    if parts.contains("..") { return "\"..\" isn't allowed" }
    if parts.contains(where: { $0.lowercased() == ".git" }) { return "Git's own files are never copied" }
    if parts.isEmpty || parts.allSatisfy({ $0 == "." }) { return "names the whole project" }
    return nil
  }

  /// Relative paths under `root` matching `pattern` (already vetted by `refusal`).
  private static func glob(_ pattern: String, in root: String) -> [String] {
    // The root is literal even if its name has pattern characters.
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
      // A wildcard can land on what a literal entry may not name (`.g*`).
      if refusal(for: rel) == nil { out.append(rel) }
    }
    return out
  }

  /// Off in tests, to exercise the plain copy other file systems get.
  package nonisolated(unsafe) static var clonesFiles = true

  /// The two trees of a copy, each held open. Everything is reached from these descriptors one name
  /// at a time (`openat` with `O_NOFOLLOW`), so a folder swapped for a link meanwhile can't
  /// redirect a read or a write.
  private struct Trees {
    let src: Int32
    let srcPath: String
    let dst: Int32
    let dstPath: String
    let excluding: [String]

    func skip(_ rel: String) -> Bool {
      excluding.contains { rel == $0 || rel.hasPrefix($0 + "/") }
    }
  }

  private enum WalkError: Error {
    case missing
    case outside
    case git
    case failed(String)
  }

  /// An open folder and a name in it, or the folder itself (`leaf` nil). The owner closes
  /// `directory`.
  private struct Place {
    let directory: Int32
    let leaf: String?
  }

  private static func isGit(_ name: some StringProtocol) -> Bool { name.lowercased() == ".git" }

  private static func lastError() -> String { String(cString: strerror(errno)) }

  /// As written. Nil when it can't be read.
  private static func linkTarget(in folder: Int32, _ name: String) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
    let n = readlinkat(folder, name, &buffer, Int(MAXPATHLEN))
    guard n > 0 else { return nil }
    buffer[n] = 0
    return String(cString: buffer)
  }

  /// Follow `path` down from `root` without ever leaving it. Links are followed by hand: a relative
  /// one from where it is, an absolute one only if it points back into the tree, and `..` never
  /// climbs above `root`. `.git` is refused under its real name wherever it turns up. `create`
  /// makes missing folders (`mkdirat`, so only inside the tree). The last name is followed only
  /// with `followLast` (a source to read, not a name about to be created).
  private static func walk(
    root: Int32, rootPath: String, _ path: String, create: Bool, followLast: Bool
  ) -> Result<Place, WalkError> {
    var stack = [dup(root)]
    guard stack[0] >= 0 else { return .failure(.failed(lastError())) }
    func fail(_ error: WalkError) -> Result<Place, WalkError> {
      for fd in stack { close(fd) }
      return .failure(error)
    }
    var queue = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)[...]
    var hops = 0
    /// Splices a link's target into the names still to walk; an error when it leaves the tree.
    func follow(_ name: String) -> WalkError? {
      hops += 1
      guard hops <= 40 else { return .failed("too many links") }
      guard var target = linkTarget(in: stack[stack.count - 1], name) else { return .missing }
      if target.hasPrefix("/") {
        // Only where it leads matters (`/var/…` and `/private/var/…` are one place). The walk
        // restarts from the root, still name by name.
        guard let real = Git.existingRealPath(target) else { return .missing }
        guard real == rootPath || real.hasPrefix(rootPath + "/") else { return .outside }
        target = String(real.dropFirst(rootPath.count))
        while stack.count > 1 { close(stack.removeLast()) }
      }
      queue = (target.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + queue)[...]
      return nil
    }
    while let name = queue.popFirst() {
      let top = stack[stack.count - 1]
      if name == "." { continue }
      if name == ".." {
        guard stack.count > 1 else { return fail(.outside) }
        close(stack.removeLast())
        continue
      }
      if isGit(name) { return fail(.git) }
      var st = stat()
      let found = fstatat(top, name, &st, AT_SYMLINK_NOFOLLOW) == 0
      if queue.isEmpty {
        if found, st.st_mode & S_IFMT == S_IFLNK, followLast {
          if let error = follow(name) { return fail(error) }
          continue
        }
        while stack.count > 1 { close(stack.removeFirst()) }
        return .success(Place(directory: stack[0], leaf: name))
      }
      if found, st.st_mode & S_IFMT == S_IFLNK {
        if let error = follow(name) { return fail(error) }
        continue
      }
      if !found {
        guard create else { return fail(.missing) }
        // Lost a race to someone making the same folder: it is opened (not followed) next.
        if mkdirat(top, name, 0o755) != 0, errno != EEXIST { return fail(.failed(lastError())) }
      }
      let next = openat(top, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      // A link that appeared since is not followed: ELOOP ends the walk.
      guard next >= 0 else { return fail(errno == ENOENT ? .missing : errno == ELOOP ? .outside : .failed(lastError())) }
      stack.append(next)
    }
    // The path named the folder it ended in (`a/..`).
    while stack.count > 1 { close(stack.removeFirst()) }
    return .success(Place(directory: stack[0], leaf: nil))
  }

  /// A file, a symlink to something inside the project, or a folder's files.
  private static func copy(
    relative rel: String, trees: Trees, budget: inout Int, cancelled: () -> Bool, into report: inout Report
  ) {
    if trees.skip(rel) { return }
    let place: Place
    switch walk(root: trees.src, rootPath: trees.srcPath, rel, create: false, followLast: true) {
    case .success(let found): place = found
    // A dangling link, or one that vanished since the glob.
    case .failure(.missing): return
    case .failure(.outside):
      report.problems.append("\(rel): it leads outside the project, so it wasn't copied")
      return
    case .failure(.git):
      // The name passed `refusal`, but a link along it (`alias -> .git`) decides.
      report.problems.append("\(rel): it leads into Git's own files, so it wasn't copied")
      return
    case .failure(.failed(let why)):
      report.problems.append("\(rel): \(why)")
      return
    }
    defer { close(place.directory) }
    guard let leaf = place.leaf else {
      copyTree(place.directory, to: rel, trees: trees, budget: &budget, cancelled: cancelled, into: &report)
      return
    }
    var st = stat()
    guard fstatat(place.directory, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return }
    switch st.st_mode & S_IFMT {
    case S_IFREG:
      budget -= 1
      copyFile(in: place.directory, leaf, to: rel, trees: trees, into: &report)
    case S_IFDIR:
      let folder = openat(place.directory, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard folder >= 0 else { return }
      defer { close(folder) }
      copyTree(folder, to: rel, trees: trees, budget: &budget, cancelled: cancelled, into: &report)
    default:
      // A pipe, socket or device is never opened.
      break
    }
  }

  /// By hand instead of one recursive copy: every file is checked against both trees, and existing
  /// ones are kept while the rest still arrive.
  private static func copyTree(
    _ folder: Int32, to rel: String, trees: Trees, budget: inout Int, cancelled: () -> Bool,
    into report: inout Report
  ) {
    // The names first, so a deep tree doesn't hold a directory stream open per level.
    let listing = dup(folder)
    guard listing >= 0, let stream = fdopendir(listing) else {
      if listing >= 0 { close(listing) }
      return
    }
    var names: [String] = []
    while let entry = readdir(stream) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
      }
      if name != ".", name != "..", !isGit(name) { names.append(name) }
    }
    closedir(stream)
    for name in names.sorted() {
      guard budget > 0, !cancelled() else { return }
      let childRel = rel + "/" + name
      if trees.skip(childRel) { continue }
      var st = stat()
      guard fstatat(folder, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
      switch st.st_mode & S_IFMT {
      case S_IFDIR:
        let sub = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sub >= 0 else { continue }
        copyTree(sub, to: childRel, trees: trees, budget: &budget, cancelled: cancelled, into: &report)
        close(sub)
      case S_IFREG:
        budget -= 1
        copyFile(in: folder, name, to: childRel, trees: trees, into: &report)
      case S_IFLNK:
        budget -= 1
        copyLink(in: folder, name, to: childRel, trees: trees, into: &report)
      default:
        budget -= 1
      }
    }
  }

  /// The folder `rel` will be created in, with missing folders made on the way, and the name to
  /// create. Nil (and a report line) when the name exists or its folder leads out of the worktree.
  /// The caller closes `directory`.
  private static func target(_ rel: String, trees: Trees, into report: inout Report) -> (directory: Int32, leaf: String)? {
    switch walk(root: trees.dst, rootPath: trees.dstPath, rel, create: true, followLast: false) {
    case .success(let place):
      guard let leaf = place.leaf else {
        close(place.directory)
        return nil
      }
      // lstat, so a dangling link counts as already there.
      var st = stat()
      if fstatat(place.directory, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 {
        close(place.directory)
        report.kept.append(rel)
        return nil
      }
      return (place.directory, leaf)
    case .failure(.failed(let why)):
      report.problems.append("\(rel): \(why)")
    case .failure:
      // The checkout can contain a tracked symlink to anywhere.
      report.problems.append("\(rel): its folder in the worktree leads outside the worktree")
    }
    return nil
  }

  private static func copyFile(in folder: Int32, _ name: String, to rel: String, trees: Trees, into report: inout Report) {
    // Non-blocking: if the name became a pipe meanwhile, opening it must not wait for a writer.
    // Only a regular file is ever read.
    let source = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard source >= 0 else {
      if errno != ENOENT, errno != ELOOP { report.problems.append("\(rel): \(lastError())") }
      return
    }
    defer { close(source) }
    var st = stat()
    guard fstat(source, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return }
    guard let target = target(rel, trees: trees, into: &report) else { return }
    defer { close(target.directory) }
    // Instant, and shares the blocks (`node_modules`). Only ever creates: an existing name, even a
    // dangling link, fails with EEXIST.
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
    // Written under a temporary name, then given its real one, which is never replaced. On failure
    // only the temporary file is removed: whatever someone else put at the real name is theirs.
    let temporary = ".walrus-setup-\(UUID().uuidString.lowercased()).tmp"
    let out = openat(target.directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard out >= 0 else {
      report.problems.append("\(rel): \(lastError())")
      return
    }
    defer { close(out) }
    // Contents, mode, times and extended attributes.
    guard fcopyfile(source, out, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
      let why = lastError()
      unlinkat(target.directory, temporary, 0)
      report.problems.append("\(rel): \(why)")
      return
    }
    var published = renameatx_np(target.directory, temporary, target.directory, target.leaf, UInt32(RENAME_EXCL)) == 0
    if !published, errno != EEXIST {
      // Without exclusive rename: a hard link is exclusive too.
      published = linkat(target.directory, temporary, target.directory, target.leaf, 0) == 0
      if published { unlinkat(target.directory, temporary, 0) }
    }
    if published {
      report.copied.append(rel)
    } else {
      let (code, why) = (errno, lastError())
      unlinkat(target.directory, temporary, 0)
      if code == EEXIST { report.kept.append(rel) } else { report.problems.append("\(rel): \(why)") }
    }
  }

  /// Recreates a link inside a copied folder (`node_modules/.bin/*`) only if it is relative and
  /// stays inside the project: any other would hand the worktree a path into the rest of the disk.
  /// Judged again from where it will live, since a folder on the way can be a link in only one
  /// checkout.
  private static func copyLink(in folder: Int32, _ name: String, to rel: String, trees: Trees, into report: inout Report) {
    guard let link = linkTarget(in: folder, name) else { return }
    // Dangling links are dropped quietly, like any missing file.
    guard let here = path(of: folder), let real = Git.existingRealPath(here + "/" + name) else { return }
    guard !link.hasPrefix("/"), isInside(real, trees.srcPath), !entersGit(real, under: trees.srcPath) else {
      report.problems.append("\(rel): it links outside the project, so it wasn't copied")
      return
    }
    guard let target = target(rel, trees: trees, into: &report) else { return }
    defer { close(target.directory) }
    guard let folder = path(of: target.directory), let lands = resolve(link, from: folder),
      isInside(lands, trees.dstPath), !entersGit(lands, under: trees.dstPath)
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
      report.problems.append("\(rel): \(lastError())")
    }
  }

  private static func isInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
  }

  /// `path` is resolved and inside `root`.
  private static func entersGit(_ path: String, under root: String) -> Bool {
    guard path.hasPrefix(root + "/") else { return false }
    return path.dropFirst(root.count).split(separator: "/").contains { $0.lowercased() == ".git" }
  }

  /// Not for files: one with several hard links can report any of its names.
  private static func path(of fd: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
    return String(cString: buffer)
  }

  /// Where the relative `link` leads from the resolved `folder`, following every existing link.
  /// What doesn't exist yet (a `.bin` target may be copied later) is taken literally. Nil when it
  /// can't be told.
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
        guard let real = Git.existingRealPath(next) else { return nil }
        current = real
      } else {
        current = next
      }
    }
    return current
  }

  // MARK: Command

  public enum CommandStart: Sendable, Equatable {
    case none
    case started(Started)
    case failed(String)
  }

  /// The tmux window created for the command: its id (`@3`) with its session, since after a tmux
  /// server restart the same id can be another thread's window.
  public struct Started: Sendable, Equatable {
    /// For the command's exit status.
    public var statusFile: String
    public var session: String
    public var window: String
    /// The user's terminal was open on another window, which was left in front.
    public var inBackground: Bool
  }

  /// Also named in the notice that tells the user where the command runs.
  public static let windowName = "setup"

  /// Runs the command in its own tmux window in the thread's terminal session (⌘J,
  /// `Tmux.threadSessionName`). Not a terminal beside the chat (⌘T): only the window can make
  /// those, and this also runs in the session host. Doesn't wait: the agent's first prompt goes out
  /// meanwhile. `intro` is printed first. Synchronous but quick; call off the main thread.
  ///
  /// The window ends as a shell in the worktree. If the user already opened the terminal, nothing
  /// is typed into it (their shell may be anywhere): setup gets a second window behind theirs,
  /// brought to the front only if nobody is looking, since switching under someone typing would
  /// send their keystrokes to the setup command.
  ///
  /// With `folder`, the wrapper checks that the folder it changed into is the claimed one (device,
  /// inode, creation time): `cwd` is read again when tmux starts the window, and may lead
  /// elsewhere.
  public func startCommand(
    session: String, cwd: String, intro: String = "", folder: FreshWorktrees.Folder? = nil,
    socket: String = Tmux.socket, confDir: URL? = nil
  ) -> CommandStart {
    guard let command = normalized.command else { return .none }
    guard let tmux = Shell.which("tmux") else {
      return .failed("tmux isn't installed, so the setup command didn't run.")
    }
    let statusFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-setup-\(UUID().uuidString.lowercased()).status").path
    // Made empty now: the command only fills in a file that is still there, so one that finishes
    // after the waiter has gone leaves nothing behind.
    let placeholder = open(statusFile, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard placeholder >= 0 else { return .failed("The setup command couldn't start: \(String(cString: strerror(errno)))") }
    close(placeholder)
    // `sh` drives the wrapper whatever the user's shell is; the command runs in their login shell,
    // interactive so version managers set up in their rc file (nvm, mise) are on PATH.
    let script =
      #"cd -- "$4" || exit 1; "#
      + #"if [ -n "$6" ] && [ "$(/usr/bin/stat -f '%d %i %B' .)" != "$6" ]; then "#
      + #"printf '%s\n' "$7"; if [ -f "$2" ]; then printf 'replaced\n' > "$2"; fi; exit 1; fi; "#
      + #"printf '%s\n' "$3"; "${SHELL:-/bin/zsh}" -lic "$1"; s=$?; "#
      + #"printf '\n[worktree setup finished with exit status %s]\n' "$s"; "#
      + #"if [ -f "$2" ]; then printf '%s\n' "$s" > "$2"; fi; "#
      + #"if [ -n "$5" ]; then printf '%s\n' "$5"; fi; exec "${SHELL:-/bin/zsh}" -l"#
    let header = (["Walrus worktree setup", intro, "$ " + command] as [String])
      .filter { !$0.isEmpty }.joined(separator: "\n")
    let exists = Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + session]).ok
    // Given several arguments, tmux runs them itself; a single string would be parsed by its
    // `default-shell`, and fish doesn't read POSIX quoting.
    let hint = exists ? "Setup ran in a window of its own. Exit this shell (Ctrl-D) to return to yours." : ""
    let program = [
      "/bin/sh", "-c", script, "walrus-setup", command, statusFile, header, cwd, hint, folder?.shellIdentity ?? "",
      Self.folderReplacedMessage(cwd),
    ]
      .map(Tmux.argument)
    let printed = ["-P", "-F", "#{window_id} #{session_attached}"]
    let made: Shell.Result
    if exists {
      made = Shell.run(
        [tmux, "-L", socket, "new-window", "-d", "-t", "=" + session + ":", "-n", Self.windowName] + printed + program,
        cwd: cwd)
    } else {
      let dir = Tmux.confDir(for: socket, override: confDir)
      Tmux.ensureConf(in: dir)
      made = Shell.run(
        [tmux, "-L", socket, "-f", Tmux.confURL(in: dir).path, "new-session", "-d", "-s", session,
         "-c", Tmux.directoryArgument(cwd)] + printed + program,
        cwd: Tmux.serverDirectory)
    }
    let fields = made.stdout.split(whereSeparator: \.isWhitespace)
    guard made.ok, let id = fields.first.map(String.init), id.hasPrefix("@") else {
      try? FileManager.default.removeItem(atPath: statusFile)
      let why = made.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed("The setup command couldn't start\(why.isEmpty ? "." : ": \(why)")")
    }
    var inBackground = false
    if exists {
      // Nobody attached to interrupt, and whoever opens the terminal next should find the setup in
      // front.
      let attached = fields.count > 1 ? Int(fields[1]) ?? 1 : 1
      if attached == 0 {
        Shell.run([tmux, "-L", socket, "select-window", "-t", "=" + session + ":" + id])
      } else {
        inBackground = true
      }
    }
    return .started(Started(statusFile: statusFile, session: session, window: id, inBackground: inBackground))
  }

  public enum Exit: Sendable, Equatable {
    case exited(Int32)
    /// The user closed it, or the thread was deleted.
    case windowClosed
    case cancelled
    /// Left to finish, without a status file to write.
    case timedOut
    /// It wasn't the claimed worktree, so the command never ran.
    case folderReplaced
  }

  /// Blocks until the command writes its exit status, its window goes away, `cancelled` turns true
  /// or `timeout` passes. Always removes the status file.
  public static func waitForExit(
    _ started: Started, timeout: TimeInterval = 3600, socket: String = Tmux.socket,
    cancelled: () -> Bool = { false }
  ) -> Exit {
    let deadline = Date().addingTimeInterval(timeout)
    defer { try? FileManager.default.removeItem(atPath: started.statusFile) }
    var ticks = 0
    while Date() < deadline {
      if cancelled() { return .cancelled }
      if let answer = answer(in: started.statusFile) { return answer }
      // Once a second is plenty for tmux; a cancel is noticed sooner.
      if ticks % 5 == 0, !Tmux.hasWindow(started.window, in: started.session, socket: socket) {
        // A command that stops at once may have written its answer and closed the window since the
        // file was read above. Nothing writes to it after that.
        return answer(in: started.statusFile) ?? .windowClosed
      }
      ticks += 1
      Thread.sleep(forTimeInterval: 0.2)
    }
    return .timedOut
  }

  /// Nil while the file is still empty.
  private static func answer(in statusFile: String) -> Exit? {
    guard let text = try? String(contentsOfFile: statusFile, encoding: .utf8) else { return nil }
    let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return word == "replaced" ? .folderReplaced : Int32(word).map(Exit.exited)
  }

  /// Copy, then start the command, which a cancelled setup never does. Both steps check `folder`,
  /// the claimed worktree's identity.
  public func run(
    from source: String, to worktree: String, folder: FreshWorktrees.Folder? = nil, session: String,
    socket: String = Tmux.socket, confDir: URL? = nil, excluding: [String] = [], cancelled: () -> Bool = { false }
  ) -> (report: Report, command: CommandStart) {
    var report = apply(from: source, to: worktree, folder: folder, excluding: excluding, cancelled: cancelled)
    guard !cancelled(), !report.folderReplaced else { return (report, .none) }
    // With nothing to copy, the folder hasn't been checked yet.
    if let folder, normalized.copy.isEmpty, !Self.opens(worktree, as: folder) {
      report.folderReplaced = true
      report.problems.append(Self.folderReplacedMessage(worktree))
      return (report, .none)
    }
    return (
      report,
      startCommand(
        session: session, cwd: worktree, intro: report.summary(), folder: folder, socket: socket, confDir: confDir)
    )
  }
}

/// The setups in flight, one per thread, so deleting a thread can stop its setup before its
/// terminal is cleaned up. Otherwise a setup still copying would go on to open a terminal for a
/// thread that no longer exists.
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

  public struct Update: Sendable, Equatable {
    public var lines: [String]
    /// False for a plain notice (where the command is running).
    public var isFailure: Bool
  }

  /// Tests shorten it.
  package nonisolated(unsafe) static var commandTimeout: TimeInterval = 3600

  /// Copy, start the command and wait for it, off the caller's thread. `report` can be called
  /// several times: the copy's problems once the command starts, where the command went if it isn't
  /// in front, and how it failed. Nothing is reported for a cancelled setup. Setup only ever
  /// touches `folder` (`FreshWorktrees.claimedFolder`), wherever its path leads by then.
  public static func start(
    thread: UUID, setup: WorktreeSetup, from source: String, to worktree: String, folder: FreshWorktrees.Folder,
    session: String, socket: String = Tmux.socket, confDir: URL? = nil,
    skillDirectory: URL? = nil, report: @escaping @Sendable (Update) async -> Void
  ) {
    let run = Run()
    lock.lock()
    let previous = runs.updateValue(run, forKey: thread)
    // Under the lock: a setup that ends at once must find itself registered.
    run.task = Task.detached(priority: .userInitiated) {
      defer { finished(thread, run) }
      let cancelled = { run.isCancelled }
      var paths = [String]()
      var notices = [String]()
      if let skillDirectory, !setup.copy.isEmpty {
        do { paths = try SkillStore(directory: skillDirectory).checkedPaths(in: source) }
        catch {
          paths = [".agents/skills", ".claude/skills"]
          notices.append("Skipped skill folders because Walrus couldn’t verify its copies. " + error.localizedDescription)
        }
      }
      let done = setup.run(
        from: source, to: worktree, folder: folder, session: session, socket: socket, confDir: confDir,
        excluding: paths, cancelled: cancelled)
      var failures = notices + done.report.problems
      switch done.command {
      case .none: break
      case .failed(let why): failures.append(why)
      case .started(let started):
        // Report the copy first: the command may run for minutes.
        if !failures.isEmpty, !run.isCancelled { await report(Update(lines: failures, isFailure: true)) }
        failures = []
        if started.inBackground, !run.isCancelled {
          await report(Update(
            lines: [
              "The thread's terminal was already open, so the setup command is running in a second tmux window "
                + "(“\(WorktreeSetup.windowName)”) behind it, and nothing was typed into your shell. "
                + "To see it, press Ctrl-B then N in the thread's terminal panel (⌘J)."
            ], isFailure: false))
        }
        switch WorktreeSetup.waitForExit(started, timeout: commandTimeout, socket: socket, cancelled: cancelled) {
        case .exited(let status) where status != 0:
          failures = ["The setup command exited with status \(status). Its output is in the thread's terminal panel (⌘J)."]
        case .timedOut:
          failures = [
            "The setup command is still running after \(Int(commandTimeout / 60)) minutes. Walrus has stopped waiting "
              + "for it and won't report how it ends; it is still in the thread's terminal panel (⌘J)."
          ]
        case .folderReplaced:
          failures = [WorktreeSetup.folderReplacedMessage(worktree)]
        case .exited, .windowClosed, .cancelled:
          break
        }
        if run.isCancelled {
          // The deleter may have swept the thread's terminals before this window existed.
          Tmux.killWindow(started.window, in: started.session, socket: socket)
        }
      }
      if !failures.isEmpty, !run.isCancelled { await report(Update(lines: failures, isFailure: true)) }
    }
    lock.unlock()
    previous?.cancel()
  }

  private static func finished(_ thread: UUID, _ run: Run) {
    lock.withLock { if runs[thread] === run { runs[thread] = nil } }
  }

  /// Returns at once; each setup ends within moments and removes its window.
  public static func cancel(_ threads: some Sequence<UUID>) {
    for run in lock.withLock({ threads.compactMap { runs[$0] } }) { run.cancel() }
  }

  /// Once this returns, none of them will create or touch a terminal.
  public static func cancelAndWait(_ threads: some Sequence<UUID>) async {
    let stopping = lock.withLock { threads.compactMap { runs[$0] } }
    for run in stopping { run.cancel() }
    for run in stopping { await run.task?.value }
  }

  package static func isRunning(_ thread: UUID) -> Bool {
    lock.withLock { runs[thread] != nil }
  }
}

/// Shown in the notification feed under the subagent's owning thread.
public struct WorktreeSetupNotice: Codable, Equatable, Sendable {
  public var thread: ThreadInfo
  /// Nil when setup was skipped because the worktree derives from a fork pull request.
  public var lines: [String]?
  public var isFailure = false

  public var isForkSkip: Bool { lines == nil }
}

/// Worktrees this process created that no thread has claimed yet.
///
/// Setup must run once per worktree Walrus makes, and never for one it merely reuses. That is
/// decided deep inside each creation path, so `Git` notes every worktree it adds and hands the
/// creating launch a single-use `Token`, which claiming requires. Setup waits for the claim: an
/// abandoned launch discards its checkout only while pristine, and copied files would make it look
/// used.
///
/// A note is a receipt for the launch and the folder made (device, inode, creation time): a
/// concurrent launch that reuses the checkout has no token, a rolled-back launch forgets its note,
/// and a later checkout at the same path can't inherit it.
public enum FreshWorktrees {
  /// Single use: claiming requires this exact token.
  public struct Token: Hashable, Sendable {
    fileprivate let id: UUID
    fileprivate let path: String
    fileprivate let folder: Folder
    fileprivate var receiptFile: URL? = nil
  }

  /// The identity setup carries from the claim to the copy and the command, so neither acts on
  /// whatever the path leads to later.
  public struct Folder: Codable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let born: Int
    let bornNanos: Int

    /// Not one a link there leads to.
    package init?(_ path: String) {
      var st = stat()
      guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
      self.init(st)
    }

    private init(_ st: stat) {
      device = st.st_dev
      inode = UInt64(st.st_ino)
      born = st.st_birthtimespec.tv_sec
      bornNanos = st.st_birthtimespec.tv_nsec
    }

    package func matches(_ fd: Int32) -> Bool {
      var st = stat()
      guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
      return Folder(st) == self
    }

    /// As `/usr/bin/stat -f '%d %i %B'` prints it, for the command's wrapper.
    package var shellIdentity: String { "\(UInt32(bitPattern: device)) \(inode) \(born)" }
  }

  /// The task saves its launch ID before git runs. Only a successful creation writes a receipt
  /// under that ID, in Walrus state outside the checkout.
  package struct Recovery: Sendable {
    private let directory: URL

    package init(launchID: UUID, stateURL: URL) {
      directory = stateURL.deletingLastPathComponent().appendingPathComponent("ramble-worktree-receipts")
        .appendingPathComponent(launchID.uuidString)
    }

    private struct Receipt: Codable {
      let path: String
      let branch: String
      let folder: Folder
    }

    /// Each file belongs to one creation. A retry only reads it, so unlinking it at claim time also
    /// consumes every copy of the token in other processes.
    fileprivate func save(_ token: Token, branch: String) -> Token? {
      let receipt = Receipt(path: token.path, branch: branch, folder: token.folder)
      let file = directory.appendingPathComponent(token.id.uuidString)
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(receipt).write(to: file, options: .atomic)
        var saved = token
        saved.receiptFile = file
        return saved
      } catch { return nil }
    }

    /// A new creation has its own immutable file, even after replacing a previous checkout. A stale
    /// token can only consume its original file.
    package func recover(at path: String, branch: String) -> Token? {
      guard let folder = Folder(path),
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      else { return nil }
      let key = Git.canonicalPath(path)
      for file in files {
        guard let id = UUID(uuidString: file.lastPathComponent), let data = try? Data(contentsOf: file),
          let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
          receipt.path == key, receipt.branch == branch, receipt.folder == folder
        else { continue }
        return Token(id: id, path: key, folder: receipt.folder, receiptFile: file)
      }
      return nil
    }

    package func discard() { try? FileManager.default.removeItem(at: directory) }
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var entries: [String: UUID] = [:]

  @discardableResult
  package static func note(_ path: String, branch: String? = nil, recovery: Recovery? = nil) -> Token? {
    let key = Git.canonicalPath(path)
    guard let folder = Folder(path) else { return nil }
    let token = Token(id: UUID(), path: key, folder: folder)
    if let recovery, let branch, let saved = recovery.save(token, branch: branch) { return saved }
    // A failed receipt write still lets this process claim its own creation.
    lock.withLock { entries[key] = token.id }
    return token
  }

  /// The checkout was rolled back, or is about to be. With `token`, only that creation's receipt is
  /// forgotten.
  package static func forget(_ path: String, token: Token? = nil) {
    let key = Git.canonicalPath(path)
    if let token, let file = token.receiptFile {
      if token.path == key { unlink(file.path) }
      return
    }
    lock.withLock {
      if token == nil || entries[key] == token?.id { entries[key] = nil }
    }
  }

  /// True once for the creation that produced `token`, while the same folder is still at `path`.
  public static func claim(_ token: Token?, at path: String) -> Bool {
    claimedFolder(token, at: path) != nil
  }

  /// Setup checks every later step against the returned folder.
  public static func claimedFolder(_ token: Token?, at path: String) -> Folder? {
    guard let token else { return nil }
    let key = Git.canonicalPath(path)
    guard token.path == key else { return nil }
    if let file = token.receiptFile {
      // Serialize consumers on the receipt itself: on macOS simultaneous unlinks can both succeed.
      // A second opener loses the lock or sees a missing file.
      let fd = open(file.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return nil }
      defer { close(fd) }
      guard unlink(file.path) == 0 else { return nil }
    } else {
      let claimed = lock.withLock {
        guard entries[key] == token.id else { return false }
        entries[key] = nil
        return true
      }
      guard claimed else { return nil }
    }
    return Folder(path) == token.folder ? token.folder : nil
  }
}
