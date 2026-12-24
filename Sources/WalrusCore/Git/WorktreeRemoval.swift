import Foundation

extension Git {
  /// Both the app and its host set this once, before accepting work. Standalone
  /// tools and isolated renders must never discover the user's pending removals.
  static var removalDirectory = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-removals-\(UUID())")
  public static func configureRemovalRecovery(beside state: URL) {
    let support = state.deletingLastPathComponent()
    removalDirectory = support.appendingPathComponent("worktree-removals")
    removalSkills = SkillStore(directory: support)
  }

  /// Set with the journal's folder, so no removal in the app or the session host can skip
  /// the skill check by forgetting to pass a store.
  static var removalSkills: SkillStore?

  static func holdSkills(_ path: String, common: String, _ store: SkillStore? = nil) throws(GitError) -> SkillRemoval? {
    guard let store = store ?? removalSkills else { return nil }
    do { return try SkillRemoval(path, common: common, store: store) }
    catch { throw keptForSkills(error) }
  }

  static func keptForSkills(_ error: Error) -> GitError {
    GitError("Couldn’t check or save the worktree’s skill files. \(error.localizedDescription)")
  }

  package enum RemovalStep: String, CaseIterable {
    case prepared, skills, branch, notes, locked, moved, verified, unregistered, committed, deleting, deleted, finished
  }
  /// Tests kill an isolated helper exactly between durable steps.
  package static var removalCheckpoint: ((RemovalStep) -> Void)?

  static func journalURL(_ path: String) -> URL {
    removalDirectory.appendingPathComponent((removedWorktreeRefBases(path)[0] as NSString).lastPathComponent + ".json")
  }

  public static func removalPending(_ path: String) -> Bool {
    (path as NSString).pathComponents.contains { $0.hasPrefix(".walrus-removing-") } || entryExists(journalURL(path).path)
      || entryExists(recreateURL(path).path)
  }

  /// An unfinished removal gave up this path, but its checkout can still come back (`separateRecord`).
  /// A dismissed one doesn't count: its record stays for good.
  static func removalSetAside(_ path: String) -> Bool {
    let name = journalURL(path).lastPathComponent + "."
    return ((try? FileManager.default.contentsOfDirectory(atPath: removalDirectory.path)) ?? [])
      .contains { $0.hasPrefix(name) && $0.hasSuffix(".json") }
  }

  /// O_EXLOCK is released by the kernel on a crash. Never unlink a lock file
  /// another process might already have opened. Recreate takes this same lock.
  static func removalLock(_ path: String) throws(GitError) -> Int32 {
    guard !Git.path(removalDirectory.path, isInside: path) else {
      throw GitError("Move Walrus’s state folder outside \(path) before removing this worktree.")
    }
    if !entryExists(removalDirectory.path) {
      do {
        try FileManager.default.createDirectory(at: removalDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
      } catch { throw GitError("Cannot create \(removalDirectory.path). \(error.localizedDescription)") }
    }
    guard let fd = try openRemovalLock(path) else { throw GitError("Another process is handling \(path).") }
    return fd
  }

  static func openRemovalLock(_ path: String) throws(GitError) -> Int32? {
    try openRemovalLock(record: journalURL(path).path)
  }

  /// The name comes from the volume's case rules. While its disk is away only the record has it.
  static func openRemovalLock(record: String) throws(GitError) -> Int32? {
    let file = record + ".lock"
    let fd = open(file, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
    if fd < 0 && errno == EWOULDBLOCK { return nil }
    guard fd >= 0 else { throw removalError("Cannot open \(file)") }
    return fd
  }

  static func removalError(_ message: String, code: Int32 = errno) -> GitError {
    GitError("\(message). \(String(cString: strerror(code))).")
  }

  /// Device numbers are local to a mount. A reopened folder also has to match
  /// the saved volume, file number and creation timestamp, including nanoseconds.
  struct DirectoryID: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let birth: Int
    let nanos: Int?
    let volume: String?

    init(_ path: String) throws(GitError) {
      var s = stat()
      guard lstat(path, &s) == 0 else { throw removalError("Cannot identify \(path)") }
      guard s.st_mode & S_IFMT == S_IFDIR,
        let uuid = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
        !uuid.isEmpty else { throw GitError("Cannot identify the disk or folder at \(path).") }
      volume = uuid
      device = s.st_dev
      inode = s.st_ino
      birth = s.st_birthtimespec.tv_sec
      nanos = s.st_birthtimespec.tv_nsec
    }

    func matches(_ path: String, opened: stat? = nil) -> Bool {
      guard let live = try? DirectoryID(path), live.volume == volume, live.inode == inode,
        live.birth == birth, live.nanos == nanos else { return false }
      guard let opened else { return true }
      return live.device == opened.st_dev && inode == opened.st_ino &&
        birth == opened.st_birthtimespec.tv_sec && nanos == opened.st_birthtimespec.tv_nsec
    }

    /// True only when this folder can't be at `path` any more: the nearest folder that exists
    /// is on the same disk, and it isn't this one. With the disk disconnected that folder is on
    /// another one, and anything unreadable proves nothing.
    func vanished(from path: String) -> Bool {
      guard let volume, path.hasPrefix("/"), !matches(path) else { return false }
      var nearest = path
      while !entryExists(nearest) {
        guard nearest != "/" else { return false }
        nearest = (nearest as NSString).deletingLastPathComponent
      }
      guard existingRealPath(nearest) == nearest, let live = try? DirectoryID(nearest) else { return false }
      return live.volume == volume
    }
  }

  /// Only a record in Walrus's private state can authorize recovery. Never infer a
  /// deletion from an oddly named folder, Git config, or a file in a repository.
  struct RemovalJournal: Codable {
    let id: UUID
    let path, admin, main, recordName: String
    var separate: Bool?
    var recordURL: URL {
      removalDirectory.appendingPathComponent(separate == true ? recordName + ".\(id).json" : recordName)
    }
    var discardNotes: Bool?
    var cleanupFailed: Bool?

    /// After a rollback only an identical save from this same checkout can
    /// reuse a branch. Never reset one a user has advanced.
    struct Receipt: Codable {
      let branch, tip, head, index, working: String
      let extras: WorktreeExtras
      let root: DirectoryID
    }

    var receipt: URL { recordURL.appendingPathExtension("retry") }

    func retry(_ before: WorktreeContents, head: String) -> Receipt? {
      guard let data = try? Data(contentsOf: receipt), let prior = try? JSONDecoder().decode(Receipt.self, from: data),
        prior.root.matches(path), prior.head == head, prior.index == before.index, prior.working == before.working,
        prior.extras == before.extra, before.commits.isEmpty, !prior.extras.retainsHistory,
        recoveryBranch(fromNote: "refs/heads/" + prior.branch) == prior.branch,
        commitID(main, "refs/heads/" + prior.branch) == prior.tip else { return nil }
      return prior
    }

    /// A branch Walrus made, to delete with its checkout. A leftover branch does no harm and a
    /// deleted one can, so it only goes when nothing has happened to it since (`log`).
    struct DoomedBranch: Codable {
      let name, tip: String
      /// Walrus made it for a checkout nobody used. Otherwise only a merged branch may go.
      let unused: Bool
      /// Its reflog, with times. A branch that was deleted and made again has another one.
      let log: String?

      init?(_ name: String, in repo: String, unused: Bool) {
        guard let tip = commitID(repo, "refs/heads/" + name) else { return nil }
        (self.name, self.tip, self.unused, log) = (name, tip, unused, Self.log(name, in: repo))
      }

      private static func log(_ name: String, in repo: String) -> String? {
        output(g(repo, ["reflog", "show", "--date=raw", "--format=%gd %H %gs", "refs/heads/" + name, "--"])).flatMap { $0.isEmpty ? nil : $0 }
      }

      /// False when it stays.
      func delete(in repo: String) -> Bool {
        let ref = "refs/heads/" + name
        guard let log, Self.log(name, in: repo) == log, commitID(repo, ref) == tip, !isInUse(name, repo: repo) else { return false }
        return unused ? g(repo, ["update-ref", "--no-deref", "-d", ref, tip]).ok : g(repo, ["branch", "-d", "--", name]).ok
      }
    }
    var doomed: DoomedBranch?

    /// Part of the committed removal, so a crash doesn't leave a branch for every retry.
    private mutating func dropBranch() throws(GitError) {
      guard let branch = doomed else { return }
      _ = branch.delete(in: main)
      doomed = nil
      try record()
    }

    var savedIndex: String?
    var savedHead: String?
    var savedBranch: String?
    var backlink: String?
    var settings: Data?
    var subagent: Data?
    var parent: String { (path as NSString).deletingLastPathComponent }
    var common: String { (registration as NSString).deletingLastPathComponent }
    let rootID, parentID, commonID: DirectoryID
    var adminID: DirectoryID
    var branch: String?
    var wroteNotes = false
    var committed = false
    /// False until the checkout is about to be renamed. Until then a missing folder was
    /// removed by someone else. Later it may be ours under another name.
    var moved: Bool? = false

    var parked: String { (path as NSString).deletingLastPathComponent + "/.walrus-removing-" + id.uuidString }
    var registration: String {
      ((admin as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent + "/walrus-removing-" + id.uuidString
    }
    private var token: String { admin + "/walrus-removal-" + id.uuidString }
    private var locks: [String] { ["locked", "index.lock", "HEAD.lock"].map { admin + "/" + $0 } }
    var recovery: String { branch.map { " Recovery branch: \($0)." } ?? "" }

    init(_ wt: GitWorktree, main: String) throws(GitError) {
      id = UUID()
      path = wt.path
      self.main = main
      recordName = journalURL(wt.path).lastPathComponent
      guard let dir = absoluteGitDir(path), let admin = existingRealPath(dir),
        let backlink = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8),
        checkoutKey(URL(fileURLWithPath: backlink.trimmingCharacters(in: .newlines),
                        relativeTo: URL(fileURLWithPath: admin, isDirectory: true)).path) == checkoutKey(path + "/.git"),
        let top = topLevel(path), checkoutKey(top) == checkoutKey(path),
        let common = output(g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"])),
        checkoutKey((admin as NSString).deletingLastPathComponent) == checkoutKey(common + "/worktrees"),
        !Git.path(common, isInside: path), existingRealPath(path) == path
      else { throw GitError("Cannot verify this worktree's registration.") }
      self.admin = admin
      self.backlink = backlink
      savedHead = wt.head
      savedBranch = wt.branch
      subagent = try? Data(contentsOf: URL(fileURLWithPath: admin + "/walrus-subagent"))
      if entryExists(admin + "/config.worktree") {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: admin + "/config.worktree")) else {
          throw GitError("Cannot read worktree configuration at \(admin).")
        }
        settings = data
      }
      rootID = try DirectoryID(path)
      adminID = try DirectoryID(admin)
      parentID = try DirectoryID((path as NSString).deletingLastPathComponent)
      commonID = try DirectoryID(common)
      guard parentID.device == rootID.device, commonID.device == adminID.device else { throw GitError("The checkout or registration is a mount point.") }
    }

    func record() throws(GitError) {
      do { try JSONEncoder().encode(self).write(to: recordURL, options: .atomic) }
      catch { throw GitError("Cannot record worktree recovery state for \(path). \(error.localizedDescription)") }
    }

    /// Keep Git from pruning a temporarily absent directory or changing its index
    /// or HEAD. Hard links let rollback recognize only the locks this job acquired.
    func lockRegistration() throws(GitError) {
      guard adminID.matches(admin) else { throw GitError("Registration changed.") }
      do { try Data("Walrus removal \(id)\n".utf8).write(to: URL(fileURLWithPath: token), options: .withoutOverwriting) }
      catch { throw GitError("Cannot protect the registration at \(admin).") }
      for lock in locks where link(token, lock) != 0 {
        let code = errno
        if code == EEXIST { throw GitError("Git is using \(lock).") }
        throw removalError("Cannot protect \(lock). This disk must allow hard links", code: code)
      }
    }

    func owns(_ lock: String) -> Bool {
      var a = stat(), b = stat()
      return lstat(token, &a) == 0 && lstat(lock, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    mutating func move() throws(GitError) {
      moved = true
      try record()
      guard rootID.matches(path), adminID.matches(admin), locks.allSatisfy(owns) else {
        throw GitError("The checkout or its Git registration changed during removal.")
      }
      guard renamex_np(path, parked, UInt32(RENAME_EXCL)) == 0 else { throw removalError("Cannot move \(path) aside") }
    }

    func unregister() throws(GitError) {
      guard rootID.matches(parked), !entryExists(path), adminID.matches(admin), locks.allSatisfy(owns) else {
        throw GitError("The checkout or its Git registration changed during removal.")
      }
      guard renamex_np(admin, registration, UInt32(RENAME_EXCL)) == 0 else {
        throw removalError("Cannot move the registration at \(admin)")
      }
    }

    /// What `unregister` does, for a removal that was given up on. Reversible in the same way.
    func parkRegistration() throws(GitError) {
      guard adminID.matches(admin), !entryExists(path) else { throw GitError("Cannot identify the registration at \(admin).") }
      guard renamex_np(admin, registration, UInt32(RENAME_EXCL)) == 0 else { throw removalError("Cannot move the registration at \(admin)") }
    }

    /// Each folder is either there, or its disk is and the folder isn't.
    func checkParents() throws(GitError) {
      guard parentID.volume != nil, commonID.volume != nil else {
        throw GitError("This older record lacks disk identifiers. Walrus cannot safely move or delete these folders. Inspect them in Finder.")
      }
      guard parentID.matches(parent) || parentID.vanished(from: parent),
        commonID.matches(common) || commonID.vanished(from: common) else {
        throw GitError("Cannot identify the original folders at \(parent) and \(common). Check that the right disk is connected.")
      }
    }

    /// Notes belong to whoever removed a checkout at the path last. Recovery branch numbers
    /// are never reused, and a clean checkout at the same commit has nothing else to tell apart.
    private func notes() -> (exist: Bool, ours: Bool) {
      for base in removedWorktreeRefBases(path) {
        guard let head = commitID(main, base + "/head") else { continue }
        let recovery = output(g(main, ["symbolic-ref", "--quiet", "--no-recurse", base + "/recovery"])).flatMap(recoveryBranch(fromNote:))
        return (true, head == savedHead && recovery == branch)
      }
      return (false, false)
    }

    mutating func dropNotes() throws(GitError) {
      guard wroteNotes else { return }
      if separate == true, case let notes = notes(), notes.exist, !notes.ours {
        wroteNotes = false
        try record()
        return
      }
      guard let dir = output(g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"])),
        commonID.matches(dir), forgetRemovedWorktree(repo: main, refBases: removedWorktreeRefBases(path))
      else {
        // A Git that was stopped can leave these. It could also still be running, so only say so.
        let locks = [common + "/packed-refs.lock"]
          + removedWorktreeRefBases(path).flatMap { base in removedWorktreeNotes.map { "\(common)/\(base)/\($0).lock" } }
        throw GitError("Cannot clear the saved checkout notes in \(main). "
          + (locks.first(where: entryExists).map(lockMessage) ?? "Check Git permissions and free space."))
      }
      wroteNotes = false
      try record()
    }

    /// A replacement must not inherit this job's notes or its reservation of
    /// the path. Retain the original lock key even after separating the record.
    mutating func separateRecord() throws(GitError) {
      if separate == true { return }
      let old = recordURL
      separate = true
      if renamex_np(old.path, recordURL.path, UInt32(RENAME_EXCL)) != 0 {
        throw removalError("Cannot release \(path) for reuse")
      }
    }

    private func unlock() throws(GitError) {
      guard adminID.matches(admin), let data = try? Data(contentsOf: URL(fileURLWithPath: token)),
        data == Data("Walrus removal \(id)\n".utf8) else { return }
      for lock in locks where owns(lock) {
        guard unlink(lock) == 0 else { throw removalError("Cannot release \(lock)") }
      }
      guard unlink(token) == 0 else { throw removalError("Cannot release \(token)") }
    }

    /// An explicit unlock followed by prune can destroy Git's entire registration.
    /// Rebuild only from the saved branch and staged tree, never from the on-disk edits.
    private mutating func rebuildRegistration() throws(GitError) {
      guard rootID.matches(path) || (rootID.matches(parked) && !entryExists(path)), let savedHead, let savedIndex,
        let backlink, !entryExists(admin), !entryExists(registration) else { throw GitError("Cannot verify the missing Git registration.") }
      let head = savedBranch.map { "ref: refs/heads/" + $0 } ?? savedHead
      let temp = common + "/walrus-removing-" + UUID().uuidString
      guard mkdir(temp, 0o700) == 0 else { throw removalError("Cannot prepare a registration at \(temp)") }
      do {
        for (file, text) in [("HEAD", head + "\n"), ("gitdir", backlink), ("commondir", "../..\n")] {
          try Data(text.utf8).write(to: URL(fileURLWithPath: temp + "/" + file), options: .withoutOverwriting)
        }
        try subagent?.write(to: URL(fileURLWithPath: temp + "/walrus-subagent"), options: .withoutOverwriting)
        try settings?.write(to: URL(fileURLWithPath: temp + "/config.worktree"), options: .withoutOverwriting)
        let marker = temp + "/walrus-removal-" + id.uuidString
        try Data("Walrus removal \(id)\n".utf8).write(to: URL(fileURLWithPath: marker), options: .withoutOverwriting)
        guard link(marker, temp + "/locked") == 0 else { throw removalError("Cannot protect \(temp)") }
      } catch { throw GitError("Cannot rebuild the registration at \(temp). \(error.localizedDescription)") }
      _ = try checked(gitWithIndex(temp + "/index", ["-C", main] + throwawayIndexConfig + ["read-tree", savedIndex]))
      adminID = try DirectoryID(temp)
      try record()
      guard renamex_np(temp, registration, UInt32(RENAME_EXCL)) == 0 else { throw removalError("Cannot move \(temp)") }
    }

    private func verifyBacklink() throws(GitError) {
      let file = admin + "/gitdir"
      guard absoluteGitDir(path).map(checkoutKey) == checkoutKey(admin),
        let current = try? String(contentsOfFile: file, encoding: .utf8) else {
        throw GitError("Cannot verify the Git registration at \(admin).")
      }
      let target = URL(fileURLWithPath: current.trimmingCharacters(in: .newlines),
                       relativeTo: URL(fileURLWithPath: admin, isDirectory: true)).standardizedFileURL.path
      if checkoutKey(target) != checkoutKey(path + "/.git") {
        guard checkoutKey(target) == checkoutKey(parked + "/.git"), owns(admin + "/locked") else {
          throw GitError("Git now points to \(target). Check the registration at \(admin).")
        }
        do { try (backlink ?? path + "/.git\n").write(toFile: file, atomically: true, encoding: .utf8) }
        catch { throw GitError("Cannot correct \(file). \(error.localizedDescription)") }
      }
      guard worktrees(main).contains(where: { checkoutKey($0.path) == checkoutKey(path) && !$0.isPrunable }) else {
        throw GitError("Git still cannot find the checkout at \(path).")
      }
    }

    /// Git lets go of the branch when its registration moves, and `update-ref` never asks. The
    /// old index over new commits would read as edits that undo them.
    private mutating func checkBranch() throws(GitError) {
      let place = rootID.matches(path) ? path : parked
      guard let savedHead else { throw GitError("This older record doesn’t say which commit was checked out. The checkout stays at \(place).") }
      guard let savedBranch else { return }
      let trees = worktrees(main)
      guard !trees.isEmpty else { throw GitError("Cannot read the worktrees of \(main).") }
      // While registered, this checkout is in the list itself, under either name.
      let own = [checkoutKey(path), checkoutKey(parked)]
      if let other = trees.first(where: { $0.branch == savedBranch && !own.contains(checkoutKey($0.path)) }) {
        throw GitError("The branch \(savedBranch) is checked out at \(other.path). Switch that folder to another branch to restore this checkout. Its files stay at \(place).")
      }
      guard commitID(main, "refs/heads/" + savedBranch) == savedHead else {
        // It may never fit again. Free the path and the branch, so its chat can get a checkout
        // of the new commits.
        if adminID.matches(admin) { try unregister() }
        try separateRecord()
        throw GitError("The branch \(savedBranch) has changed since. The old checkout stays at \(place)."
          + (place == path ? " Move it somewhere else to use Recreate Worktree." : ""))
      }
    }

    /// The path has another checkout. Mark it before its notes go: without them it could
    /// pass for an old subagent's, and be deleted with that chat.
    private mutating func yieldPath() throws(GitError) {
      try markReplacement(path, repo: main, bases: removedWorktreeRefBases(path))
      try dropNotes()
    }

    private var replaced: Bool {
      guard !rootID.matches(path), entryExists(path), let replacement = absoluteGitDir(path) else { return false }
      return !adminID.matches(replacement) && topLevel(path).map(checkoutKey) == checkoutKey(path)
        && worktrees(main).contains { checkoutKey($0.path) == checkoutKey(path) && !$0.isPrunable }
    }

    /// `git worktree move` took the checkout elsewhere with its registration.
    private var registeredElsewhere: Bool {
      guard adminID.matches(admin), let link = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8) else { return false }
      let file = URL(fileURLWithPath: link.trimmingCharacters(in: .newlines),
                     relativeTo: URL(fileURLWithPath: admin, isDirectory: true)).standardizedFileURL
      return rootID.matches(realPath(file.deletingLastPathComponent().path))
    }

    /// Nothing Walrus could still put back or delete is where the record says. Dismissing
    /// then loses nothing, and the record returns if the folder does (`dismissRemoval`). A disk
    /// that isn't connected says nothing about the folders on it.
    var canDismiss: Bool {
      (try? checkParents()) != nil && !rootID.matches(parked) && (!rootID.matches(path) || commonID.vanished(from: common))
    }

    /// The disk these folders were on isn't here. Only the user can know that it never will be.
    var diskMissing: Bool {
      guard parentID.volume != nil, commonID.volume != nil, !rootID.matches(parked), !rootID.matches(path) else { return false }
      return !(parentID.matches(parent) || parentID.vanished(from: parent)) || !(commonID.matches(common) || commonID.vanished(from: common))
    }

    /// Set the record aside. No checkout is touched. Git's registration is let go too, unless
    /// the checkout may still exist on a disk that isn't here.
    func dismiss() throws(GitError) {
      if !diskMissing { try unlock() }
      guard renamex_np(recordURL.path, dismissedURL.path, UInt32(RENAME_EXCL)) == 0 else {
        throw removalError("Cannot dismiss the record for \(path)")
      }
    }

    /// Named as a record that has already given up the path.
    var dismissedURL: URL { removalDirectory.appendingPathComponent(recordName + ".\(id).json.dismissed") }

    /// Before commit both renames are reversible. Never replace something which
    /// appeared at either original name while the checkout was out of the way.
    @discardableResult mutating func rollback() throws(GitError) -> Bool {
      try checkParents()
      let atPath = rootID.matches(path), waiting = rootID.matches(parked)
      guard commonID.matches(common) else {
        throw GitError(waiting ? "The project’s Git folder is gone. The checkout stays at \(parked)." : "The project’s Git folder is gone.")
      }
      let registered = adminID.matches(admin)
      if !atPath && !waiting {
        guard !entryExists(parked) else { throw GitError("Cannot identify the original folder at \(parked).") }
        let forgotten = !registered && !entryExists(registration), replaced = replaced
        guard registeredElsewhere || (forgotten && (replaced || moved == false)) else {
          if replaced {
            try yieldPath()
            try separateRecord()
          }
          throw GitError("The checkout is missing from \(moved == false ? path : parked). If you moved or renamed it, move it back.")
        }
        try unlock()
        // Gone without anything put back: keep the notes, so Recreate Worktree still can.
        if replaced { try yieldPath() } else if registered { try dropNotes() }
        try clear()
        return false
      }
      if replaced {
        try yieldPath()
        try separateRecord()
        throw GitError("A different checkout now occupies \(path). Move it with Git before restoring the old one.")
      }
      if separate == true, case let notes = notes(), notes.exist, !notes.ours {
        throw GitError("A newer checkout was removed from \(path) and can be recreated there. The old one stays at \(parked).")
      }
      if !registered, !entryExists(registration), let link = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8) {
        let other = (link.trimmingCharacters(in: .newlines) as NSString).deletingLastPathComponent
        throw GitError("Git forgot this checkout and gave its registration to the worktree at \(other). The files are still at "
          + "\(atPath ? path : parked). Move that folder somewhere else, choose Try Again, then use Recreate Worktree.")
      }
      if waiting || !registered { try checkBranch() }
      let container = (admin as NSString).deletingLastPathComponent
      if !entryExists(container) && mkdir(container, 0o755) != 0 && errno != EEXIST {
        throw removalError("Cannot create \(container)")
      }
      guard existingRealPath(container) == container else { throw GitError("Check the Git folder at \(container).") }
      if !entryExists(admin) && !entryExists(registration) { try rebuildRegistration() }
      for (original, sibling, identity) in [(admin, registration, adminID), (path, parked, rootID)] {
        if identity.matches(original) { continue }
        guard identity.matches(sibling) else { throw GitError("Cannot identify the original folder at \(sibling).") }
        guard renamex_np(sibling, original, UInt32(RENAME_EXCL)) == 0 else {
          let code = errno
          let hint = code == EEXIST || code == ENOTEMPTY ? " Move the other folder aside first." : ""
          throw GitError(removalError("Cannot restore \(original)", code: code).message + hint)
        }
        guard identity.matches(original) else { throw GitError("Folder changed at \(original).") }
      }
      try verifyBacklink()
      try unlock()
      try dropNotes()
      try clear()
      return true
    }

    /// No git worktree remove here. It would recursively delete whatever appeared
    /// at the old name, or time out part-way. Only dispose of these two identities.
    mutating func finish() throws(GitError) {
      guard committed else { throw GitError("Removal was not committed.") }
      try checkParents()
      if commonID.matches(common) {
        if discardNotes == true {
          try dropNotes()
          if separate != true { forgetEarlierWork(repo: main, path: path) }
        }
        try dropBranch()
      } else if entryExists(parked) {
        // Its recovery branch went with the project. What is left here may be the only copy.
        throw GitError("The project’s Git folder is gone. Move anything you need out of \(parked), then delete it.")
      }
      var first = true
      for (dir, identity) in [(parked, rootID), (registration, adminID)] where entryExists(dir) {
        guard identity.matches(dir) else { throw GitError("Identity changed at \(dir).") }
        var scan = RemovalInventory()
        try scan.walk(dir, deleting: true, administrative: true, expected: identity) {
          if first { first = false; removalCheckpoint?(.deleting) }
        }
        if dir == parked { removalCheckpoint?(.deleted) }
      }
      _ = unlink(receipt.path)
      removalCheckpoint?(.finished)
      try clear()
    }

    func clear() throws(GitError) {
      guard unlink(recordURL.path) == 0 else { throw GitError("Cannot clear the recovery record for \(path).") }
    }

    mutating func noteCleanupFailure() {
      if committed && cleanupFailed != true {
        cleanupFailed = true
        try? record()
      }
    }

    func remaining(_ error: GitError) -> String {
      let state = [path, parked, admin, registration].filter(entryExists)
      let message = state.isEmpty ? "The checkout and registration are not visible." : "Still present: " + state.joined(separator: ", ") + "."
      let detail = committed ? "Cleanup started. Remaining folders may be incomplete." : "Walrus could not put the worktree back."
      return "Removal incomplete for \(path). \(detail) \(error.message) \(message)\(recovery) Check the folders, then choose Try Again in Worktrees."
    }
  }

}
