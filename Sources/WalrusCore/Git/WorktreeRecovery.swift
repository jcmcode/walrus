import Foundation

extension Git {
  package struct RemovalNotice: Identifiable, Sendable, Equatable {
    package let project: String?
    package let path: String
    package let message: String
    package let reveal: String?
    /// Set when the folders are gone and only the record is left (`Git.dismissRemoval`).
    package let record: String?
    package var canDismiss: Bool { record != nil && !diskMissing }
    /// The disk isn't connected, or another one is in its place.
    package let diskMissing: Bool
    package var id: String { reveal ?? path }

    package init(project: String?, path: String, message: String, reveal: String?, record: String? = nil,
                 diskMissing: Bool = false) {
      self.record = record
      self.diskMissing = diskMissing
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

  /// Forget an interrupted removal whose folder is gone. Only the record is set aside: no
  /// checkout, branch or note is touched. The identity is checked again under the lock, so a
  /// folder that came back, or a disk that was connected, stays reported. `givingUpDisk` is the
  /// user's word that a missing disk is gone for good.
  package static func dismissRemoval(_ notice: RemovalNotice, givingUpDisk: Bool = false) -> Result<Void, GitError> {
    do throws(GitError) {
      let changed = GitError("The folders changed. Choose Try Again.")
      guard let record = notice.record, let initial = readRemoval(URL(fileURLWithPath: record)) else { throw changed }
      guard let fd = try openRemovalLock(record: removalDirectory.path + "/" + initial.recordName) else {
        throw GitError("Another process is handling \(initial.path).")
      }
      defer { close(fd) }
      guard let job = readRemoval(URL(fileURLWithPath: record)), job.id == initial.id,
        givingUpDisk ? job.diskMissing : job.canDismiss else { throw changed }
      try job.dismiss()
      return .success(())
    } catch { return .failure(error) }
  }

  /// An atomic write goes to a second file first, named after the record, and a kill can leave
  /// it behind. Every record is written under its lock, so with the lock held nobody is
  /// writing, and a file with exactly such a name was never finished.
  private static func discardStaleWrite(_ file: URL) {
    let name = file.lastPathComponent
    guard let range = name.range(of: #"^[0-9a-f]{20}\.(json|recreating|[0-9A-F-]{36}\.json)(\.retry)?\.sb-[0-9a-f]{8}-[A-Za-z0-9]{6}$"#,
                                 options: .regularExpression), range == name.startIndex..<name.endIndex else { return }
    var info = stat()
    guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
      let fd = try? openRemovalLock(record: removalDirectory.path + "/" + name.prefix(20) + ".json") else { return }
    defer { close(fd) }
    _ = unlink(file.path)
  }

  /// A dismissed removal stays quiet until its folder turns up again. Then it is recovered
  /// like any other, but gives way to whatever has used the path since.
  private static func reviveDismissed(_ file: URL) -> UUID? {
    guard let data = try? Data(contentsOf: file), let job = try? JSONDecoder().decode(RemovalJournal.self, from: data),
      job.dismissedURL.lastPathComponent == file.lastPathComponent else { return nil }
    if job.rootID.matches(job.parked) || (job.rootID.matches(job.path) && job.commonID.matches(job.common)) {
      _ = renamex_np(file.path, file.deletingPathExtension().path, UInt32(RENAME_EXCL))
    }
    return job.id
  }

  private static func releasable(_ path: String) -> RemovalJournal? {
    guard let job = readRemoval(journalURL(path)), job.committed, job.cleanupFailed == true,
      checkoutKey(job.path) == checkoutKey(path), !entryExists(path) else { return nil }
    return job
  }

  /// Whether a new checkout has to wait. Leftovers of a finished removal, or a recreate that
  /// made nothing yet, give way in `freshCheckout`.
  static func removalHolds(_ path: String) -> Bool {
    guard removalPending(path) else { return false }
    return entryExists(journalURL(path).path) ? releasable(path) == nil : entryExists(path)
  }

  /// Called with the original path lock held. Incomplete disposal of a committed
  /// checkout can continue independently of a new checkout at the old name.
  static func releaseCommittedPath(_ path: String) throws(GitError) {
    guard var job = releasable(path) else { return }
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
    func recordedNow(_ id: UUID) -> Bool {
      let files = (try? fm.contentsOfDirectory(at: removalDirectory, includingPropertiesForKeys: nil)) ?? []
      return files.contains { $0.pathExtension == "json" && readRemoval($0)?.id == id }
    }
    var files = [URL]()
    do {
      files = try fm.contentsOfDirectory(at: removalDirectory, includingPropertiesForKeys: nil)
    } catch where (error as NSError).code == NSFileReadNoSuchFileError {
      // There can still be orphaned folders, even if all state was lost.
    } catch {
      let cause = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
      problem(removalDirectory.path, "Cannot read recovery records. " + (cause ?? error.localizedDescription))
    }
    files.forEach(discardStaleWrite)
    for file in files where file.pathExtension == "dismissed" {
      if let id = reviveDismissed(file) { known.insert(id) }
      if entryExists(file.deletingPathExtension().path) { files.append(file.deletingPathExtension()) }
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
          let restored = try job.rollback()
          if restored { removalSkills?.settle(job.path, .restored(job.id)) }
          outcome = restored ? "Restored " : "No parked folders remain for "
        }
        notices.append(RemovalNotice(project: job.main, path: job.path, message: outcome + job.path + "." + job.recovery,
                                     reveal: nil))
      } catch {
        let reveal = [job.parked, job.registration, job.path, file.path].first(where: entryExists) ?? file.path
        let dismiss = job.canDismiss && entryExists(job.recordURL.path)
        let message = job.remaining(error) + (dismiss ? " If it is gone for good, choose Dismiss. That only forgets the record." : "")
        notices.append(RemovalNotice(project: job.main, path: job.path, message: message, reveal: reveal,
                                     record: dismiss || job.diskMissing ? job.recordURL.path : nil, diskMissing: job.diskMissing))
      }
    }

    for file in files where file.pathExtension == "recreating" {
      guard let data = try? Data(contentsOf: file), let job = try? JSONDecoder().decode(PendingRecreate.self, from: data) else {
        if entryExists(file.path) { problem(file.path, "Cannot read the record of a worktree that was being recreated.") }
        continue
      }
      do throws(GitError) {
        guard let fd = try openRemovalLock(job.path) else { continue }
        let outcome: InterruptedRecreate
        do throws(GitError) { outcome = try finishRecreate(job.path) } catch { close(fd); throw error }
        close(fd)
        var message = "Recreating \(job.path) was interrupted. ", kept = [String]()
        var result = RecreatedWorktree()
        switch outcome {
        case .none: continue
        case .finished(let done): result = done
        case .cleared(let folders, _):
          kept = folders
          if job.timedOut == true {
            message += "Git or the repository’s post-checkout hook took too long, so Walrus won’t try again by itself."
            if let branch = try RemovalNotes(job.path, main: job.main).recovery { message += " Your saved changes are on branch \(branch)." }
            message += " Check the hook, then choose Recreate Worktree." + (kept.isEmpty ? "" : " " + keptMessage(kept))
            notices.append(RemovalNotice(project: job.main, path: job.path, message: message, reveal: nil))
            continue
          }
          // The user asked for it, so carry on from the start.
          switch recreateWorktree(repo: job.main, path: job.path, branch: job.branch) {
          case .success(let again): result = again
          case .failure(let error):
            // While it is still pending, keep the row in Worktrees, whose Try Again comes back here.
            let waiting = removalPending(job.path)
            message += error.message + (waiting ? "" : " Choose Recreate Worktree to try again.")
            if !kept.isEmpty { message += " " + keptMessage(kept) }
            notices.append(RemovalNotice(project: job.main, path: job.path, message: message, reveal: waiting ? job.path : nil))
            continue
          }
        }
        kept += result.keptFolders
        if !result.unrestored.isEmpty {
          message += unrestoredMessage(result.unrestored, branch: result.recoveryBranch, commit: result.savedCommit)
        } else if result.restoreFailed {
          message += "Files there changed since, so the saved changes were not put back. They are "
            + (result.recoveryBranch.map { "on branch \($0)." } ?? "in commit \(result.savedCommit ?? "").")
        } else { message += result.restoredChanges ? "Your uncommitted changes are back." : "It is finished now." }
        if !result.earlierBranches.isEmpty { message += " Earlier saved work is on \(result.earlierBranches.joined(separator: ", "))." }
        if let lock = result.leftoverLock { message += " " + lockMessage(lock) }
        if let error = result.hookError { message += " The post-checkout hook failed: \(error)" }
        if !kept.isEmpty { message += " " + keptMessage(kept) }
        notices.append(RemovalNotice(project: job.main, path: job.path, message: message, reveal: nil))
      } catch {
        notices.append(RemovalNotice(project: job.main, path: job.path, message: error.message, reveal: file.path))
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
          guard let id = tree.removalID, !known.contains(id), !recordedNow(id) else { continue }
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
        // Records are listed first. One written since belongs to a removal that is running now.
        guard !recordedNow(id) else { continue }
        let message = "Found \(item) without a readable recovery record. Walrus will leave it untouched. "
          + "Check the files in Finder or restore the record from backup, then choose Try Again."
        notices.append(RemovalNotice(project: project.isEmpty ? nil : project, path: item, message: message, reveal: item))
      }
    }
    return notices
  }
}
