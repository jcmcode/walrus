import Foundation

extension Git {
  /// Both the app and its host set this once, before accepting work. Standalone
  /// tools and isolated renders must never discover the user's pending removals.
  private static var removalDirectory = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-removals-\(UUID())")
  public static func configureRemovalRecovery(beside state: URL) {
    removalDirectory = state.deletingLastPathComponent().appendingPathComponent("worktree-removals")
  }

  package enum RemovalStep: String, CaseIterable {
    case prepared, branch, notes, locked, moved, verified, unregistered, committed, deleting, deleted, finished
  }
  /// Tests kill an isolated helper exactly between durable steps.
  package static var removalCheckpoint: ((RemovalStep) -> Void)?

  private static func journalURL(_ path: String) -> URL {
    removalDirectory.appendingPathComponent((removedWorktreeRefBases(path)[0] as NSString).lastPathComponent + ".json")
  }

  public static func removalPending(_ path: String) -> Bool {
    (path as NSString).pathComponents.contains { $0.hasPrefix(".walrus-removing-") } || entryExists(journalURL(path).path)
  }

  /// O_EXLOCK is released by the kernel on a crash. Never unlink a lock file
  /// another process might already have opened. Recreate takes this same lock.
  static func removalLock(_ path: String) throws(GitError) -> Int32 {
    do {
      try FileManager.default.createDirectory(at: removalDirectory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    } catch { throw GitError("Cannot create the worktree recovery directory.") }
    let fd = open(journalURL(path).path + ".lock", O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw GitError("Another process is handling \(path), or the recovery lock is unavailable.") }
    return fd
  }

  struct DirectoryID: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let birth: Int

    init(_ path: String) throws(GitError) {
      var s = stat()
      guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw GitError("Cannot identify \(path).") }
      device = s.st_dev
      inode = s.st_ino
      birth = s.st_birthtimespec.tv_sec
    }

    func matches(_ path: String) -> Bool { (try? DirectoryID(path)) == self }
  }

  /// Only a record in Walrus's private state can authorize recovery. Never infer a
  /// deletion from an oddly named folder, Git config, or a file in a repository.
  struct RemovalJournal: Codable {
    let id: UUID
    let path, admin, main, recordName: String
    private var recordURL: URL { removalDirectory.appendingPathComponent(recordName) }
    let rootID, adminID, parentID, commonID: DirectoryID
    var branch: String?
    var wroteNotes = false
    var committed = false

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
      rootID = try DirectoryID(path)
      adminID = try DirectoryID(admin)
      parentID = try DirectoryID((path as NSString).deletingLastPathComponent)
      commonID = try DirectoryID(common)
      guard parentID.device == rootID.device, commonID.device == adminID.device else { throw GitError("The checkout or registration is a mount point.") }
    }

    func record() throws(GitError) {
      do { try JSONEncoder().encode(self).write(to: recordURL, options: .atomic) }
      catch { throw GitError("Cannot record worktree recovery state for \(path).") }
    }

    /// Keep Git from pruning a temporarily absent directory or changing its index
    /// or HEAD. Hard links let rollback recognize only the locks this job acquired.
    func lockRegistration() throws(GitError) {
      guard adminID.matches(admin) else { throw GitError("Registration changed.") }
      do { try Data("Walrus removal \(id)\n".utf8).write(to: URL(fileURLWithPath: token), options: .withoutOverwriting) }
      catch { throw GitError("Cannot protect the registration at \(admin).") }
      for lock in locks where link(token, lock) != 0 { throw GitError("Git is using \(lock).") }
    }

    func owns(_ lock: String) -> Bool {
      var a = stat(), b = stat()
      return lstat(token, &a) == 0 && lstat(lock, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    func move() throws(GitError) {
      guard rootID.matches(path), adminID.matches(admin), locks.allSatisfy(owns),
        renamex_np(path, parked, UInt32(RENAME_EXCL)) == 0 else { throw GitError("Cannot move \(path) aside safely.") }
    }

    func unregister() throws(GitError) {
      guard rootID.matches(parked), !entryExists(path), adminID.matches(admin), locks.allSatisfy(owns),
        renamex_np(admin, registration, UInt32(RENAME_EXCL)) == 0 else {
        throw GitError("The checkout or its Git registration changed during removal.")
      }
    }

    /// Before commit both renames are reversible. Never replace something which
    /// appeared at either original name while the checkout was out of the way.
    func rollback() throws(GitError) {
      for (original, sibling, identity) in [(admin, registration, adminID), (path, parked, rootID)] {
        if identity.matches(original) { continue }
        guard identity.matches(sibling), renamex_np(sibling, original, UInt32(RENAME_EXCL)) == 0,
          identity.matches(original) else { throw GitError("Could not restore \(original) without overwriting another folder.") }
      }
      for lock in locks where owns(lock) {
        guard unlink(lock) == 0 else { throw GitError("Cannot release \(lock).") }
      }
      if entryExists(token) && unlink(token) != 0 { throw GitError("Cannot release \(token).") }
      if wroteNotes { forgetRemovedWorktree(repo: main, refBases: removedWorktreeRefBases(path)) }
      try clear()
    }

    /// No git worktree remove here. It would recursively delete whatever appeared
    /// at the old name, or time out part-way. Only dispose of these two identities.
    func finish() throws(GitError) {
      guard committed else { throw GitError("Removal was not committed.") }
      guard parentID.matches((path as NSString).deletingLastPathComponent),
        commonID.matches((registration as NSString).deletingLastPathComponent)
      else { throw GitError("The checkout or repository volume is unavailable or has changed.") }
      var first = true
      for (dir, identity) in [(parked, rootID), (registration, adminID)] where entryExists(dir) {
        guard identity.matches(dir) else { throw GitError("Identity changed at \(dir).") }
        var scan = RemovalInventory()
        try scan.walk(dir, deleting: true, administrative: true, expected: identity) {
          if first { first = false; removalCheckpoint?(.deleting) }
        }
        if dir == parked { removalCheckpoint?(.deleted) }
      }
      removalCheckpoint?(.finished)
      try clear()
    }

    func clear() throws(GitError) {
      guard unlink(recordURL.path) == 0 else { throw GitError("Cannot clear the recovery record for \(path).") }
    }

    func remaining(_ error: GitError) -> String {
      let state = [path, parked, admin, registration].filter(entryExists)
      let message = state.isEmpty ? "No checkout or registration remains." : "Still present: " + state.joined(separator: ", ") + "."
      let detail = committed ? "Cleanup started. Remaining folders may be incomplete." : "Rollback needs attention."
      return "Removal incomplete for \(path). \(detail) \(error.message) \(message)\(recovery)"
    }
  }

  /// Recovery is idempotent even when the app exits during rollback or disposal.
  /// A live host or second copy still owning the lock has priority.
  public static func recoverWorktreeRemovals() -> [String] {
    let files = (try? FileManager.default.contentsOfDirectory(at: removalDirectory, includingPropertiesForKeys: nil)) ?? []
    var messages = [String]()
    func read(_ file: URL) -> RemovalJournal? {
      guard let data = try? Data(contentsOf: file) else { return nil }
      return try? JSONDecoder().decode(RemovalJournal.self, from: data)
    }
    for file in files where file.pathExtension == "json" {
      guard let initial = read(file), file.lastPathComponent == initial.recordName,
        initial.recordName == journalURL(initial.path).lastPathComponent else {
        if entryExists(file.path) { messages.append("Cannot verify worktree recovery record at \(file.path).") }
        continue
      }
      guard let fd = try? removalLock(initial.path) else { continue }
      defer { close(fd) }
      guard let job = read(file), initial.id == job.id, job.recordName == initial.recordName else { continue }
      do {
        if job.committed { try job.finish() } else { try job.rollback() }
        messages.append((job.committed ? "Finished removing " : "Restored ") + job.path + "." + job.recovery)
      } catch { messages.append(job.remaining(error)) }
    }
    return messages
  }
}
