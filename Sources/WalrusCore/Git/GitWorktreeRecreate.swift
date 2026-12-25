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
  /// What couldn't be put back, when everything else was. The recovery branch has these.
  package var unrestored: [String] = []
  /// Folders with files from a checkout that was cut off and that someone changed or added.
  package var keptFolders: [String] = []
  /// Git's lock on the index, left in a checkout Walrus didn't touch because it had changed.
  package var leftoverLock: String?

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

  private static func setAsideRemoval(_ id: UUID) -> RemovalJournal? {
    let files = (try? FileManager.default.contentsOfDirectory(at: removalDirectory, includingPropertiesForKeys: nil)) ?? []
    guard let file = files.first(where: { $0.lastPathComponent.hasSuffix(".\(id).json.dismissed") }),
      let data = try? Data(contentsOf: file), let job = try? JSONDecoder().decode(RemovalJournal.self, from: data) else { return nil }
    return job.id == id ? job : nil
  }

  /// True when the registration git keeps for the missing worktree whose `checkoutKey` is
  /// `key` holds nothing that clearing it would destroy: nothing staged (its index is
  /// `head`'s tree, or the one in the notes), no submodule repositories and no unfinished merge, rebase, cherry-pick,
  /// revert or bisect.
  private static func staleRegistrationIsClean(main: String, key: String, head: String, saved: String?) throws(GitError) -> Bool {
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
      let committed = try checked(g(main, ["rev-parse", "--verify", "\(head)^{tree}"]))
      return index == saved || index == committed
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
    var kept = [String]()
    do throws(GitError) {
      let lock = try removalLock(path)
      defer { close(lock) }
      try releaseCommittedPath(path)
      switch try finishRecreate(path) {
      case .finished(let result): return .success(result)
      case .cleared(let folders, _): kept = folders
      case .none: break
      }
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
      // The user gave up on the disk with the old checkout. Its registration, lock and all,
      // makes room the way a removal does it, so it can still go back.
      if let id = worktrees(main).dropFirst().first(where: { checkoutKey($0.path) == key })?.removalID, let job = setAsideRemoval(id) {
        try job.parkRegistration()
      }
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
          try staleRegistrationIsClean(main: main, key: key, head: head, saved: RemovalNotes(path, main: main).index)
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
      result.keptFolders = kept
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
          try staleRegistrationIsClean(main: main, key: key, head: head, saved: notes.index) else {
          throw GitError("The missing checkout or its registration changed. Try again.")
        }
      }
      let open = recreateGitURL(path), staging = UUID()
      do { try Data().write(to: open) } catch { throw GitError("Cannot write \(open.path). \(error.localizedDescription)") }
      try PendingRecreate(path: path, main: main, branch: name, staging: staging).record()
      recreateCheckpoint?(.started)
      let caseConfig = volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"]
      let added = tracedGit(path, cwd: main, caseConfig + ["worktree", "add"] + (stale == nil ? [] : ["--force"]) + add)
      recreateCheckpoint?(.added)
      if !added.ok {
        guard entryExists(path) else {
          try clearRecreate(path)
          throw fail(added)
        }
        // A hook can outlive Git's time limit and still be writing. Recovery finishes this.
        guard added.status != 124 else {
          try PendingRecreate(path: path, main: main, branch: name, timedOut: true, staging: staging).record()
          throw GitError("The checkout at \(path) took too long. Walrus will try to put your saved changes back later.")
        }
        // Git runs `post-checkout` last and returns its exit code. The checkout itself is whole,
        // so the saved work goes back as usual.
        guard recreated(path, main: main, branch: name) != nil else { throw fail(added) }
        result.hookError = fail(added).message
      }
      if let name { markSubagentCheckout(path, branch: name) }
      try finishRecreate(path, main: main, notes: notes, stage: path + "-restoring-" + staging.uuidString.prefix(8), result: &result)
      return .success(result)
    } catch {
      return .failure(kept.isEmpty ? error : GitError(error.message + " " + keptMessage(kept)))
    }
  }

  package enum RecreateStep: String, CaseIterable { case started, added, compared, prepared, written, restored, forgotten }
  /// Tests kill an isolated helper between these steps.
  package static var recreateTimeLimit: TimeInterval = 120
  package static var recreateCheckpoint: ((RecreateStep) -> Void)?

  /// Written before Git makes the checkout. Without it, a crash before the saved work is back
  /// leaves what looks like an ordinary clean worktree.
  struct PendingRecreate: Codable {
    let path, main: String
    let branch: String?
    /// Names the folders a cut-off checkout is moved to, so they are still found after a crash.
    var aside: UUID?
    /// Git or its hook ran into the time limit. Starting again by itself would only repeat that.
    var timedOut: Bool?
    /// Names the folder where saved files are prepared.
    var staging: UUID?
    var stage: String { path + "-restoring-" + (staging?.uuidString.prefix(8) ?? "") }

    func record() throws(GitError) {
      do { try JSONEncoder().encode(self).write(to: recreateURL(path), options: .atomic) }
      catch { throw GitError("Cannot record that \(path) is being recreated. \(error.localizedDescription)") }
    }
  }

  static func recreateURL(_ path: String) -> URL { journalURL(path).deletingPathExtension().appendingPathExtension("recreating") }

  static func recreateGitURL(_ path: String) -> URL { journalURL(path).deletingPathExtension().appendingPathExtension("git") }

  /// Git and every hook it starts keep one file open, so a later Walrus can tell whether any of
  /// them is still at work. A process ID wouldn't cover a hook that outlives Git.
  private static func tracedGit(_ path: String, cwd: String, _ args: [String], input: URL? = nil, index: String? = nil,
                                output: String? = nil) -> Shell.Result {
    let script = #"exec 9<"$1" || exit 126; exec <"$2" || exit 126; "# + (output == nil ? "" : #"exec >"$3" || exit 126; "#)
      + #"shift 3; exec "$@""#
    return Shell.run(["/bin/sh", "-c", script, "sh", recreateGitURL(path).path, input?.path ?? "/dev/null", output ?? "", "/usr/bin/env"]
      + (index.map { ["GIT_INDEX_FILE=" + $0] } ?? [])
      + [Shell.which("git") ?? "/usr/bin/git", "-c", "core.quotepath=off", "-C", cwd] + args, timeout: recreateTimeLimit)
  }

  private static func recreated(_ path: String, main: String, branch: String?) -> GitWorktree? {
    worktrees(main).dropFirst().first {
      checkoutKey($0.path) == checkoutKey(path) && $0.branch == branch && !$0.isLocked && !$0.isPrunable && entryExists(path + "/.git")
    }
  }

  enum InterruptedRecreate {
    case none
    /// The checkout is out of the way. `kept` has whatever wasn't just a committed or saved file.
    case cleared(kept: [String], main: String)
    case finished(RecreatedWorktree)
  }

  package static func keptMessage(_ folders: [String]) -> String {
    "What was there before is at " + folders.joined(separator: " and ") + ". Check it for changes of yours, then delete it."
  }

  /// Finish a recreate that was cut off, with the path's removal lock held. A checkout that has
  /// all the saved work only needs its notes cleared. One nobody has used is moved aside to
  /// start again, because writing into it could hit a file someone is just changing. In any
  /// other, nothing is touched and the notes stay.
  static func finishRecreate(_ path: String) throws(GitError) -> InterruptedRecreate {
    let marker = recreateURL(path)
    guard entryExists(marker.path) else { return .none }
    guard let data = try? Data(contentsOf: marker), var job = try? JSONDecoder().decode(PendingRecreate.self, from: data),
      checkoutKey(job.path) == checkoutKey(path) else { throw GitError("Cannot read \(marker.path).") }
    let parent = (path as NSString).deletingLastPathComponent
    guard entryExists(parent) else { throw GitError("The folder that held this worktree, \(parent), isn't available. Is its disk connected?") }
    func clear() throws(GitError) { try clearRecreate(path) }
    let admin = try registration(of: path, main: job.main)
    // Nothing below may run while Git or a hook could still write there. That includes dropping
    // the notes and the recovery branch.
    if let busy = try workingOn([recreateGitURL(path).path, admin.map { $0 + "/index.lock" }].compactMap { $0 }) {
      throw GitError("Git is still making the checkout at \(path) (\(busy)). Walrus will finish when that is done.")
    }
    let notes = try RemovalNotes(path, main: job.main)
    var stray = [String]()
    if job.staging != nil, !WorktreePutBack.clear(job.stage, versions: [notes.head, notes.work].compactMap { $0 }, main: job.main) {
      stray = [job.stage]
    }
    let unfinished = admin.map { (try? String(contentsOfFile: $0 + "/locked", encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines) == "initializing" } == true
    // Git keeps this lock without holding it open while it runs a commit hook, so also look for
    // anything that runs in the checkout. With neither, whoever made it is gone.
    let lock = unfinished ? nil : admin.map { $0 + "/index.lock" }.flatMap { entryExists($0) ? $0 : nil }
    if lock != nil, entryExists(path) {
      guard let running = CheckoutProcesses.running(in: path) else { throw GitError("Couldn’t check what is running in \(path).") }
      if let first = running.first {
        throw GitError("\(first.command), process \(first.pid), is running in \(path). Walrus will finish when it has stopped.")
      }
    }
    var unwritten = try !unfinished && job.aside == nil && recreated(path, main: job.main, branch: job.branch) != nil
      ? progress(path, admin: admin, notes, main: job.main) : nil
    // Complete, but Commit and Remove would fail on the lock. A new checkout has none.
    if unwritten == .complete, lock != nil { unwritten = .unused }
    if unfinished || job.aside != nil, [path, job.main].contains(where: { !WorktreePutBack.hasRoom(for: 0, at: entryExists($0) ? $0 : parent) }) {
      // The files can't be compared either, and each try would leave another folder behind.
      throw uncheckable(path, GitError("No space left."), notes)
    }
    if unfinished || job.aside != nil || unwritten == .unused {
      let kept = try setAside(&job, admin: admin, notes: notes) + stray
      try clear()
      return .cleared(kept: kept, main: job.main)
    }
    // Git makes the folder first. Only an empty one can be removed this way.
    if entryExists(path), admin == nil { _ = rmdir(path) }
    guard entryExists(path) else {
      try clear()
      return .none
    }
    var result = RecreatedWorktree()
    result.keptFolders = stray
    if notes.head == nil {
      // The last step before the marker goes.
      removalSkills?.settle(path, .recreated)
      try clear()
      return .finished(result)
    }
    if unwritten == .complete {
      if let branch = job.branch { markSubagentCheckout(path, branch: branch) }
      try finishRecreate(path, main: job.main, notes: notes, restored: true, stage: job.stage, result: &result)
      return .finished(result)
    }
    result.recoveryBranch = notes.recovery
    result.restoreFailed = notes.work != nil || notes.recovery != nil
    result.savedCommit = notes.work
    result.leftoverLock = lock
    result.earlierBranches = notes.earlier
    removalSkills?.settle(path, .recreated)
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

  static func shownNames(_ names: [String]) -> String {
    names.prefix(5).map { "“\($0)”" }.joined(separator: ", ") + (names.count > 5 ? " and \(names.count - 5) more" : "")
  }

  package static func unrestoredMessage(_ names: [String], branch: String?, commit: String?) -> String {
    return "Your uncommitted changes are back, except for \(shownNames(names)). Those are still "
      + (branch.map { "on branch \($0)." } ?? "in commit \(commit ?? "").")
  }

  package static func lockMessage(_ lock: String) -> String {
    "Git left \(lock). If no Git command is running there, delete that file."
  }

  /// The program that has one of these files open, if any. Throws when that can't be told.
  private static func workingOn(_ files: [String]) throws(GitError) -> String? {
    let files = files.filter(entryExists)
    if files.isEmpty { return nil }
    let open = Shell.run(["/usr/sbin/lsof", "-w", "-F", "pc", "--"] + files, timeout: 10)
    // With several files it exits 1 when any of them is not open.
    guard open.status == 0 || open.status == 1, !open.truncated, open.stderr.isEmpty else {
      throw GitError("Couldn’t check whether Git is still working there. \(open.stderr)")
    }
    let fields = open.stdout.split(separator: "\n")
    guard let process = fields.first(where: { $0.hasPrefix("p") })?.dropFirst() else { return nil }
    return "\(fields.first { $0.hasPrefix("c") }?.dropFirst() ?? "a program"), process \(process)"
  }

  /// The marker goes last. While it is there, nothing else trusts the checkout.
  private static func clearRecreate(_ path: String) throws(GitError) {
    _ = unlink(recreateGitURL(path).path)
    let marker = recreateURL(path)
    guard unlink(marker.path) == 0 else { throw removalError("Cannot clear \(marker.path)") }
  }

  /// Tests write into the folder at the moments someone else could.
  package enum AsideStep { case moved, checked }
  package static var asideCheckpoint: ((AsideStep, String) -> Void)?

  /// Move a cut-off checkout and its registration away, and delete what is only Git's or the
  /// saved work's. After the rename nobody finds these files by their old name, and each one is
  /// compared again as it goes. Returns the folders that still have something in them.
  private static func setAside(_ job: inout PendingRecreate, admin: String?, notes: RemovalNotes) throws(GitError) -> [String] {
    let common = try checked(g(job.main, ["rev-parse", "--path-format=absolute", "--git-common-dir"]))
    let first = job.aside == nil
    let id = job.aside ?? UUID()
    if first {
      job.aside = id
      try job.record()
    }
    let folder = job.path + "-unfinished-" + id.uuidString.prefix(8), registration = common + "/walrus-unfinished-" + id.uuidString
    if !entryExists(folder), !entryExists(registration), entryExists(job.path), admin != nil {
      guard renamex_np(job.path, folder, UInt32(RENAME_EXCL)) == 0 else { throw removalError("Cannot move \(job.path) aside") }
    }
    if let admin, !entryExists(registration), !entryExists(job.path) {
      guard renamex_np(admin, registration, UInt32(RENAME_EXCL)) == 0 else { throw removalError("Cannot move \(admin) aside") }
    }
    // The branch can have moved, or the notes be gone. Git checked out what HEAD said.
    let ref = (try? String(contentsOfFile: registration + "/HEAD", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let own = commitID(job.main, ref.hasPrefix("ref: ") ? String(ref.dropFirst(5)) : ref)
    let versions = [notes.work, notes.head, own].compactMap { $0 }
    var kept = [String]()
    for place in [folder, registration] where entryExists(place) {
      let files = UnchangedFiles(place)
      asideCheckpoint?(.moved, place)
      let disposable = place == folder ? holdsOnly(versions, in: place, main: job.main)
        : isUntouched(place, head: ref, versions: versions, index: notes.index, job: job)
      asideCheckpoint?(.checked, place)
      // The marker knows these folders, so the next try goes on from here.
      guard let disposable else { throw uncheckable(job.path, GitError("Git couldn’t compare the files in \(place)."), notes) }
      if !disposable || files?.remove() != true { kept.append(place) }
    }
    return kept
  }

  /// True when every file is the commit's or the saved work's, or the start of one: Git was
  /// stopped mid-write. Git compares them in one go. Only what it can't match is read here. Nil
  /// when Git couldn't compare them.
  private static func holdsOnly(_ versions: [String], in path: String, main: String) -> Bool? {
    var unmatched: Set<String>?
    var trees = [[String: (mode: Substring, id: Substring)]]()
    for commit in versions {
      let index = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-unfinished-\(UUID().uuidString)").path
      defer { try? FileManager.default.removeItem(atPath: index) }
      // Ask from the main checkout. This one no longer has a registration.
      let config = throwawayIndexConfig + (volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"])
      func git(_ args: [String]) -> Shell.Result {
        gitWithIndex(index, ["-C", main, "--work-tree", path] + config + args, timeout: 300)
      }
      func names(_ r: Shell.Result) -> [String]? {
        r.ok && !r.stdout.contains("\u{fffd}") ? r.stdout.split(separator: "\0").map(String.init) : nil
      }
      guard git(["read-tree", commit]).ok else { return nil }
      // Fails when files differ, which is what the next command lists.
      _ = git(["update-index", "-q", "--refresh"])
      guard let extra = names(git(["ls-files", "-z", "--others"])),
        let changed = names(git(["diff-files", "-z", "--name-only", "--no-renames", "--diff-filter=d", "--ignore-submodules=none"])),
        let listing = names(git(["ls-tree", "-r", "-z", "--full-tree", commit])) else { return nil }
      let other = Set(extra + changed).subtracting([".git"])
      unmatched = unmatched?.intersection(other) ?? other
      var tree = [String: (mode: Substring, id: Substring)]()
      for entry in listing {
        let parts = entry.split(separator: "\t", maxSplits: 1), fields = parts[0].split(separator: " ")
        guard parts.count == 2, fields.count == 3 else { return false }
        tree[String(parts[1])] = (fields[0], fields[2])
      }
      trees.append(tree)
    }
    guard let unmatched, unmatched.count <= 64 else { return false }
    return unmatched.allSatisfy { name in
      var info = stat()
      guard lstat(path + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        let present = try? Data(contentsOf: URL(fileURLWithPath: path + "/" + name)) else { return false }
      return trees.contains { tree in
        guard let entry = tree[name], entry.mode == (info.st_mode & 0o100 != 0 ? "100755" : "100644") else { return false }
        let blob = Shell.runBytes(["git", "cat-file", "blob", String(entry.id)], cwd: main, timeout: 60, env: Shell.gitEnvironment())
        return blob.result.ok && blob.stdout.starts(with: present)
      }
    }
  }

  /// A registration as `git worktree add` leaves it: nothing staged, and no commit of its own.
  private static func isUntouched(_ admin: String, head: String, versions: [String], index: String?, job: PendingRecreate) -> Bool? {
    let known: Set<String> = ["HEAD", "ORIG_HEAD", "commondir", "gitdir", "locked", "index", "index.lock", "logs", "refs", "walrus-subagent"]
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: admin), known.isSuperset(of: names),
      job.branch.map({ head == "ref: refs/heads/" + $0 }) ?? versions.contains(head) else { return false }
    if let refs = FileManager.default.enumerator(atPath: admin + "/refs") {
      for case _ as String in refs where refs.fileAttributes?[.type] as? FileAttributeType != .typeDirectory { return false }
    }
    if entryExists(admin + "/logs/HEAD") {
      guard let log = try? String(contentsOfFile: admin + "/logs/HEAD", encoding: .utf8) else { return false }
      let commits = log.split(separator: "\n").flatMap { $0.split(separator: " ").prefix(2) }
      guard commits.allSatisfy({ versions.contains(String($0)) || $0.allSatisfy { $0 == "0" } }) else { return false }
    }
    guard entryExists(admin + "/index") else { return true }
    guard let staged = stagedTree(admin, main: job.main) else { return nil }
    return staged == index || versions.contains { output(g(job.main, ["rev-parse", "--verify", $0 + "^{tree}"])) == staged }
  }

  /// Read from a copy, because Git won't touch an index that has a lock beside it.
  private static func stagedTree(_ admin: String, main: String) -> String? {
    let copy = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-index-\(UUID())").path
    defer { try? FileManager.default.removeItem(atPath: copy) }
    guard (try? FileManager.default.copyItem(atPath: admin + "/index", toPath: copy)) != nil else { return nil }
    return output(gitWithIndex(copy, ["-C", main] + throwawayIndexConfig + ["write-tree"]))
  }

  private enum RecreateProgress { case complete, unused }

  /// How far a cut-off recreate got. Nil when someone has worked in the checkout since. Throws
  /// when that can't be told, as on a full disk: Git needs room even to compare files.
  private static func progress(_ path: String, admin: String?, _ notes: RemovalNotes, main: String) throws(GitError) -> RecreateProgress? {
    guard let admin, let head = notes.head, output(g(path, ["rev-parse", "--verify", "HEAD^{commit}"])) == head,
      !inProgressOperations.contains(where: { entryExists(admin + "/" + $0) }),
      g(path, ["ls-files", "--unmerged"]).stdout.isEmpty else { return nil }
    do throws(GitError) {
      let headTree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
      guard let index = stagedTree(admin, main: main) else { throw GitError("Git couldn’t read its index.") }
      let onDisk = try workingTreeForRemoval(path, headTree: headTree)
      func changes(_ tree: String) throws(GitError) -> Set<Substring> {
        Set(try checked(g(path, ["diff-tree", "-r", "-z", "--name-only", "--no-renames", tree, onDisk])).split(separator: "\0"))
      }
      guard let work = notes.work else { return index == headTree && onDisk == headTree ? .complete : nil }
      let missing = try changes(work)
      if missing.isEmpty && index == notes.index { return .complete }
      guard index == headTree || index == notes.index else { return nil }
      if try changes(headTree).isDisjoint(with: missing) { return .unused }
      // A file can be half written.
      guard let partial = holdsOnly([work, head], in: path, main: main) else { throw GitError("Git couldn’t compare the files.") }
      return partial ? .unused : nil
    } catch { throw uncheckable(path, error, notes) }
  }

  /// Nothing was touched, and the marker stays, so trying again is all it takes.
  private static func uncheckable(_ path: String, _ error: GitError, _ notes: RemovalNotes) -> GitError {
    let saved = " Your changes are still saved" + (notes.recovery.map { " on branch \($0)" } ?? "") + "."
    let full = [path, FileManager.default.temporaryDirectory.path].contains { !WorktreePutBack.hasRoom(for: 32 << 20, at: $0) }
    return full
      ? GitError("The disk is full, so Walrus couldn’t check \(path)." + saved + " Free some space, then choose Recreate Worktree.")
      : GitError("Couldn’t check \(path). \(error.message)" + saved + " Walrus will try again.")
  }

  /// Put the saved work back into a checkout Git has just made, then forget the notes. With
  /// `restored` it was found to be there already, and no file is written.
  private static func finishRecreate(_ path: String, main: String, notes: RemovalNotes,
                                     restored: Bool = false, stage: String, result: inout RecreatedWorktree) throws(GitError) {
    let caseConfig = volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"]
    let (work, index, extras, recovery) = (notes.work, notes.index, notes.extras, notes.recovery)
    result.recoveryBranch = recovery
    // Only onto the commit it was saved from: over other commits the saved files would
    // read as edits that undo them.
    if let head = notes.head, output(g(path, ["rev-parse", "--verify", "HEAD^{commit}"])) == head {
      // With no `work` nothing was uncommitted: the branch only held a detached HEAD.
      var confirmed = work == nil || restored
      if restored { result.restoredChanges = work != nil }
      if let work, !restored {
        // No hooks: `post-checkout` ran once already, for `worktree add`.
        let config = caseConfig + ["--literal-pathspecs", "-c", "core.fileMode=true", "-c", "core.hooksPath=/dev/null"]
        var files = WorktreePutBack(path: path, main: main, head: head, work: work, exact: extras.exact == true,
                                    raw: Set(extras.raw.keys), stage: stage) { args, input, index, output in
          tracedGit(path, cwd: path, config + args, input: input, index: index, output: output)
        }
        var failed = [String]()
        let began = files.run()
        if let folder = files.leftover { result.keptFolders.append(folder) }
        recreateCheckpoint?(.written)
        var full = files.outOfSpace
        if began {
          failed = files.failed + extras.restrict(at: path).filter { !files.failed.contains($0) }
          // Exactly the saved index, whatever a hook staged. A path can't stop another here.
          if let index {
            // From scratch. Git trusts the sizes it noted for a file over what is in it.
            if !tracedGit(path, cwd: path, config + ["read-tree", index]).ok {
              failed.append("staged changes")
              if let admin = absoluteGitDir(path), !WorktreePutBack.hasRoom(for: 0, at: admin) { full = true }
              result.leftoverLock = absoluteGitDir(path).map { $0 + "/index.lock" }.flatMap { entryExists($0) ? $0 : nil }
            }
            _ = tracedGit(path, cwd: path, config + ["update-index", "-q", "--refresh"])
          }
          failed += extras.respell(at: path)
        }
        if full {
          // The marker, the notes and the branch stay, so this starts again once there is room.
          throw GitError("The disk is full, so Walrus couldn’t put back "
            + (failed.isEmpty ? "your saved changes" : shownNames(failed)) + " in \(path). Everything is still saved"
            + (recovery.map { " on branch \($0)" } ?? "") + ". Free some space, then choose Recreate Worktree.")
        }
        result.unrestored = failed
        if began && failed.isEmpty {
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
          result.savedCommit = work
        }
      } else { _ = extras.respell(at: path) }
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
    // With something missing they stay, and the next removal links the branch to this path.
    if !result.restoreFailed {
      forgetRemovedWorktree(repo: main, refBases: removedWorktreeRefBases(path))
      forgetEarlierWork(repo: main, path: path)
    }
    removalSkills?.settle(path, .recreated)
    recreateCheckpoint?(.forgotten)
    try? clearRecreate(path)
  }
}
