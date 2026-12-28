import Foundation

extension Git {
  /// One physical walk, ignored directories included. Inspection and disposal use directory
  /// descriptors, so a late symlink or mount can't redirect the walk.
  struct RemovalInventory {
    private var digest = Hasher()
    var fingerprint: Int { digest.finalize() }
    var privateFiles = Set<String>()
    /// The disk's spelling of each name, by its caseless form. Nil where case counts.
    var spellings: [String: String]?
    var outputs = [String]()
    var sensitive = [String]()
    var repositories = [String]()
    var tooManyCandidates = false
    /// Skill files Walrus can place again or saves first. Still walked, but left out of the search
    /// for the user's own ignored files.
    var exempt = Set<String>()
    /// Walrus's skill folders and links, which Git would otherwise add to the recovery branch.
    var copies = [String]()

    private static let outputNames: Set<String> = [
      "node_modules", ".build", "build", "dist", "target", "DerivedData", ".next", "__pycache__", "SourcePackages", ".venv",
    ]
    private static let suffixes = [".key", ".pem", ".crt", ".cer", ".der", ".p12", ".pfx", ".jks", ".keystore",
      ".db", ".db-wal", ".db-shm", ".db-journal", ".mdb", ".kdbx", ".keychain", ".keychain-db", ".p8", ".p10", ".p7b"]

    mutating func walk(_ root: String, deleting: Bool = false, administrative: Bool = false,
                       expected: DirectoryID? = nil, afterUnlink: (() -> Void)? = nil) throws(GitError) {
      let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      var info = stat()
      guard fd >= 0 else { throw GitError("Cannot open \(root).") }
      guard fstat(fd, &info) == 0 else { close(fd); throw GitError("Cannot inspect \(root).") }
      if !deleting && faccessat(AT_FDCWD, root, _DELETE_OK, AT_SYMLINK_NOFOLLOW) != 0 {
        close(fd)
        throw GitError("No permission to delete \(root).")
      }
      if let expected, !expected.matches(root, opened: info) {
        close(fd)
        throw GitError("Folder changed at \(root).")
      }
      try visit(fd, "", device: info.st_dev, deleting: deleting, administrative: administrative, afterUnlink: afterUnlink)
      if let expected, !expected.matches(root) { throw GitError("Folder changed at \(root).") }
      if deleting && rmdir(root) != 0 { throw GitError("Cannot remove \(root): \(String(cString: strerror(errno)))") }
    }

    private mutating func visit(_ fd: Int32, _ prefix: String, device: dev_t, deleting: Bool,
                                administrative: Bool, afterUnlink: (() -> Void)?) throws(GitError) {
      guard let handle = fdopendir(fd) else {
        close(fd)
        throw GitError("Cannot check nested repositories in \(prefix).")
      }
      defer { closedir(handle) }
      var bare = 0
      while true {
        errno = 0
        guard let entry = readdir(handle) else {
          guard errno == 0 else { throw GitError("Cannot read \(prefix) while checking nested repositories.") }
          break
        }
        guard let name = withUnsafeBytes(of: &entry.pointee.d_name, { bytes in
          String(validatingUTF8: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
        }) else { throw GitError("Cannot safely read a filename in \(prefix).") }
        if name == "." || name == ".." { continue }
        let path = prefix + name
        var st = stat()
        guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw GitError("Cannot inspect \(path).") }
        guard st.st_dev == device else { throw GitError("Another volume is mounted at \(path). Unmount it first.") }
        let type = st.st_mode & S_IFMT
        let folder = type == S_IFDIR
        if !deleting {
          guard type == S_IFREG || type == S_IFLNK || folder else { throw GitError("Move special file \(path) first.") }
          guard faccessat(fd, name, _DELETE_OK, AT_SYMLINK_NOFOLLOW) == 0,
            st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
            !folder || (st.st_mode & 0o222 != 0 && faccessat(fd, name, R_OK | W_OK | X_OK, 0) == 0)
          else { throw GitError("Cannot safely remove \(path) or check it for nested repositories. Check permissions and flags.") }
          digest.combine(path)
          digest.combine(st.st_ino)
          digest.combine(st.st_mode)
          digest.combine(st.st_size)
          // Local mirrors can share immutable loose objects with the main repo, and writing a tree
          // refreshes those inodes' timestamps.
          if !(st.st_nlink > 1 && type == S_IFREG && path.contains("/objects/") && name.allSatisfy(\.isHexDigit)) {
            digest.combine(st.st_mtimespec.tv_sec)
            digest.combine(st.st_mtimespec.tv_nsec)
            digest.combine(st.st_ctimespec.tv_sec)
            digest.combine(st.st_ctimespec.tv_nsec)
          }
          if !administrative {
            if !folder { spellings?[checkoutKey(path, ignoringCase: true)] = path }
            let lower = name.lowercased()
            if lower == ".git", !prefix.isEmpty { repositories.append(path) }
            if name == "HEAD", !folder { bare |= 1 }
            if name == "objects", folder { bare |= 2 }
            if name == "refs", folder { bare |= 4 }
            // Hundreds of dependencies can each ship dist or build. Only an ignored enclosing
            // folder can exclude the whole installation.
            if folder && Self.outputNames.contains(name)
              && !prefix.split(separator: "/").contains(where: { $0 == "node_modules" || $0 == ".venv" }) {
              if outputs.count < 512 { outputs.append(path) } else { tooManyCandidates = true }
            }
            if !folder && !exempt.contains(path) {
              if type == S_IFREG && st.st_mode & 0o777 == 0o600 { privateFiles.insert(path) }
              if lower.hasPrefix(".env") || lower.contains(".sqlite") || lower.hasPrefix("id_rsa")
                || lower.hasPrefix("id_ed25519") || Self.suffixes.contains(where: lower.hasSuffix) {
                if sensitive.count < 512 { sensitive.append(path) } else { tooManyCandidates = true }
              }
            }
          }
        }
        if folder {
          let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
          guard child >= 0 else { throw GitError("Cannot check nested repositories in \(path).") }
          var opened = stat()
          guard fstat(child, &opened) == 0, opened.st_dev == device, opened.st_ino == st.st_ino else {
            close(child)
            throw GitError("Folder or volume changed at \(path).")
          }
          try visit(child, path + "/", device: device, deleting: deleting, administrative: administrative, afterUnlink: afterUnlink)
        }
        if deleting {
          guard unlinkat(fd, name, folder ? AT_REMOVEDIR : 0) == 0 else {
            throw GitError("Cannot delete \(path): \(String(cString: strerror(errno)))")
          }
          afterUnlink?()
        }
      }
      if bare == 7 && !prefix.hasSuffix("/.git/") { repositories.append(String(prefix.dropLast())) }
    }
  }

  static func inspectRemoval(_ path: String, movedFrom: String? = nil, skills: SkillRemoval? = nil, bulk: Bool = false)
    throws(GitError) -> RemovalInventory
  {
    var inventory = RemovalInventory()
    inventory.spellings = volumeIgnoresCase(path) ? [:] : nil
    inventory.exempt = skills?.exempt(bulk: bulk) ?? []
    inventory.copies = skills?.shown ?? []
    try inventory.walk(path)
    let tracked = try checkPackages(path, inventory, movedFrom: movedFrom)
    inventory.sensitive.removeAll { tracked.contains($0) }
    return inventory
  }

  /// --directory may collapse a directory whose *children* are ignored. Ask about the directory
  /// itself, without a trailing slash.
  static func ignoredOutputs(_ path: String, _ inventory: RemovalInventory) throws(GitError) -> Set<String> {
    guard !inventory.outputs.isEmpty else { return [] }
    guard let git = Shell.which("git"), !inventory.tooManyCandidates else { throw GitError("Too many build folders to inspect.") }
    let input = inventory.outputs.map { $0 + "\0" }.joined()
    let config = volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"]
    let r = Shell.runWithInput(git, config + ["--no-optional-locks", "check-ignore", "--no-index", "-z", "--stdin"],
                               input: input, cwd: path, timeout: 10, env: Shell.gitEnvironment())
    guard (r.ok || r.status == 1), r.stderr.isEmpty else { throw fail(r) }
    return Set(r.stdout.split(separator: "\0").map(String.init))
  }

  /// Verify the actual repository before excluding tracked fixtures (e.g. Sparkle's public test
  /// keys) from the ignored-file check.
  private static func checkPackages(_ path: String, _ inventory: RemovalInventory, movedFrom: String?)
    throws(GitError) -> Set<String>
  {
    guard !inventory.repositories.isEmpty else { return [] }
    let ignored = try ignoredOutputs(path, inventory)
    var clones = [(name: String, working: Bool, mirror: Bool)]()
    for marker in inventory.repositories {
      let working = (marker as NSString).lastPathComponent.lowercased() == ".git"
      let dir = working ? (marker as NSString).deletingLastPathComponent : marker
      let parts = dir.split(separator: "/")
      var scratch = parts.dropLast(2)
      // SourceKit-LSP, which Walrus runs too, keeps a second set of package clones here.
      if scratch.suffix(2) == [".build", "index-build"] { scratch = scratch.dropLast() }
      let swift = [".build", "SourcePackages"].contains(scratch.last)
        && ["checkouts", "repositories"].contains(parts[parts.count - 2])
        && ignored.contains(scratch.joined(separator: "/"))
      let modules = parts.dropLast().lastIndex(of: "node_modules")
      let node = working && modules.map { i in
        let depth = parts.count - i - 1
        return (depth == 1 || (depth == 2 && parts[i + 1].hasPrefix("@")))
          && ignored.contains { $0.hasSuffix("node_modules") && dir.hasPrefix($0 + "/") }
      } == true
      guard swift || node else {
        throw GitError("Found nested Git repository or submodule at '\(marker)'. Move or back it up before removal.")
      }
      clones.append((dir, working, swift && !working && parts[parts.count - 2] == "repositories"))
    }
    let sensitive = Set(inventory.sensitive)
    var tracked = Set<String>()
    let lock = NSLock()
    var problem: String?
    let count = min(3, clones.count)
    DispatchQueue.concurrentPerform(iterations: count) { lane in
      for i in stride(from: lane, to: clones.count, by: count) {
        guard lock.withLock({ problem == nil }) else { return }
        let (name, working, mirror) = clones[i]
        var files = Set<String>()
        let reason = packageProblem(path + "/" + name, working: working, allowMirror: mirror,
                                    root: path, movedFrom: movedFrom) { file in
          let relative = name + "/" + file
          if sensitive.contains(relative) { files.insert(relative) }
        }
        if let reason {
          lock.withLock { problem = "\(name) — \(reason)" }
          return
        }
        lock.withLock { tracked.formUnion(files) }
      }
    }
    if let problem { throw GitError(problem) }
    return tracked
  }

  private static func packageProblem(_ dir: String, working: Bool, allowMirror: Bool, root: String,
                                     movedFrom: String?, verified: (String) -> Void) -> String? {
    let admin = working ? dir + "/.git" : dir
    var info = stat()
    guard lstat(admin, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      !entryExists(admin + "/worktrees"), !entryExists(admin + "/modules"),
      !entryExists(admin + "/index.lock"), !inProgressOperations.contains(where: { entryExists(admin + "/" + $0) })
    else { return "Nested checkout, submodule, or Git operation in progress." }
    // SwiftPM uses --shared: its absolute info/alternates points at the old path after the rename.
    // Verify against the moved mirror without editing either clone or accepting arbitrary Git
    // diagnostics.
    guard let git = Shell.which("git") else { return "Cannot find Git." }
    var env = Shell.gitEnvironment()
    env["LC_ALL"] = "C"
    env["GIT_NO_LAZY_FETCH"] = "1"
    var obsolete: String?
    if let movedFrom, let link = try? String(contentsOfFile: admin + "/objects/info/alternates", encoding: .utf8) {
      let old = String(link.dropLast(link.hasSuffix("\n") ? 1 : 0))
      if old.hasPrefix(movedFrom + "/"), !old.contains("\n") {
        let alternate = root + old.dropFirst(movedFrom.count)
        guard !alternate.contains(":"), Git.path(alternate, isInside: root), entryExists(alternate) else {
          return "Cannot verify package objects after moving the checkout."
        }
        env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = alternate
        obsolete = "error: unable to normalize alternate object path: \(old)\n"
      }
    }
    let config = throwawayIndexConfig + (volumeIgnoresCase(dir) ? [] : ["-c", "core.ignorecase=false"])
    func read(_ args: [String], input: String? = nil) -> String? {
      let r = Shell.capture(git, ["--no-optional-locks", "--no-replace-objects"] + config + args,
                            env: env, cwd: dir, timeout: 60, input: input)
      if let obsolete, r.ok, r.stderr == obsolete { return r.stdout }
      return r.ok && r.stderr.isEmpty ? r.stdout : nil
    }
    guard read(["rev-parse", "--absolute-git-dir", "--is-bare-repository"]) == "\(admin)\n\(!working)\n" else {
      return "Cannot verify the package repository and its Git directory."
    }
    guard let refs = read(["for-each-ref", "--format=%(refname)"]) else { return "Cannot read package refs." }
    let names = refs.split(separator: "\n")
    guard !names.contains("refs/stash") else { return "Package has a stash." }
    if !working && entryExists(admin + "/index") { return "Bare package contains an index." }
    // SwiftPM mirror fetches put remote heads and PR refs directly in refs/*. Only this exact
    // mapping vouches for them: HEAD alone and old reflog entries don't prove remote coverage.
    func mirrorConfig(_ options: [String]) -> Bool {
      let args = ["config"] + options + ["-z", "--get-regexp", #"^remote\..*\.(mirror|fetch)$"#]
      return read(args)?.split(separator: "\0").sorted()
        == ["remote.origin.fetch\n+refs/*:refs/*", "remote.origin.mirror\ntrue"]
    }
    if allowMirror, !names.isEmpty, mirrorConfig(["--local", "--no-includes"]), mirrorConfig([]) {
      guard read(["rev-list", "--max-count=1", "--reflog", "HEAD", "--not", "--glob=refs/*"]) == ""
      else { return "Mirror has private HEAD or reflog history." }
      return nil
    }
    guard names.contains(where: { $0.hasPrefix("refs/remotes/") || $0.hasPrefix("refs/tags/") }),
      read(["rev-list", "--max-count=1", "--all", "--reflog", "--not", "--remotes", "--tags"]) == ""
    else { return "Cannot verify every package commit against remote-tracking refs or tags." }
    if working {
      guard read(["status", "--porcelain=v1", "--untracked-files=all", "--ignored", "--ignore-submodules=none"]) == "",
        let files = read(["-c", "core.quotePath=true", "ls-files", "--stage", "-v"])
      else { return "Package has local files or edits." }
      let entries = files.split(separator: "\n")
      guard entries.allSatisfy({ $0.hasPrefix("H 100") || $0.hasPrefix("H 120000 ") || $0.hasPrefix("H 160000 ") }) else {
        return "Package has hidden index entries."
      }
      // A gitlink alone has no local content. An initialized submodule, or files under an
      // uninitialized one, must block removal.
      if entries.contains(where: { $0.hasPrefix("H 160000 ") }) {
        guard let listing = read(["ls-files", "--stage", "-z"]) else { return "Cannot verify package submodules." }
        for entry in listing.split(separator: "\0") where entry.hasPrefix("160000 ") {
          let child = dir + "/" + String(entry.drop(while: { $0 != "\t" }).dropFirst())
          if !entryExists(child) { continue }
          guard lstat(child, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            (try? FileManager.default.contentsOfDirectory(atPath: child))?.isEmpty == true else {
            return "Package has a populated submodule."
          }
        }
      }
      // Clean filters can hide real local changes.
      let regular = entries.filter { $0.hasPrefix("H 100") }
      if !regular.isEmpty {
        let paths = regular.map { String($0.drop(while: { $0 != "\t" }).dropFirst()) + "\n" }.joined()
        let hashes = regular.compactMap { $0.split(separator: " ", maxSplits: 3).dropFirst(2).first }
        guard hashes.count == regular.count,
          read(["hash-object", "--no-filters", "--stdin-paths"], input: paths) == hashes.joined(separator: "\n") + "\n"
        else { return "Package contains changed raw file content." }
        for entry in regular { verified(String(entry.drop(while: { $0 != "\t" }).dropFirst())) }
      }
    }
    return nil
  }
}
