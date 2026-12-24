import Foundation

extension Git {
  /// Data Git's checkout step cannot recover from a tree alone. Paths are repository
  /// input, including when the notes were written by another version of Walrus.
  struct WorktreeExtras: Codable, Equatable {
    var raw: [String: String] = [:]
    var restricted: [String] = []
    var retainsHistory = false
    /// The saved tree has every file's own bytes. Notes from an older build may have what Git
    /// would commit instead.
    var exact: Bool?
    /// How a name was written on a disk that ignores case, where Git has it another way.
    var spellings: [String: String]?
    var empty: Bool { raw.isEmpty && restricted.isEmpty && !retainsHistory && exact != true && spellings == nil }

    func save(in path: String) throws(GitError) -> String? {
      guard !empty else { return nil }
      guard let git = Shell.which("git"), let data = try? JSONEncoder().encode(self) else {
        throw GitError("Cannot store worktree metadata.")
      }
      return try checked(Shell.runWithInput(git, ["hash-object", "-w", "--stdin"],
        input: String(decoding: data, as: UTF8.self), cwd: path, timeout: 60, env: Shell.gitEnvironment()))
    }

    /// The files whose bytes or permissions couldn't be put back.
    func restore(at path: String, work: String) -> [String] {
      let base = canonicalPath(path)
      let restricted = Set(restricted)
      let files = restricted.union(raw.keys)
      guard !files.isEmpty else { return [] }
      // Process arguments can decompose accented names. Match Git's tree directly.
      guard !work.isEmpty, work.allSatisfy(\.isHexDigit) else { return files.sorted() }
      let tree = g(path, ["ls-tree", "-rz", work])
      guard tree.ok else { return files.sorted() }
      var blobs = [String: String]()
      for entry in tree.stdout.split(separator: "\0") where entry.hasPrefix("100") {
        let parts = entry.split(separator: "\t", maxSplits: 1)
        guard parts.count == 2, let oid = parts[0].split(separator: " ").last else { continue }
        // Two entries that look the same: neither can be told from the other.
        if files.contains(String(parts[1])), blobs.updateValue(String(oid), forKey: String(parts[1])) != nil { blobs[String(parts[1])] = "" }
      }
      return files.filter { !restore($0, id: blobs[$0], in: base, path: path) }.sorted()
    }

    private func restore(_ file: String, id: String?, in base: String, path: String) -> Bool {
      let parts = file.split(separator: "/", omittingEmptySubsequences: false)
      guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }),
        !file.contains("\0"), let id, !id.isEmpty, raw[file] == nil || raw[file] == id else { return false }
      let fd = open(base + "/" + file, O_RDWR | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
      if restricted.contains(file), fchmod(fd, 0o600) != 0 { return false }
      guard raw[file] != nil else { return true }
      let blob = Shell.runBytes(["git", "cat-file", "blob", id], cwd: path, timeout: 120, env: Shell.gitEnvironment())
      guard blob.result.ok else { return false }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      do {
        if Int(info.st_size) == blob.stdout.count, try (handle.readToEnd() ?? Data()) == blob.stdout { return true }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: blob.stdout)
        return true
      } catch { return false }
    }

    /// Renames only. The files that couldn't be, or that aren't there under either name.
    func respell(at path: String) -> [String] {
      let base = canonicalPath(path)
      return (spellings ?? [:]).sorted { $0.key < $1.key }.filter { name, wanted in
        let from = name.split(separator: "/").map(String.init), to = wanted.split(separator: "/").map(String.init)
        guard from.count == to.count, checkoutKey(name, ignoringCase: true) == checkoutKey(wanted, ignoringCase: true),
          !to.contains(where: { $0 == ".." || $0 == "." || $0.lowercased() == ".git" }) else { return true }
        for i in from.indices where from[i] != to[i] {
          let folder = open(([base] + to[..<i]).joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
          guard folder >= 0 else { return true }
          defer { close(folder) }
          if renameat(folder, from[i], folder, to[i]) != 0 { return true }
        }
        return false
      }.map(\.key)
    }
  }

  /// Exclude only history reachable outside this registration. Running --reflog
  /// in the linked checkout itself would let its own HEAD log vouch for its safety.
  static func privateCommits(_ path: String, main: String, head: String) throws(GitError) -> [String] {
    let log = try checked(g(path, ["--no-optional-locks", "reflog", "show", "--format=%H", "HEAD"]))
    let refs = try checked(g(path, ["for-each-ref", "--format=%(objectname)", "refs/worktree/"]))
    let candidates = Set((log + "\n" + refs).split(separator: "\n").map(String.init)).subtracting([head])
    guard !candidates.isEmpty else { return [] }
    guard let git = Shell.which("git") else { throw GitError("Cannot verify the worktree's private history.") }
    let input = (["^" + head] + candidates.sorted()).joined(separator: "\n") + "\n"
    let unique = try checked(Shell.runWithInput(git, ["--no-replace-objects", "rev-list", "--single-worktree",
      "--not", "--exclude=refs/walrus/*", "--all", "--reflog", "--not", "--stdin"],
      input: input, cwd: main, timeout: 60, env: Shell.gitEnvironment()))
    let tips = unique.split(separator: "\n").map(String.init).filter(candidates.contains)
    guard tips.count < 512 else { throw GitError("Too many private commits. Create branches for them first.") }
    return tips
  }

  /// A named removal can save edits, but the same physical and Git checks
  /// must succeed before offering it. Never ask Git to run in a parked folder.
  package static func previewWorktreeRemoval(_ path: String) -> Result<String?, GitError> {
    do throws(GitError) {
      guard !removalPending(path), let main = mainWorktreePath(path),
        let wt = linkedWorktrees(main).first(where: { checkoutKey($0.path) == checkoutKey(path) }),
        !wt.isLocked, let head = wt.head else { throw GitError("Checkout is unavailable or locked.") }
      let skills = try holdSkills(wt.path, common: checked(g(main, ["rev-parse", "--path-format=absolute", "--git-common-dir"])))
      skills?.release()  // only the removal itself needs to keep refreshes out
      let inventory = try inspectRemoval(wt.path, skills: skills)
      let contents = try WorktreeContents(wt.path, main: main, head: head, cleanOnly: false, bulk: false, inventory: inventory)
      var warnings = [String]()
      if let skills, !skills.leftovers.isEmpty { warnings.append("Changed files in \(skills.summary) will be saved in Skills.") }
      if !contents.commits.isEmpty { warnings.append("Worktree-only commits will stay on a recovery branch.") }
      if let ignored = contents.ignored { warnings.append(ignored) }
      return .success(warnings.isEmpty ? nil : warnings.joined(separator: "\n\n"))
    } catch { return .failure(error) }
  }

  struct WorktreeContents {
    let index, working: String
    let fingerprint: Int
    let ignored: String?
    let commits: [String]
    var extra: WorktreeExtras

    init(_ path: String, main: String, head: String, cleanOnly: Bool, bulk: Bool,
         inventory: RemovalInventory, lockedIndex: String? = nil) throws(GitError) {
      let tree = try checked(g(path, ["rev-parse", "--verify", "\(head)^{tree}"]))
      if let lockedIndex {
        // Git must not write to the locked real index during the post-rename check.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-index-\(UUID())")
        defer { try? FileManager.default.removeItem(at: copy) }
        do { try FileManager.default.copyItem(atPath: lockedIndex, toPath: copy.path) }
        catch { throw GitError("Cannot verify the locked worktree index.") }
        index = try checked(gitWithIndex(copy.path, ["-C", path] + throwawayIndexConfig + ["write-tree"]))
      } else {
        index = try checked(g(path, ["-c", "core.hooksPath=/dev/null", "write-tree"]))
      }
      var extra = WorktreeExtras()
      working = try workingTreeForRemoval(path, headTree: tree, inventory: inventory, extra: &extra)
      if cleanOnly && (index != tree || working != tree || !extra.restricted.isEmpty) {
        throw GitError("The checkout has unsaved changes or private file permissions.")
      }
      commits = try privateCommits(path, main: main, head: head)
      if cleanOnly && !commits.isEmpty {
        throw GitError("Private commits in the worktree HEAD log or refs/worktree. Save them to a branch first.")
      }
      extra.retainsHistory = !commits.isEmpty
      self.extra = extra
      fingerprint = inventory.fingerprint
      ignored = localFileWarning(path, main: main, inventory: inventory)
      if bulk, let ignored { throw GitError(ignored) }
    }
  }
}
