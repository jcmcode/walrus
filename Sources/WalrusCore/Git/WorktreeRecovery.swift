import Foundation

extension Git {
  package struct RemovalNotice: Identifiable, Sendable, Equatable {
    package let project: String?
    package let path: String
    package let message: String
    package let reveal: String?
    package var id: String { reveal ?? path }

    package init(project: String?, path: String, message: String, reveal: String?) {
      self.project = project
      self.path = path
      self.message = message
      self.reveal = reveal
    }
  }

  private static func readRemoval(_ file: URL) -> RemovalJournal? {
    guard let data = try? Data(contentsOf: file),
      var job = try? JSONDecoder().decode(RemovalJournal.self, from: data) else { return nil }
    // The exclusive rename is the commit point for releasing a reused path.
    job.separate = file.lastPathComponent != job.recordName
    return job.recordURL.lastPathComponent == file.lastPathComponent ? job : nil
  }

  /// Called with the original path lock held. Incomplete disposal of a committed
  /// checkout can continue independently of a new checkout at the old name.
  static func releaseCommittedPath(_ path: String) throws(GitError) {
    guard var job = readRemoval(journalURL(path)), job.committed, job.cleanupFailed == true,
      checkoutKey(job.path) == checkoutKey(path), !entryExists(path) else { return }
    try job.checkParents()
    if job.discardNotes == true { try job.dropNotes() }
    try job.separateRecord()
  }

  public static func recoverWorktreeRemovals() -> [String] {
    recoverWorktreeRemovals(projects: []).map(\.message)
  }

  /// Recovery is idempotent even when the app exits during rollback or disposal.
  /// A live host or second copy still owning the lock has priority.
  package static func recoverWorktreeRemovals(projects: [String], root: String = "sibling",
                                              checkouts: [String] = []) -> [RemovalNotice] {
    var notices = [RemovalNotice]()
    var known = Set<UUID>()
    func problem(_ file: String, _ message: String) {
      notices.append(RemovalNotice(project: nil, path: file, message: message + " Check \(file), then choose Try Again.",
                                   reveal: file))
    }
    let fm = FileManager.default
    var files = [URL]()
    do {
      files = try fm.contentsOfDirectory(at: removalDirectory, includingPropertiesForKeys: nil)
    } catch where (error as NSError).code == NSFileReadNoSuchFileError {
      // There can still be orphaned folders, even if all state was lost.
    } catch {
      let cause = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
      problem(removalDirectory.path, "Cannot read recovery records. " + (cause ?? error.localizedDescription))
    }
    for file in files where file.pathExtension == "json" {
      guard let initial = readRemoval(file) else {
        if entryExists(file.path) { problem(file.path, "Cannot read the recovery record. Restore it from backup.") }
        continue
      }
      known.insert(initial.id)
      var job = initial
      do throws(GitError) {
        // Check the volume before computing its case-sensitive lookup key.
        try initial.checkParents()
        guard initial.recordName == journalURL(initial.path).lastPathComponent else {
          throw GitError("Cannot verify the recovery record at \(file.path).")
        }
        guard let fd = try openRemovalLock(initial.path) else { continue }
        defer { close(fd) }
        guard let current = readRemoval(file), initial.id == current.id, current.path == initial.path,
          current.recordName == initial.recordName else { continue }
        job = current
        let outcome: String
        if job.committed {
          do throws(GitError) { try job.finish() }
          catch { job.noteCleanupFailure(); throw error }
          outcome = "Finished removing "
        } else {
          outcome = try job.rollback() ? "Restored " : "No parked folders remain for "
        }
        notices.append(RemovalNotice(project: job.main, path: job.path, message: outcome + job.path + "." + job.recovery,
                                     reveal: nil))
      } catch {
        let reveal = [job.parked, job.registration, job.path, file.path].first(where: entryExists) ?? file.path
        let message = job.remaining(error)
        notices.append(RemovalNotice(project: job.main, path: job.path, message: message, reveal: reveal))
      }
    }

    // Only inspect immediate siblings. Discovery is for reporting, never authority
    // to move or delete anything, even if a folder looks exactly like ours.
    var folders = [String: String]()
    for project in projects {
      // A chatless checkout can be outside the configured root. Its lock
      // remains discoverable from the project even if the journal was lost.
      let registrations = project + "/.git/worktrees"
      if let names = try? fm.contentsOfDirectory(atPath: registrations),
        names.contains(where: { entryExists(registrations + "/" + $0 + "/locked") }) {
        for tree in worktrees(project) {
          guard let id = tree.removalID, !known.contains(id) else { continue }
          known.insert(id)
          let parked = (tree.path as NSString).deletingLastPathComponent + "/.walrus-removing-" + id.uuidString
          let message = "Walrus locked \(tree.path) for removal but cannot read its recovery record. "
            + "Check \(parked) before unlocking anything. Restore the record from backup, then choose Try Again."
          notices.append(RemovalNotice(project: project, path: tree.path, message: message,
                                       reveal: entryExists(parked) ? parked : registrations))
        }
      }
      for dir in [project, project + "/.git", worktreeFolder(repo: project, root: "sibling"),
                  worktreeFolder(repo: project, root: root)] {
        folders[dir] = project
      }
    }
    for path in checkouts {
      let dir = (path as NSString).deletingLastPathComponent
      if folders[dir] == nil { folders[dir] = "" }
    }
    for (dir, project) in folders {
      guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
      for name in entries {
        let prefix = name.hasPrefix(".") ? ".walrus-removing-" : "walrus-removing-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
          !known.contains(id) else { continue }
        let item = dir + "/" + name
        guard (try? DirectoryID(item)) != nil else { continue }
        let message = "Found \(item) without a readable recovery record. Walrus will leave it untouched. "
          + "Check the files in Finder or restore the record from backup, then choose Try Again."
        notices.append(RemovalNotice(project: project.isEmpty ? nil : project, path: item, message: message, reveal: item))
      }
    }
    return notices
  }
}
