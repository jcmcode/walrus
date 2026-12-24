import Foundation

/// A sidebar row is a hint, never authorization to remove a checkout.
package struct WorktreeSummary: Identifiable, Sendable {
  package var checkout: GitWorktree
  package var base: String?
  package var baseTip: String?
  package var ahead: Int?
  package var behind: Int?
  package var conflicts: [String] = []
  package var dirty = false
  package var merged = false
  package var problem: String?
  package var users: [UUID] = []
  package var chat: UUID?
  package var owner: UUID?
  package var managed = false
  package var bytes: Int64?

  package init(_ checkout: GitWorktree) { self.checkout = checkout }

  /// A partial sum would promise space we couldn't measure.
  package static func totalBytes(_ rows: [Self]) -> Int64? {
    guard rows.allSatisfy({ $0.bytes != nil }) else { return nil }
    return rows.compactMap(\.bytes).reduce(0, +)
  }

  package var id: String { checkout.path }
  package var name: String { checkout.branch ?? (id as NSString).lastPathComponent }

  package func precedes(_ other: Self, working: Set<UUID>) -> Bool {
    func rank(_ row: Self) -> Int {
      if !working.isDisjoint(with: row.users) { return 4 }
      if row.refusal(busy: false, terminal: false) == nil { return 0 }
      if row.dirty || row.problem != nil { return 3 }
      return row.merged ? 1 : 2
    }
    return (rank(self), name, id) < (rank(other), other.name, other.id)
  }

  package func state(busy: Bool) -> String {
    if busy { return "In use" }
    if dirty { return "Unsaved changes" }
    if checkout.isDetached { return "Detached HEAD" }
    if problem != nil { return "Unavailable" }
    if merged { return "Merged" }
    if !conflicts.isEmpty, let base { return "Conflicts with \(base)" }
    return ahead == 0 ? "No new commits" : "Ready to merge"
  }

  package var help: String {
    var lines = [id]
    if let base, let ahead, let behind { lines.append("\(ahead) ahead, \(behind) behind \(base)") }
    if checkout.isLocked { lines.append("Locked") }
    if let problem { lines.append(problem) }
    return (lines + conflicts).joined(separator: "\n")
  }

  package func refusal(busy: Bool, terminal: Bool) -> String? {
    if !managed { return "Outside this project's worktree folder." }
    if checkout.isLocked { return "Locked." }
    if checkout.isPrunable || checkout.isDetached || checkout.isBare { return "Not a linked checkout on a branch." }
    if let problem { return problem }
    if busy { return "An agent is working." }
    if terminal { return "A terminal is running." }
    if dirty { return "Unsaved changes." }
    guard merged, ahead == 0, let base, checkout.branch != base, baseTip != nil else {
      return "No confirmed merge into the base."
    }
    return nil
  }
}

/// One scan per project. In particular, every row compares against the same base commit.
/// Keep merge-tree results across refreshes, but never cache a refusal to read Git state.
package struct WorktreeScan: Sendable {
  private struct Tips: Hashable { let branch, base: String }
  private var cache: [Tips: [String]] = [:]
  package init() {}

  package mutating func rows(
    repo: String, root: String, checkouts: [GitWorktree], threads: [ThreadInfo]
  ) -> [WorktreeSummary] {
    let base = Git.baseBranch(repo)
    let tip = base.flatMap { Git.commitID(repo, "refs/heads/" + $0) }
    guard let main = Git.mainWorktreePath(repo) else { return [] }
    let folder = Git.checkoutKey(Git.worktreeFolder(repo: main, root: root))
    let paths = threads.map { thread in
      let cwd = Git.checkoutKey(thread.cwd)
      let root = thread.worktreePath.map(Git.checkoutKey) ?? cwd
      return (thread, cwd, root)
    }
    var rows: [WorktreeSummary] = []
    var used = Set<Tips>()
    for wt in checkouts {
      if Task.isCancelled { return [] }
      var row = WorktreeSummary(wt)
      row.base = base
      row.baseTip = tip
      let key = Git.checkoutKey(wt.path)
      row.managed = Git.isManagedWorktree(path: key, folder: folder)
      func inside(_ path: String) -> Bool { Git.containsCheckoutKey(key, path) }
      let users = paths.filter { inside($0.1) || ($0.0.isWorktree && inside($0.2)) }
      row.users = users.map { $0.0.id }
      let chats = users.filter { !$0.0.isHidden && $0.2 == key }.map { $0.0 }.sorted { $0.created > $1.created }
      row.owner = chats.first(where: \.isWorktree)?.id
      row.chat = chats.first?.id
      do {
        try Git.inspectWorktree(&row, repo: repo)
        if let head = wt.head, let tip, (row.ahead ?? 0) > 0, (row.behind ?? 0) > 0, !wt.isDetached {
          let pair = Tips(branch: head, base: tip)
          used.insert(pair)
          if cache[pair] == nil {
            cache[pair] = try Git.prospectiveMerge(repo, onto: tip, incoming: head).get().conflicts
          }
          row.conflicts = cache[pair] ?? []
        }
      } catch { row.problem = error.message }
      rows.append(row)
    }
    cache = cache.filter { used.contains($0.key) }
    return rows
  }
}

extension Git {
  /// Both arguments are checkout keys, including for checkouts without a chat.
  package static func isManagedWorktree(path: String, folder: String) -> Bool {
    containsCheckoutKey(folder, path, includingRoot: false)
  }

  package static func linkedWorktrees(_ repo: String, registrations: [GitWorktree]? = nil) -> [GitWorktree] {
    let project = checkoutKey(repo)
    return (registrations ?? worktrees(repo)).dropFirst().filter { !$0.isBare && !$0.removalInProgress && !containsCheckoutKey(checkoutKey($0.path), project) }
  }

  fileprivate static func inspectWorktree(_ row: inout WorktreeSummary, repo: String) throws(GitError) {
    let wt = row.checkout
    guard !wt.isPrunable, let head = wt.head, existingRealPath(wt.path) == wt.path,
      entryExists(wt.path + "/.git") else { throw GitError("Missing worktree or HEAD.") }
    let status = g(wt.path, ["--no-optional-locks", "-c", "core.fsmonitor=false", "status", "--porcelain=v1",
                            "-z", "--untracked-files=normal", "--ignore-submodules=none"])
    guard status.ok, status.stderr.isEmpty else { throw fail(status) }
    row.dirty = !status.stdout.isEmpty
    guard let tip = row.baseTip else { throw GitError("Couldn't read the base branch.") }
    let counts = try checked(g(repo, ["--no-optional-locks", "rev-list", "--left-right", "--count", "\(head)...\(tip)"]))
      .split(separator: "\t")
    guard counts.count == 2, let ahead = Int(counts[0]), let behind = Int(counts[1]) else {
      throw GitError("Couldn't compare commits.")
    }
    row.ahead = ahead
    row.behind = behind
    guard ahead == 0, let branch = wt.branch, branch != row.base, !wt.isDetached else { return }

    // An ancestor test alone also accepts a branch made five seconds ago. Require evidence
    // of a commit on this branch. Expired or disabled reflogs and squash merges stay out.
    let log = try checked(g(repo, ["--no-optional-locks", "reflog", "show", "-1", "--format=%H%x00%gs", "refs/heads/" + branch]))
    row.merged = log.hasPrefix(head + "\0commit: ") || log.hasPrefix(head + "\0commit (")
    // A rebase can drop every patch. Require both a prior commit made on this branch
    // and a surviving tip beyond the exact onto commit Git recorded.
    guard !row.merged, log.hasPrefix(head + "\0rebase (finish): "),
      let onto = log.components(separatedBy: " onto ").last, onto.count == head.count,
      onto.allSatisfy(\.isHexDigit), onto != head else { return }
    let previous = try checked(g(repo, ["--no-optional-locks", "reflog", "show", "-1", "--format=%H",
      "--extended-regexp", "--grep-reflog=^commit(: | \\()", "refs/heads/" + branch]))
    row.merged = !previous.isEmpty
  }
}

/// Extra constraints on the existing recovery path. A bulk removal must never escalate to
/// --force, even when the fresh index discovers edits that porcelain status missed.
package struct ListedWorktreeRemoval {
  package let row: WorktreeSummary
  package let repo: String
  /// Nil only for a single checkout explicitly named by the user.
  package let managedRoot: String?
  package let terminalNames: Set<String>
  package var processes: (String) -> [CheckoutProcesses.Running]? = { CheckoutProcesses.running(in: $0) }

  package init(_ row: WorktreeSummary, repo: String, managedRoot: String?, terminalNames: Set<String> = []) {
    self.row = row
    self.repo = repo
    self.managedRoot = managedRoot
    self.terminalNames = terminalNames
  }

  package func check() throws(GitError) {
    let bulk = managedRoot != nil
    guard let head = row.checkout.head, let main = Git.mainWorktreePath(repo) else { throw GitError("Missing HEAD.") }
    let skills = try Git.holdSkills(row.id, common: Git.checked(Git.g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"])))
    skills?.release()  // `remove` checks again and holds on to it
    if bulk { try skills?.refuseLeftovers() }
    let inventory = try Git.inspectRemoval(row.id, exempt: skills?.exempt(bulk: bulk) ?? [])
    try checkRegistration()
    _ = try Git.WorktreeContents(row.id, main: main, head: head, cleanOnly: bulk,
                                 bulk: bulk, inventory: inventory)
  }

  func checkRegistration() throws(GitError) {
    let path = row.id
    guard Git.existingRealPath(path) == path, !row.checkout.isLocked, !row.checkout.isPrunable,
      Git.linkedWorktrees(repo).contains(row.checkout),
      let top = Git.topLevel(path), Git.checkoutKey(top) == Git.checkoutKey(path),
      let main = Git.mainWorktreePath(repo), let registered = Git.mainWorktreePath(path),
      Git.checkoutKey(registered) == Git.checkoutKey(main),
      let dir = Git.absoluteGitDir(path), let files = try? FileManager.default.contentsOfDirectory(atPath: dir),
      Set(files).isDisjoint(with: Git.inProgressOperations + ["index.lock"])
    else { throw GitError("Checkout changed, locked, unreadable or in the middle of a Git operation.") }
    guard let managedRoot else { return }
    let folder = Git.worktreeFolder(repo: main, root: managedRoot)
    guard let resolved = Git.existingRealPath(folder), Git.isManagedWorktree(path: Git.checkoutKey(path), folder: Git.checkoutKey(resolved)),
      let base = row.base, let tip = row.baseTip, Git.baseBranch(repo) == base,
      Git.commitID(repo, "refs/heads/" + base) == tip else {
      throw GitError("The worktree folder or base branch changed or couldn't be read.")
    }
    var fresh = WorktreeSummary(row.checkout)
    fresh.base = base
    fresh.baseTip = tip
    fresh.managed = true
    try Git.inspectWorktree(&fresh, repo: repo)
    if let reason = fresh.refusal(busy: false, terminal: false) { throw GitError(reason) }
  }

  /// Do the expensive checks before asking any agents or language servers to stop.
  /// A successful preflight never substitutes for the checks after they exit.
  package func preflight() throws(GitError) {
    try checkActivity()
    try check()
  }

  func checkActivity() throws(GitError) {
    if managedRoot != nil, !terminalNames.isEmpty {
      guard let running = Tmux.checkedSessions() else { throw GitError("Couldn't check running terminals.") }
      guard let folders = Tmux.checkedFolderSessions(in: row.id) else { throw GitError("Couldn't check folder terminals.") }
      if hasTerminal(running) || !folders.isEmpty { throw GitError("A terminal is running.") }
    }
    guard let processes = processes(row.id) else {
      throw GitError("Couldn't check for running processes.")
    }
    if let first = processes.first { throw GitError("\(first.command) is still running in the worktree.") }
  }

  package func hasTerminal(_ sessions: [String]) -> Bool {
    sessions.contains { name in terminalNames.contains { name == $0 || name.hasPrefix($0 + "-") } }
  }

  package func remove() -> Result<String?, GitError> {
    return Git.removeWorktreeKeepingThreads(path: row.id, listed: self)
  }
}

/// A single low-priority caller can stop between entries. Count allocated blocks, including
/// hidden build output, once per inode. APFS clones can still share those blocks.
package actor WorktreeSizes {
  package static let shared = WorktreeSizes()
  private var known: [String: (head: String?, bytes: Int64, date: Date)] = [:]

  package func size(_ tree: GitWorktree, refresh: Bool) -> Int64? {
    if !refresh, let hit = known[tree.path], hit.head == tree.head, hit.date.timeIntervalSinceNow > -300 {
      return hit.bytes
    }
    known[tree.path] = nil
    guard !Task.isCancelled, let bytes = Self.allocated(tree.path) else { return nil }
    known[tree.path] = (tree.head, bytes, Date())
    return bytes
  }

  package static func allocated(_ path: String, beforeStat: ((String) -> Void)? = nil) -> Int64? {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
    let device = info.st_dev
    var total = info.st_blocks * 512
    var links = Set<ino_t>()
    var failed = false
    guard let entries = FileManager.default.enumerator(
      at: URL(fileURLWithPath: path), includingPropertiesForKeys: [],
      errorHandler: { _, error in
        if (error as? CocoaError)?.code == .fileReadNoSuchFile || (error as? POSIXError)?.code == .ENOENT { return true }
        failed = true
        return false
      }
    ) else { return nil }
    for case let url as URL in entries {
      guard !Task.isCancelled else { return nil }
      beforeStat?(url.path)
      let failure = url.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
      if failure != 0 {
        if failure == ENOENT { continue }
        return nil
      }
      let type = info.st_mode & S_IFMT
      if info.st_dev != device { entries.skipDescendants(); continue }
      if type == S_IFLNK { entries.skipDescendants() }
      if type != S_IFDIR, info.st_nlink > 1, !links.insert(info.st_ino).inserted { continue }
      total += info.st_blocks * 512
    }
    return failed ? nil : total
  }
}
