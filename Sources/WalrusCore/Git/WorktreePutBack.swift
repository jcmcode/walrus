import CryptoKit
import Foundation

/// Puts the files saved at a removal back into a checkout Git has just made.
///
/// Every file is first written in full to a folder beside the checkout and compared with its
/// saved ID. Only then does it take its place, by a rename, so a full disk or a Git that gives
/// up leaves the old file and never half of a new one. Every path stands for itself: one that
/// can't be put back is named, and the rest still are. Only paths that had changes are
/// written, and only over what was there at the start: someone may already be working here.
struct WorktreePutBack {
  let path: String
  let main: String
  let head: String
  let work: String
  /// The saved blobs are the bytes that were on disk. Notes from an older build have what Git
  /// would commit, so there its filters have the last word, except for `raw`.
  let exact: Bool
  let raw: Set<String>
  /// Where files are prepared. On the checkout's disk, and named in the marker, so a later
  /// Walrus can clear what a crash leaves.
  let stage: String
  /// Git in the checkout, optionally with standard input from a file, another index, and
  /// standard output to a file.
  let git: (_ args: [String], _ input: URL?, _ index: String?, _ output: String?) -> Shell.Result

  /// Paths that aren't as they were saved.
  private(set) var failed = [String]()
  /// The disk was full. Freeing space is all it takes to try again.
  private(set) var outOfSpace = false
  /// The preparing folder, if a file someone else wrote is in it.
  private(set) var leftover: String?

  private struct Change {
    let old, new: String  // modes, "000000" for none
    let id: String
    let name: String
    var isGone: Bool { new == "000000" }
    var isLink: Bool { new == "120000" }
    var isSubmodule: Bool { new == "160000" }
    var folder: String { (name as NSString).deletingLastPathComponent }
    var leaf: String { (name as NSString).lastPathComponent }
  }
  private let base: String
  private var before: [String: stat] = [:]

  init(path: String, main: String, head: String, work: String, exact: Bool, raw: Set<String>, stage: String,
       git: @escaping (_ args: [String], _ input: URL?, _ index: String?, _ output: String?) -> Shell.Result) {
    (self.path, self.main, self.head, self.work, self.exact, self.raw, self.stage, self.git)
      = (path, main, head, work, exact, raw, stage, git)
    base = Git.canonicalPath(path)
  }

  /// False when the list of changes couldn't be read, and nothing was touched.
  mutating func run() -> Bool {
    guard var changes = savedChanges() else { return false }
    for change in changes { before[change.name] = info(change.name) }
    guard let converted = convertedByGit(changes) else { return false }
    let same = unchangedOnDisk(changes)
    changes.removeAll { same.contains($0.name) }

    let files = changes.filter { !$0.isGone && !$0.isSubmodule } + converted
    let ready = prepare(files)
    let missing = files.filter { ready[$0.name] == nil }.map(\.name)
    failed += missing
    Git.recreateCheckpoint?(.prepared)

    // What goes comes before what is new. A folder has to be empty before a file can take its
    // name, and a name in another case can be the same file. If the new one isn't ready, the
    // old ones stay.
    let kept = keptSpellings(changes)
    let waiting = Set(missing.map { Git.checkoutKey($0, ignoringCase: true) })
    func isWaited(_ name: String) -> Bool {
      if waiting.isEmpty { return false }
      var part = Git.checkoutKey(name, ignoringCase: true)
      while !part.isEmpty {
        if waiting.contains(part) { return true }
        part = (part as NSString).deletingLastPathComponent
      }
      return false
    }
    for change in changes where change.isGone && !kept.contains(change.name) {
      if isWaited(change.name) || !remove(change) { failed.append(change.name) }
    }
    for change in changes where change.isSubmodule && change.old != "160000" {
      if !remove(change) || !makeFolder(change.name) { failed.append(change.name) }
    }
    for change in files {
      if let file = ready[change.name], !install(file, change) { failed.append(change.name) }
    }
    _ = rmdir(stage + "/new")
    if rmdir(stage) != 0, Git.entryExists(stage) { leftover = stage }
    return true
  }

  // MARK: - What changed

  private mutating func savedChanges() -> [Change]? {
    let diff = Shell.runBytes(["git", "-C", path, "diff-tree", "-r", "-z", "--raw", "--no-abbrev", "--no-renames", head, work],
      timeout: 60, env: Shell.gitEnvironment())
    guard diff.result.ok else { return nil }
    var changes = [Change]()
    let fields = diff.stdout.split(separator: 0, omittingEmptySubsequences: true)
    guard fields.count % 2 == 0 else { return nil }
    for i in stride(from: 0, to: fields.count, by: 2) {
      let info = String(decoding: fields[i], as: UTF8.self).dropFirst().split(separator: " ")
      guard info.count == 5 else { return nil }
      let name = String(decoding: fields[i + 1], as: UTF8.self)
      // Not a name this disk can hold, or one that must never be written.
      guard Data(name.utf8) == Data(fields[i + 1]), !name.split(separator: "/", omittingEmptySubsequences: false)
        .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else {
        failed.append(name)
        continue
      }
      changes.append(Change(old: String(info[0]), new: String(info[1]), id: String(info[3]), name: name))
    }
    return changes
  }

  /// Files with the committed content, but not with the bytes Git just wrote for it: someone had
  /// changed only the line endings, or the attributes. One that isn't as Git wrote it is left
  /// alone. Git is asked last: an edit before that shows up there, and a later one changes what
  /// `before` noted, which `install` compares.
  private mutating func convertedByGit(_ changes: [Change]) -> [Change]? {
    guard exact || !raw.isEmpty else { return [] }
    let tree = Shell.runBytes(["git", "-C", main, "ls-tree", "-r", "-z", work], timeout: 60, env: Shell.gitEnvironment())
    guard tree.result.ok else { return nil }
    let skip = Set(changes.map(\.name))
    var different = [Change]()
    for entry in tree.stdout.split(separator: 0) {
      let parts = String(decoding: entry, as: UTF8.self).split(separator: "\t", maxSplits: 1), fields = parts[0].split(separator: " ")
      guard parts.count == 2, fields.count == 3, fields[0].hasPrefix("100"), !skip.contains(String(parts[1])),
        exact || raw.contains(String(parts[1])) else { continue }
      let change = Change(old: String(fields[0]), new: String(fields[0]), id: String(fields[2]), name: String(parts[1]))
      guard let found = info(change.name), isRight(found, change), let id = Self.blobID(base + "/" + change.name, like: change.id),
        id != change.id else { continue }
      before[change.name] = found
      different.append(change)
    }
    Git.recreateCheckpoint?(.compared)
    if different.isEmpty { return [] }
    let listing = Shell.runBytes(["git", "-C", path, "diff-index", "-z", "--name-only", "--no-renames", head], timeout: 60, env: Shell.gitEnvironment())
    guard listing.result.ok else { return nil }
    let edited = Set(listing.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    return different.filter { !edited.contains($0.name) }
  }

  /// Already as it was saved. With filters, Git calls files changed that nobody touched.
  private func unchangedOnDisk(_ changes: [Change]) -> Set<String> {
    // Not under a name that only differs in case from one that has to go.
    let gone = Git.volumeIgnoresCase(path) ? Set(changes.filter(\.isGone).map { Git.checkoutKey($0.name, ignoringCase: true) }) : []
    return Set(changes.filter { change in
      guard !change.isGone, !change.isSubmodule, let found = info(change.name), isRight(found, change),
        gone.isEmpty || !gone.contains(Git.checkoutKey(change.name, ignoringCase: true)) else { return false }
      return Self.blobID(base + "/" + change.name, like: change.id) == change.id
    }.map(\.name))
  }

  /// Where case doesn't count, two names in a tree can be one file. Don't delete it under one
  /// name when the saved work has it under the other.
  private func keptSpellings(_ changes: [Change]) -> Set<String> {
    let gone = changes.filter(\.isGone)
    guard !gone.isEmpty, Git.volumeIgnoresCase(path) else { return [] }
    let tree = Shell.runBytes(["git", "-C", main, "ls-tree", "-r", "-z", "--name-only", work], timeout: 60, env: Shell.gitEnvironment())
    guard tree.result.ok else { return Set(gone.map(\.name)) }
    let written = Set(changes.filter { !$0.isGone }.map(\.name))
    let staying = Set(tree.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { !written.contains($0) }
      .map { Git.checkoutKey($0, ignoringCase: true) })
    return Set(gone.map(\.name).filter { staying.contains(Git.checkoutKey($0, ignoringCase: true)) })
  }

  /// The ID Git gives these bytes. Nil when they can't all be read.
  static func blobID(_ file: String, like id: String) -> String? {
    var found = stat()
    guard lstat(file, &found) == 0 else { return nil }
    var sha1 = Insecure.SHA1(), sha256 = SHA256()
    let long = id.count == 64
    func add(_ data: Data) { if long { sha256.update(data: data) } else { sha1.update(data: data) } }
    func result() -> String { (long ? Array(sha256.finalize()) : Array(sha1.finalize())).map { String(format: "%02x", $0) }.joined() }
    if found.st_mode & S_IFMT == S_IFLNK {
      var target = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 1)
      let count = readlink(file, &target, target.count)
      guard count >= 0, count < target.count else { return nil }
      add(Data("blob \(count)\0".utf8) + Data(target.prefix(count)))
      return result()
    }
    let fd = Darwin.open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    guard fstat(fd, &found) == 0, found.st_mode & S_IFMT == S_IFREG else { return nil }
    add(Data("blob \(found.st_size)\0".utf8))
    var left = Int(found.st_size)
    var buffer = [UInt8](repeating: 0, count: min(max(left, 1), 1 << 20))
    while left > 0 {
      let count = Darwin.read(fd, &buffer, min(left, buffer.count))
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { return nil }
      buffer.withUnsafeBytes { add(Data($0.prefix(count))) }
      left -= count
    }
    return result()
  }

  // MARK: - Preparing

  /// The verified file for each name that could be prepared.
  private mutating func prepare(_ files: [Change]) -> [String: String] {
    guard !files.isEmpty else { return [:] }
    for folder in [stage, stage + "/new"] where mkdir(folder, 0o700) != 0 {
      noteSpace(errno)
      return [:]
    }
    var ready = [String: String]()
    let index = stage + "/index", tree = stage + "/tree"
    if git(["read-tree", work], nil, index, nil).ok { checkOut(files, index: index, into: tree) }
    for (i, change) in files.enumerated() {
      let file = stage + "/new/\(i)", made = tree + "/" + change.name, part = stage + "/part"
      // What Git wrote, if it is all there and no filter changed it. Otherwise the bytes themselves.
      if isSaved(made, change), rename(made, file) == 0 { ready[change.name] = file }
      else {
        _ = unlink(made)
        // Only whole files get a name in `new`, so what a crash leaves half done is known.
        if writeBlob(change, to: part), isSaved(part, change), rename(part, file) == 0 { ready[change.name] = file }
        else {
          // Before the half that was written makes room again, and after it.
          if !Self.hasRoom(for: 0, at: stage) { outOfSpace = true }
          _ = unlink(part)
          // Git says that it couldn't write, but not why.
          let size = Int64(git(["cat-file", "-s", change.id], nil, nil, nil).stdout.trimmingCharacters(in: .newlines))
          if let size, !Self.hasRoom(for: size, at: stage) { outOfSpace = true }
        }
      }
    }
    for name in ["index", "index.lock", "list"] { _ = unlink(stage + "/" + name) }
    try? FileManager.default.removeItem(atPath: tree)
    return ready
  }

  /// Git can give up on all files because of one, so those that are missing afterwards are
  /// tried again in halves.
  private func checkOut(_ files: [Change], index: String, into tree: String) {
    let list = stage + "/list"
    guard (try? Data(files.map { $0.name + "\0" }.joined().utf8).write(to: URL(fileURLWithPath: list))) != nil else { return }
    let args = ["checkout-index", "-q", "-z", "--stdin", "--prefix=" + tree + "/"]
    // The saved attributes, not those that are in the checkout so far. Older Gits can't.
    var result = git(["--attr-source=" + work] + args, URL(fileURLWithPath: list), index, nil)
    if result.status == 129 { result = git(args, URL(fileURLWithPath: list), index, nil) }
    if result.ok { return }
    var found = stat()
    let missing = files.filter { lstat(tree + "/" + $0.name, &found) != 0 }
    guard files.count > 1, !missing.isEmpty else { return }
    if missing.count == 1 { return checkOut(missing, index: index, into: tree) }
    checkOut(Array(missing.prefix(missing.count / 2)), index: index, into: tree)
    checkOut(Array(missing.dropFirst(missing.count / 2)), index: index, into: tree)
  }

  /// With a little to spare for the disk's own bookkeeping.
  static func hasRoom(for size: Int64, at path: String) -> Bool {
    var disk = statfs()
    guard statfs(path, &disk) == 0 else { return true }
    return Int64(disk.f_bavail) * Int64(disk.f_bsize) > size + (1 << 20)
  }

  private mutating func noteSpace(_ code: Int32) { if code == ENOSPC || code == EDQUOT { outOfSpace = true } }

  private func writeBlob(_ change: Change, to file: String) -> Bool {
    guard git(["cat-file", "blob", change.id], nil, nil, file).ok else { return false }
    if change.isLink {
      guard let target = try? Data(contentsOf: URL(fileURLWithPath: file)), unlink(file) == 0,
        symlink(String(decoding: target, as: UTF8.self), file) == 0 else { return false }
      return true
    }
    let mask = umask(0)
    umask(mask)
    return chmod(file, (change.new == "100755" ? 0o777 : 0o666) & ~mask) == 0
  }

  /// All bytes are there, and have reached the disk's own bookkeeping.
  private mutating func isSaved(_ file: String, _ change: Change) -> Bool {
    var found = stat()
    guard lstat(file, &found) == 0, isRight(found, change) else { return false }
    if !change.isLink {
      let fd = Darwin.open(file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      guard fsync(fd) == 0 else {
        noteSpace(errno)
        return false
      }
    }
    if Self.blobID(file, like: change.id) == change.id { return true }
    guard !exact, !change.isLink, !raw.contains(change.name) else { return false }
    // Written by Git's filters. It is right if they would turn it into what was saved.
    return git(["hash-object", "--path=" + change.name, "--", file], nil, nil, nil).stdout.trimmingCharacters(in: .newlines) == change.id
  }

  private func isRight(_ found: stat, _ change: Change) -> Bool {
    switch found.st_mode & S_IFMT {
    case S_IFLNK: change.isLink
    case S_IFREG: change.new == (found.st_mode & 0o100 != 0 ? "100755" : "100644")
    default: false
    }
  }

  // MARK: - In the checkout

  /// Never through a link, which could lead out of the checkout.
  private func open(_ folder: String) -> Int32 {
    Darwin.open(folder.isEmpty ? base : base + "/" + folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
  }

  private func info(_ name: String) -> stat? {
    let fd = open((name as NSString).deletingLastPathComponent)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    return Self.info((name as NSString).lastPathComponent, in: fd)
  }

  private static func info(_ leaf: String, in fd: Int32) -> stat? {
    var found = stat()
    return fstatat(fd, leaf, &found, AT_SYMLINK_NOFOLLOW) == 0 ? found : nil
  }

  /// The change time moves with a rename, so it can't count.
  private func isUntouched(_ found: stat, _ name: String) -> Bool {
    guard let start = before[name] else { return false }
    return found.st_dev == start.st_dev && found.st_ino == start.st_ino && found.st_size == start.st_size && found.st_mode == start.st_mode
      && found.st_mtimespec.tv_sec == start.st_mtimespec.tv_sec && found.st_mtimespec.tv_nsec == start.st_mtimespec.tv_nsec
  }

  /// Takes the old file away, and folders that were only there for it. True when it is gone.
  private func remove(_ change: Change) -> Bool {
    let fd = open(change.folder)
    guard fd >= 0 else { return true }  // its folder isn't there either
    defer { close(fd) }
    guard let found = Self.info(change.leaf, in: fd) else { return true }
    if found.st_mode & S_IFMT == S_IFDIR { return change.old == "160000" ? unlinkat(fd, change.leaf, AT_REMOVEDIR) == 0 : true }
    guard isUntouched(found, change.name), unlinkat(fd, change.leaf, 0) == 0 else { return false }
    guard change.isGone else { return true }
    var folder = change.folder
    while !folder.isEmpty {
      let parent = open((folder as NSString).deletingLastPathComponent)
      guard parent >= 0 else { return true }
      defer { close(parent) }
      // Fails, as it should, while anything is left in it.
      guard unlinkat(parent, (folder as NSString).lastPathComponent, AT_REMOVEDIR) == 0 else { return true }
      folder = (folder as NSString).deletingLastPathComponent
    }
    return true
  }

  private mutating func makeFolder(_ folder: String) -> Bool {
    var fd = open("")
    guard fd >= 0 else { return false }
    defer { close(fd) }
    for part in folder.split(separator: "/").map(String.init) {
      if mkdirat(fd, part, 0o777) != 0 && errno != EEXIST {
        noteSpace(errno)
        return false
      }
      let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { return false }
      close(fd)
      fd = next
    }
    return true
  }

  /// One rename, or one exchange with the old file. If that turns out not to be the file from
  /// the start, someone has just saved another there. It goes back, and the path is named.
  private mutating func install(_ file: String, _ change: Change) -> Bool {
    var isOurs = true
    defer { if isOurs { _ = unlink(file) } }
    guard makeFolder(change.folder) else { return false }
    let fd = open(change.folder)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    if let found = Self.info(change.leaf, in: fd) {
      if found.st_mode & S_IFMT == S_IFDIR {
        // Only an empty folder gives way. Whatever is in it isn't in the saved work.
        guard Self.removeEmpty(change.leaf, in: fd) else { return false }
      } else {
        guard isUntouched(found, change.name) else { return false }
        guard renameatx_np(AT_FDCWD, file, fd, change.leaf, UInt32(RENAME_SWAP)) == 0 else {
          // Disks other than APFS may not exchange files. Look once more, then replace it.
          guard errno == ENOTSUP, let now = Self.info(change.leaf, in: fd), isUntouched(now, change.name) else { return false }
          return renameat(AT_FDCWD, file, fd, change.leaf) == 0
        }
        var old = stat()
        if lstat(file, &old) == 0, isUntouched(old, change.name) { return true }
        isOurs = renameatx_np(AT_FDCWD, file, fd, change.leaf, UInt32(RENAME_SWAP)) == 0
        return false
      }
    }
    if renameatx_np(AT_FDCWD, file, fd, change.leaf, UInt32(RENAME_EXCL)) == 0 { return true }
    if errno == ENOTSUP, Self.info(change.leaf, in: fd) == nil, renameat(AT_FDCWD, file, fd, change.leaf) == 0 { return true }
    noteSpace(errno)
    return false
  }

  /// A folder with nothing but folders in it.
  private static func removeEmpty(_ name: String, in parent: Int32) -> Bool {
    if unlinkat(parent, name, AT_REMOVEDIR) == 0 { return true }
    let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0, let dir = fdopendir(fd) else { if fd >= 0 { close(fd) }; return false }
    defer { closedir(dir) }
    var names = [String]()
    while let entry = readdir(dir) {
      let child = withUnsafeBytes(of: &entry.pointee.d_name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
      if child != "." && child != ".." { names.append(child) }
    }
    return names.allSatisfy { removeEmpty($0, in: fd) } && unlinkat(parent, name, AT_REMOVEDIR) == 0
  }

  /// Clear a folder a crash left. A file there is a saved one, or an old one that was just
  /// exchanged for it. Any other can be someone's, exchanged at the wrong moment, and stays.
  /// True when nothing is left.
  static func clear(_ stage: String, versions: [String], main: String) -> Bool {
    guard Git.entryExists(stage) else { return true }
    for name in ["tree", "part", "index", "index.lock", "list"] { try? FileManager.default.removeItem(atPath: stage + "/" + name) }
    guard let files = UnchangedFiles(stage) else { return false }
    var known = Set<String>()
    for commit in versions {
      let tree = Shell.runBytes(["git", "-C", main, "ls-tree", "-r", "-z", commit], timeout: 60, env: Shell.gitEnvironment())
      guard tree.result.ok else { return false }
      for entry in tree.stdout.split(separator: 0) {
        if let info = entry.split(separator: 9, maxSplits: 1).first, let id = info.split(separator: 32).last { known.insert(String(decoding: id, as: UTF8.self)) }
      }
    }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: stage + "/new")) ?? []
    guard names.allSatisfy({ blobID(stage + "/new/" + $0, like: versions.first ?? "").map(known.contains) == true }) else { return false }
    return files.remove()
  }
}
