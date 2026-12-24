import CryptoKit
import Foundation

/// What `Git.recreateWorktree` did besides checking the branch out again.
public struct RecreatedWorktree: Equatable, Sendable {
  /// The uncommitted work saved at removal is back in the checkout.
  public var restoredChanges = false
  /// A `walrus-wt-delete-<n>` branch that still holds what was saved: it wasn't applied
  /// (the checkout came back on a different commit) or couldn't be confirmed, so it was kept.
  public var recoveryBranch: String?
  /// The checkout's branch had been deleted and was created again at its last commit.
  public var recreatedBranch = false
  /// The checkout came back on the commit it was removed at, but putting the saved work back
  /// failed part way: some files or the index may be as checked out, not as saved. The saved
  /// work is whole on `recoveryBranch`. Not the same as a branch that moved on, where nothing
  /// was attempted.
  public var restoreFailed = false
  /// The checkout is complete, but the repository's `post-checkout` hook failed in it.
  public var hookError: String?
  /// Recovery branches with work saved at this path before the last removal and never put back.
  public var earlierBranches: [String] = []

  /// Where the saved files are when they couldn't be put back and their branch is gone.
  package var savedCommit: String?

  public init() {}
}

// Removing a worktree while its threads stay, and bringing it back later.
//
// The threads keep their transcripts and the branch. What a later "recreate" needs is kept in
// the repository itself, under `refs/walrus/removed/<checkout>/`:
//   head      the commit the checkout was on
//   work      the commit holding its files as they were on disk (only if anything was uncommitted)
//   index     the tree of its index (always beside `work`: without it the notes are incomplete)
//   extras    raw files, private permissions and whether private history needs the branch
//   recovery  a symbolic ref naming the visible `walrus-wt-delete-<n>` branch made for it
//   earlier/<branch>  the tip of a recovery branch that older notes named, when a removal had
//             to write new notes before that work was put back
// Refs are used, not a field on `ThreadInfo`, because threads round-trip through the session
// host, and a host from an older build would drop the field. The session host and the app
// both remove worktrees, and both can write a ref. They are named for the checkout's path,
// not a thread: several threads can share one checkout, and any of them may ask for it back.
// Like the recovery branches, they are local refs: a `git push --mirror` would publish them.
extension Git {
  static let removedWorktreeNotes = ["head", "work", "index", "recovery", "extras"]

  /// realpath can preserve the caller's spelling. Match notes, registrations and shared
  /// checkouts using NFC and the actual volume's case rules, including for missing paths.
  public static func checkoutKey(_ path: String) -> String {
    let canonical = canonicalPath(path)
    return checkoutKey(canonical, ignoringCase: volumeIgnoresCase(canonical))
  }

  package static func checkoutKey(_ canonical: String, ignoringCase: Bool) -> String {
    let normalized = canonical.precomposedStringWithCanonicalMapping
    return ignoringCase ? normalized.folding(options: .caseInsensitive, locale: nil) : normalized
  }

  /// Compare precomputed checkout keys so a scan need only look up the volume once per path.
  package static func containsCheckoutKey(_ root: String, _ path: String, includingRoot: Bool = true) -> Bool {
    if root == path { return includingRoot }
    return path.hasPrefix(root == "/" ? root : root + "/")
  }

  /// Whether the volume holding `path` (or its nearest existing ancestor: a removed checkout's
  /// parent is on the same volume it was) treats names differing only in case as one. Unknown
  /// counts as case-sensitive, which never makes two folders one.
  static func volumeIgnoresCase(_ path: String) -> Bool {
    var url = URL(fileURLWithPath: path)
    while !entryExists(url.path), url.path != "/" { url.deleteLastPathComponent() }
    let sensitive = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
    return sensitive == false
  }

  /// Where the notes of the checkout at `path` are written first, then where an earlier build
  /// may have written them: the digest of `canonicalPath` exactly as it was, without the
  /// normalization `checkoutKey` adds.
  static func removedWorktreeRefBases(_ path: String) -> [String] {
    func base(_ key: String) -> String {
      let digest = SHA256.hash(data: Data(key.utf8))
      return "refs/walrus/removed/\(digest.prefix(10).map { String(format: "%02x", $0) }.joined())"
    }
    let current = base(checkoutKey(path)), legacy = base(canonicalPath(path))
    return current == legacy ? [current] : [current, legacy]
  }

  /// False only when nothing at all is at `path`; a dangling symbolic link counts
  /// (`fileExists` follows links and would say no), and so does anything `lstat` can't rule
  /// out. A part of the path that isn't a folder rules it out as surely as a missing one.
  static func entryExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
  }

  /// The `walrus-wt-delete-<n>` branch a `recovery` note may name: `refs/heads/` and the
  /// prefix followed by digits only, the names `createDeleteBranch` makes. Nil for anything else.
  static func recoveryBranch(fromNote ref: String) -> String? {
    let prefix = "refs/heads/" + deleteBranchPrefix
    guard ref.hasPrefix(prefix) else { return nil }
    let number = ref.utf8.dropFirst(prefix.utf8.count)
    guard !number.isEmpty, number.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return String(ref.dropFirst("refs/heads/".count))
  }

  /// One `git update-ref --stdin` transaction, applied whole or not at all. `--no-deref`:
  /// `recovery` is a symbolic ref, and updating or deleting through it would touch the branch.
  static func refTransaction(_ repo: String, _ commands: [String]) -> Bool {
    guard let git = Shell.which("git") else { return false }
    let input = (["start"] + commands + ["prepare", "commit"]).map { $0 + "\n" }.joined()
    return Shell.runWithInput(
      git, ["-C", repo, "update-ref", "--no-deref", "--stdin"], input: input, cwd: nil, timeout: 30,
      env: Shell.gitEnvironment()
    ).ok
  }

  /// `removeWorktreeKeepingBranch` for threads that stay: the checkout goes, the branch
  /// stays, uncommitted work is saved to a recovery branch (returned), and enough is noted
  /// for `recreateWorktree` to put all of it back.
  public static func removeWorktreeKeepingThreads(path: String) -> Result<String?, GitError> {
    removeWorktreeKeepingThreads(path: path, listed: nil)
  }

  static func removeWorktreeKeepingThreads(path: String, listed: ListedWorktreeRemoval?) -> Result<String?, GitError> {
    removeWorktreeSaving(path: path, listed: listed, keepNotes: true).map(\.recoveryBranch)
  }

  /// The notes at `path`, under the key they were written with (a removal by an earlier
  /// build used another).
  struct RemovalNotes {
    var head, work, index: String?
    var extras = WorktreeExtras()
    /// The recovery branch the notes name, and the same if it still exists.
    var named, recovery: String?
    var earlier = [String]()

    init(_ path: String, main: String) throws(GitError) {
      let bases = removedWorktreeRefBases(path)
      let base = bases.first { g(main, ["rev-parse", "--verify", "--quiet", "\($0)/head^{commit}"]).ok } ?? bases[0]
      func note(_ name: String, _ kind: String) -> String? {
        output(g(main, ["rev-parse", "--verify", "--quiet", "\(base)/\(name)^{\(kind)}"]))
      }
      func exists(_ name: String) -> Bool { g(main, ["show-ref", "--verify", "--quiet", "refs/heads/\(name)"]).ok }
      (head, work, index) = (note("head", "commit"), note("work", "commit"), note("index", "tree"))
      if let blob = note("extras", "blob") {
        let result = g(main, ["cat-file", "blob", blob])
        guard result.ok, let decoded = try? JSONDecoder().decode(WorktreeExtras.self, from: Data(result.stdout.utf8))
        else { throw GitError("Cannot read saved worktree metadata. Check the recovery branch.") }
        extras = decoded
      }
      // Only a recovery branch Walrus made, and only while it still exists. One step, never
      // a chain: a branch that was itself pointed at another would name that other one.
      named = output(g(main, ["symbolic-ref", "--quiet", "--no-recurse", "\(base)/recovery"])).flatMap(recoveryBranch(fromNote:))
      recovery = named.flatMap { exists($0) ? $0 : nil }
      let refs = try checked(g(main, ["for-each-ref", "--format=%(refname)"] + bases.map { $0 + "/earlier/" }))
      earlier = refs.split(separator: "\n").compactMap { $0.split(separator: "/").last.map(String.init) }.filter(exists)
    }
  }

  /// New notes are about to replace these. Work they name that was never put back stays
  /// linked to the path, so the next recreate can say where it is.
  static func keepEarlierWork(_ path: String, main: String) throws(GitError) -> [String] {
    var notes = try RemovalNotes(path, main: main)
    // These notes are the last thing that holds the work. Give it its branch back.
    if notes.recovery == nil, let work = notes.work, let name = notes.named, g(main, ["update-ref", "refs/heads/" + name, work, ""]).ok {
      notes.recovery = name
    }
    if let branch = notes.recovery {
      guard let tip = commitID(main, "refs/heads/" + branch),
        g(main, ["update-ref", "\(removedWorktreeRefBases(path)[0])/earlier/\(branch)", tip]).ok
      else { throw GitError("Cannot keep track of the work saved on \(branch).") }
    }
    return Set(notes.earlier + [notes.recovery].compactMap { $0 }).sorted()
  }

  /// These refs must be complete before the checkout can leave its original path.
  static func saveRemovalNotes(_ save: WorktreeSave, bases: [String]) throws(GitError) {
    let base = bases[0]
    var notes = ["update \(base)/head \(save.head)"]
    notes.append(save.workingCommit.map { "update \(base)/work \($0)" } ?? "delete \(base)/work")
    notes.append(save.indexTree.map { "update \(base)/index \($0)" } ?? "delete \(base)/index")
    notes.append(save.extras.map { "update \(base)/extras \($0)" } ?? "delete \(base)/extras")
    let recovery = save.recoveryBranch.map { "symref-update \(base)/recovery refs/heads/\($0)" }
    let stale = bases.dropFirst().flatMap { other in removedWorktreeNotes.map { "delete \(other)/\($0)" } }
    if !refTransaction(save.main, notes + [recovery ?? "delete \(base)/recovery"] + stale) {
      // A Git without `symref-update` (before 2.46): the same notes, the symbolic one
      // written after the rest, and all of them dropped if any can't be.
      forgetRemovedWorktree(repo: save.main, refBases: bases)
      var written = refTransaction(save.main, notes)
      if written, let branch = save.recoveryBranch {
        written = g(save.main, ["symbolic-ref", "\(base)/recovery", "refs/heads/\(branch)"]).ok
      }
      if !written {
        forgetRemovedWorktree(repo: save.main, refBases: bases)
        throw GitError("Cannot write complete recreation notes.")
      }
    }
  }

  /// A hook or a concurrent Git client may have changed the notes since the
  /// transaction. Check the actual targets before dropping the registration.
  static func verifyRemovalNotes(_ save: WorktreeSave, base: String) throws(GitError) {
    var expected = ["head": save.head]
    expected["work"] = save.workingCommit
    expected["index"] = save.indexTree
    expected["extras"] = save.extras
    var lines = expected.map { "\(base)/\($0.key) \($0.value) " }
    if let branch = save.recoveryBranch {
      guard let tip = commitID(save.main, "refs/heads/" + branch) else { throw GitError("Missing recovery branch.") }
      lines.append("\(base)/recovery \(tip) refs/heads/\(branch)")
    }
    let result = g(save.main, ["for-each-ref", "--format=%(refname) %(objectname) %(symref)", base])
    let found = result.stdout.split(separator: "\n").map(String.init).filter { !$0.hasPrefix(base + "/earlier/") }
    guard result.ok, result.stderr.isEmpty, found.sorted() == lines.sorted()
    else { throw GitError("Incomplete or changed recreation notes.") }
  }

  /// Drop the notes of a removed checkout no thread will ask for again. Its recovery
  /// branch, if any, stays.
  public static func forgetRemovedWorktree(repo: String, path checkout: String) {
    guard let lock = try? removalLock(checkout) else { return }
    defer { close(lock) }
    guard !removalPending(checkout) else { return }
    forgetRemovedWorktree(repo: repo, refBases: removedWorktreeRefBases(checkout))
    forgetEarlierWork(repo: repo, path: checkout)
    if !entryExists(checkout) { removalSkills?.settle(checkout, .left) }
  }

  /// The recovery branches themselves stay.
  static func forgetEarlierWork(repo: String, path: String) {
    let refs = g(repo, ["for-each-ref", "--format=delete %(refname)"] + removedWorktreeRefBases(path).map { $0 + "/earlier/" })
    guard refs.ok, !refs.stdout.isEmpty else { return }
    _ = refTransaction(repo, refs.stdout.split(separator: "\n").map(String.init))
  }

  @discardableResult static func forgetRemovedWorktree(repo: String, refBases: [String]) -> Bool {
    let refs = refBases.flatMap { base in removedWorktreeNotes.map { "\(base)/\($0)" } }
    if refTransaction(repo, refs.map { "delete \($0)" }) { return true }
    return refs.allSatisfy { g(repo, ["update-ref", "--no-deref", "-d", $0]).ok }
  }

  /// True when the registration git keeps for the missing worktree whose `checkoutKey` is
  /// `key` holds nothing that clearing it would destroy: nothing staged (its index is
  /// `head`'s tree), no submodule repositories and no unfinished merge, rebase, cherry-pick,
  /// revert or bisect.
  private static func staleRegistrationIsClean(main: String, key: String, head: String) throws(GitError) -> Bool {
    let common = try checked(g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"]))
    for id in (try? FileManager.default.contentsOfDirectory(atPath: common + "/worktrees")) ?? [] {
      let admin = common + "/worktrees/" + id
      guard let contents = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8) else { continue }
      var gitdir = Substring(contents)
      while gitdir.last == "\n" || gitdir.last == "\r" { gitdir = gitdir.dropLast() }
      // With `worktree.useRelativePaths` git writes it relative to the registration's folder.
      let file = gitdir.hasPrefix("/")
        ? String(gitdir)
        : URL(fileURLWithPath: String(gitdir), relativeTo: URL(fileURLWithPath: admin, isDirectory: true))
          .standardizedFileURL.path
      guard checkoutKey(URL(fileURLWithPath: file).deletingLastPathComponent().path) == key else { continue }
      // Clearing the registration deletes the whole folder: local-only submodule commits and
      // an operation's state with it.
      guard !entryExists(admin + "/modules"), !inProgressOperations.contains(where: { entryExists(admin + "/" + $0) })
      else { return false }
      var info = stat()
      guard lstat(admin + "/index", &info) == 0 else { return errno == ENOENT }  // never checked out: nothing staged
      guard info.st_mode & S_IFMT == S_IFREG else { return false }
      let index = try checked(gitWithIndex(admin + "/index", ["-C", main] + throwawayIndexConfig + ["write-tree"]))
      return try index == checked(g(main, ["rev-parse", "--verify", "\(head)^{tree}"]))
    }
    return false
  }

  /// Check the branch out again at the path it had, so the agent finds its
  /// conversation where it left it, and put back the uncommitted work saved at removal.
  /// Refuses rather than guesses: an existing folder, a locked registration, a branch
  /// checked out elsewhere and a missing branch with no noted commit all fail untouched.
  /// Everything is checked before a stale registration is cleared.
  public static func recreateWorktree(repo: String, path: String, branch: String?)
    -> Result<RecreatedWorktree, GitError>
  {
    do throws(GitError) {
      let lock = try removalLock(path)
      defer { close(lock) }
      try releaseCommittedPath(path)
      if case .finished(let result) = try finishRecreate(path) { return .success(result) }
      guard !removalPending(path) else { throw GitError("Finish the interrupted removal before recreating this worktree.") }
      guard !entryExists(path) else {
        throw GitError("Something already exists at \(path). Move it away before recreating the worktree.")
      }
      // A worktree on a disk that isn't mounted is not a removed one: git would drop its
      // registration and build a second checkout where the disk mounts.
      let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
      var isFolder: ObjCBool = false
      guard FileManager.default.fileExists(atPath: parent, isDirectory: &isFolder) else {
        throw GitError("The folder that held this worktree, \(parent), isn't available. Is its disk connected?")
      }
      guard isFolder.boolValue else { throw GitError("\(parent) isn't a folder, so the worktree can't be recreated in it.") }
      guard let main = mainWorktreePath(repo) else { throw GitError("No Git repository at \(repo).") }
      let key = checkoutKey(path)
      let registered = worktrees(main)
      // A folder deleted by hand leaves its registration behind, and git won't reuse the path.
      let stale = registered.dropFirst().first { checkoutKey($0.path) == key }
      if let stale {
        if let id = stale.removalID {
          let sibling = parent + "/.walrus-removing-" + id.uuidString
          throw GitError("Walrus stopped during removal. Check \(sibling) and the recovery record before unlocking anything.")
        }
        guard !stale.isLocked else { throw GitError("The removed worktree is still locked. Unlock it with git first.") }
        guard !entryExists(stale.path) else {
          throw GitError("Git still has a worktree at \(stale.path). Remove it with git first.")
        }
        // Clearing the registration deletes its index and its HEAD. A folder that was moved
        // rather than deleted may still own staged work or a detached commit there.
        guard stale.branch != nil, !stale.isDetached, let head = stale.head,
          try staleRegistrationIsClean(main: main, key: key, head: head)
        else {
          throw GitError(
            "Git still lists a worktree at \(stale.path), and it holds staged changes, a detached commit, "
              + "submodules or an unfinished Git operation. If the folder was moved, run “git worktree repair” "
              + "from it; if it is gone for good, run “git worktree prune”. Then recreate.")
        }
      }

      let notes = try RemovalNotes(path, main: main)
      let head = notes.head
      func branchExists(_ name: String) -> Bool { g(main, ["show-ref", "--verify", "--quiet", "refs/heads/\(name)"]).ok }

      var result = RecreatedWorktree()
      let name = branch.flatMap { $0.isEmpty ? nil : $0 }
      let add: [String]
      if let name {
        if branchExists(name) {
          // Git refuses a branch another worktree has, and would do so only after the stale
          // registration was gone. One whose folder is missing too still holds it.
          if let holder = registered.first(where: { $0.branch == name && checkoutKey($0.path) != key }) {
            throw GitError("The branch “\(name)” is checked out at \(holder.path). Switch that worktree to another branch first.")
          }
          add = ["--", path, name]
        } else {
          guard let head else {
            throw GitError("The branch “\(name)” no longer exists, and no commit was noted for it, so its worktree can't be recreated.")
          }
          // `--branch` expands `@{-1}` and the like: only the name exactly as given.
          guard output(g(main, ["check-ref-format", "--branch", name])) == name else {
            throw GitError("“\(name)” isn't a valid branch name, so the branch can't be created again.")
          }
          add = ["-b", name, "--", path, head]
          result.recreatedBranch = true
        }
      } else if let head {
        add = ["--detach", "--", path, head]
      } else {
        throw GitError("No commit was noted for this detached worktree when it was removed, so it can't be recreated.")
      }

      // Never run a recursive removal against a path that could have been
      // repopulated. Git can reuse an absent, unlocked stale registration on add.
      if let stale {
        guard !entryExists(path), let head = stale.head, worktrees(main) == registered,
          try staleRegistrationIsClean(main: main, key: key, head: head) else {
          throw GitError("The missing checkout or its registration changed. Try again.")
        }
      }
      let marker = recreateURL(path)
      do { try JSONEncoder().encode(PendingRecreate(path: path, main: main, branch: name)).write(to: marker, options: .atomic) }
      catch { throw GitError("Cannot record that \(path) is being recreated. \(error.localizedDescription)") }
      recreateCheckpoint?(.started)
      let caseConfig = volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"]
      let added = g(main, caseConfig + ["worktree", "add"] + (stale == nil ? [] : ["--force"]) + add, timeout: 120)
      recreateCheckpoint?(.added)
      if !added.ok {
        guard entryExists(path) else {
          _ = unlink(marker.path)
          throw fail(added)
        }
        // A hook can outlive Git's time limit and still be writing. Recovery finishes this.
        guard added.status != 124 else {
          throw GitError("The checkout at \(path) took too long. Walrus will try to put your saved changes back later.")
        }
        // Git runs `post-checkout` last and returns its exit code. The checkout itself is whole,
        // so the saved work goes back as usual.
        guard recreated(path, main: main, branch: name) != nil else { throw fail(added) }
        result.hookError = fail(added).message
      }
      if let name { markSubagentCheckout(path, branch: name) }
      finishRecreate(path, main: main, notes: notes, marker: marker, result: &result)
      return .success(result)
    } catch {
      return .failure(error)
    }
  }

  package enum RecreateStep: String, CaseIterable { case started, added, restored, forgotten }
  /// Tests kill an isolated helper between these steps.
  package static var recreateCheckpoint: ((RecreateStep) -> Void)?

  /// Written before Git makes the checkout. Without it, a crash before the saved work is back
  /// leaves what looks like an ordinary clean worktree.
  struct PendingRecreate: Codable { let path, main: String; let branch: String? }

  static func recreateURL(_ path: String) -> URL { journalURL(path).deletingPathExtension().appendingPathExtension("recreating") }

  private static func recreated(_ path: String, main: String, branch: String?) -> GitWorktree? {
    worktrees(main).dropFirst().first {
      checkoutKey($0.path) == checkoutKey(path) && $0.branch == branch && !$0.isLocked && !$0.isPrunable && entryExists(path + "/.git")
    }
  }

  enum InterruptedRecreate {
    case none
    /// Git never finished the checkout. It is out of the way, and its files are at `kept`
    /// unless every one was just the commit's.
    case cleared(kept: String?)
    case finished(RecreatedWorktree)
  }

  /// Finish a recreate that was cut off, with the path's removal lock held. The saved work only
  /// goes over a checkout nobody has used: each file must still be the committed or the saved
  /// version. Otherwise the notes stay.
  @discardableResult static func finishRecreate(_ path: String) throws(GitError) -> InterruptedRecreate {
    let marker = recreateURL(path)
    guard entryExists(marker.path) else { return .none }
    guard let data = try? Data(contentsOf: marker), let job = try? JSONDecoder().decode(PendingRecreate.self, from: data),
      checkoutKey(job.path) == checkoutKey(path) else { throw GitError("Cannot read \(marker.path).") }
    let parent = (path as NSString).deletingLastPathComponent
    guard entryExists(parent) else { throw GitError("The folder that held this worktree, \(parent), isn't available. Is its disk connected?") }
    func clear() throws(GitError) {
      guard unlink(marker.path) == 0 else { throw removalError("Cannot clear \(marker.path)") }
    }
    let admin = try registration(of: path, main: job.main)
    guard try !gitIsWorking(on: path, admin: admin) else {
      throw GitError("Git is still making the checkout at \(path). Walrus will finish when Git is done.")
    }
    let unfinished = admin.map { (try? String(contentsOfFile: $0 + "/locked", encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines) == "initializing" } == true
    if unfinished, let admin {
      let kept = try setAside(path, admin: admin, main: job.main, head: RemovalNotes(path, main: job.main).head)
      try clear()
      return .cleared(kept: kept)
    }
    // Git makes the folder first. Only an empty one can be removed this way.
    if entryExists(path), admin == nil { _ = rmdir(path) }
    guard entryExists(path) else {
      try clear()
      return .none
    }
    let notes = try RemovalNotes(path, main: job.main)
    var result = RecreatedWorktree()
    if notes.head == nil {
      // The last step before the marker goes.
      removalSkills?.settle(path, .recreated)
      try clear()
      return .finished(result)
    }
    if recreated(path, main: job.main, branch: job.branch) != nil && unused(path, notes) {
      if let branch = job.branch { markSubagentCheckout(path, branch: branch) }
      finishRecreate(path, main: job.main, notes: notes, marker: marker, result: &result)
      return .finished(result)
    }
    result.recoveryBranch = notes.recovery
    result.restoreFailed = notes.work != nil || notes.recovery != nil
    result.savedCommit = notes.work
    result.earlierBranches = notes.earlier
    try clear()
    return .finished(result)
  }

  /// The folder in `.git/worktrees` that belongs to `path`, even before Git finished it.
  private static func registration(of path: String, main: String) throws(GitError) -> String? {
    let common = try checked(g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"]))
    for id in (try? FileManager.default.contentsOfDirectory(atPath: common + "/worktrees")) ?? [] {
      let admin = common + "/worktrees/" + id
      guard let link = try? String(contentsOfFile: admin + "/gitdir", encoding: .utf8) else { continue }
      let file = URL(fileURLWithPath: link.trimmingCharacters(in: .newlines), relativeTo: URL(fileURLWithPath: admin, isDirectory: true))
      if checkoutKey(file.standardizedFileURL.deletingLastPathComponent().path) == checkoutKey(path) { return admin }
    }
    return nil
  }

  /// Git can outlive the Walrus that started it. Anything unclear counts as still working.
  private static func gitIsWorking(on path: String, admin: String?) throws(GitError) -> Bool {
    let list = Shell.run(["/bin/ps", "-axww", "-o", "command="], timeout: 5)
    guard list.ok, !list.truncated else { throw GitError("Couldn’t check whether Git is still working on \(path).") }
    if list.stdout.split(separator: "\n").contains(where: { $0.contains("worktree add ") && $0.contains(path) }) { return true }
    guard let admin, entryExists(admin + "/index.lock") else { return false }
    // Git keeps this file open for as long as it is checking files out.
    let open = Shell.run(["/usr/sbin/lsof", "-F", "p", "--", admin + "/index.lock"], timeout: 5)
    return !(open.status == 1 && open.stdout.isEmpty && open.stderr.isEmpty)
  }

  /// Move an unfinished checkout out of the way and drop the registration Git was still
  /// setting up. Its files only go if they are all the commit's.
  private static func setAside(_ path: String, admin: String, main: String, head: String?) throws(GitError) -> String? {
    var kept: String?
    if entryExists(path) {
      let identity = try DirectoryID(path)
      let disposable = head.map { onlyHolds(path, commit: $0, main: main) } ?? false
      let aside = path + "-unfinished-" + UUID().uuidString.prefix(8)
      guard renamex_np(path, aside, UInt32(RENAME_EXCL)) == 0 else { throw removalError("Cannot move \(path) aside") }
      kept = aside
      if disposable {
        var files = RemovalInventory()
        do throws(GitError) {
          try files.walk(aside, deleting: true, administrative: true, expected: identity)
          kept = nil
        } catch {}
      }
    }
    let identity = try DirectoryID(admin)
    var registration = RemovalInventory()
    try registration.walk(admin, deleting: true, administrative: true, expected: identity)
    return kept
  }

  /// True when every file is the commit's, or the start of it: Git was stopped mid-write.
  private static func onlyHolds(_ path: String, commit: String, main: String) -> Bool {
    let index = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-unfinished-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: index) }
    // Ask from the main checkout. The unfinished one has a broken registration.
    let config = throwawayIndexConfig + (volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"])
    func git(_ args: [String]) -> String? {
      let r = gitWithIndex(index, ["-C", main, "--work-tree", path] + config + args)
      return r.ok && !r.stdout.contains("\u{fffd}") ? r.stdout : nil
    }
    guard git(["read-tree", commit]) != nil, git(["ls-files", "-z", "--others"])?.split(separator: "\0").allSatisfy({ $0 == ".git" }) == true,
      let changes = git(["diff-files", "-z", "--name-status", "--no-renames", "--ignore-submodules=none"]) else { return false }
    let fields = changes.split(separator: "\0")
    guard fields.count % 2 == 0 else { return false }
    for i in stride(from: 0, to: fields.count, by: 2) where fields[i] != "D" {
      guard fields[i] == "M", let present = try? Data(contentsOf: URL(fileURLWithPath: path + "/" + fields[i + 1])) else { return false }
      let blob = Shell.runBytes(["git", "cat-file", "blob", commit + ":" + fields[i + 1]], cwd: main, timeout: 60, env: Shell.gitEnvironment())
      guard blob.result.ok, blob.stdout.starts(with: present) else { return false }
    }
    return true
  }

  private static func unused(_ path: String, _ notes: RemovalNotes) -> Bool {
    guard let head = notes.head, output(g(path, ["rev-parse", "--verify", "HEAD^{commit}"])) == head else { return false }
    do throws(GitError) {
      let headTree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
      let index = try checked(g(path, ["-c", "core.hooksPath=/dev/null", "write-tree"]))
      let onDisk = try workingTreeForRemoval(path, headTree: headTree)
      func changes(_ tree: String) throws(GitError) -> Set<Substring> {
        Set(try checked(g(path, ["diff-tree", "-r", "-z", "--name-only", "--no-renames", tree, onDisk])).split(separator: "\0"))
      }
      guard index == headTree || index == notes.index else { return false }
      guard let work = notes.work else { return onDisk == headTree }
      return try changes(headTree).isDisjoint(with: changes(work))
    } catch { return false }
  }

  /// Put the saved work back into a checkout Git has just made, then forget the notes.
  private static func finishRecreate(_ path: String, main: String, notes: RemovalNotes, marker: URL, result: inout RecreatedWorktree) {
    let caseConfig = volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"]
    let (work, index, extras, recovery) = (notes.work, notes.index, notes.extras, notes.recovery)
    result.recoveryBranch = recovery
    // Only onto the commit it was saved from: over other commits the saved files would
    // read as edits that undo them.
    if let head = notes.head, output(g(path, ["rev-parse", "--verify", "HEAD^{commit}"])) == head {
      var confirmed = work == nil  // nothing was uncommitted: the branch only held a detached HEAD
      if let work {
        // `git restore` runs `post-checkout` too (as a file checkout): a hook there would
        // edit the saved work after it was put back. It ran once already, for `worktree add`.
        func restore(_ source: String, _ which: String) -> Bool {
          g(path, caseConfig + ["-c", "core.fileMode=true", "-c", "core.hooksPath=/dev/null", "restore", "--source=\(source)", which, "--", "."], timeout: 120).ok
        }
        let files = restore(work, "--worktree")
        let staged = files && (index.map { restore($0, "--staged") } ?? true)
        if files && staged && extras.restore(at: path, work: work) {
          result.restoredChanges = true
          // Drop the recovery branch only once the checkout provably holds the same files
          // and the same index. With no `index` note what was staged is unknown, and the
          // recovery branch may hold the only copy of it.
          do throws(GitError) {
            guard let index else { throw GitError("incomplete notes") }
            let headTree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
            let workTree = try checked(g(main, ["rev-parse", "--verify", "\(work)^{tree}"]))
            let stagedTree = try checked(g(path, ["-c", "core.hooksPath=/dev/null", "write-tree"]))
            let onDisk = try workingTreeForRemoval(path, headTree: headTree)
            confirmed = stagedTree == index && onDisk == workTree
          } catch { confirmed = false }
        } else {
          result.restoreFailed = true
        }
      }
      // Never a branch someone has since checked out or turned into a symbolic ref.
      if confirmed, !extras.retainsHistory, let recovery, !worktrees(main).contains(where: { $0.branch == recovery }),
        !g(main, ["symbolic-ref", "--quiet", "refs/heads/\(recovery)"]).ok,
        g(main, ["update-ref", "--no-deref", "-d", "refs/heads/\(recovery)", work ?? head]).ok
      {
        result.recoveryBranch = nil
      }
    }
    recreateCheckpoint?(.restored)
    result.earlierBranches = notes.earlier
    forgetRemovedWorktree(repo: main, refBases: removedWorktreeRefBases(path))
    forgetEarlierWork(repo: main, path: path)
    removalSkills?.settle(path, .recreated)
    recreateCheckpoint?(.forgotten)
    _ = unlink(marker.path)
  }
}
