import Foundation

/// Puts the files saved at a removal back into a checkout Git has just made. Every path stands
/// for itself: one that can't be put back is named, and the rest still are. Only paths that
/// had changes are written, because someone may already have opened another file here.
struct WorktreePutBack {
  let path: String
  let main: String
  let head: String
  let work: String
  /// The saved blobs are the bytes that were on disk. Notes from an older build have what Git
  /// would commit, so there its filters have the last word.
  let exact: Bool
  /// Git in the checkout, optionally with standard input from a file and another index.
  let git: (_ args: [String], _ input: URL?, _ index: String?) -> Shell.Result
  private(set) var failed = [String]()

  private struct Change {
    let old, new: String  // modes, "000000" for none
    let id: String
    let name: String
    var isLink: Bool { new == "120000" }
    var isSubmodule: Bool { new == "160000" }
    var folder: String { (name as NSString).deletingLastPathComponent }
  }
  private let base: String

  init(path: String, main: String, head: String, work: String, exact: Bool,
       git: @escaping (_ args: [String], _ input: URL?, _ index: String?) -> Shell.Result) {
    (self.path, self.main, self.head, self.work, self.exact, self.git) = (path, main, head, work, exact, git)
    base = Git.canonicalPath(path)
  }

  /// False when the list of changes couldn't be read, and nothing was touched.
  mutating func run() -> Bool {
    let diff = Shell.runBytes(["git", "-C", path, "diff-tree", "-r", "-z", "--raw", "--no-abbrev", "--no-renames", head, work],
      timeout: 60, env: Shell.gitEnvironment())
    guard diff.result.ok else { return false }
    var changes = [Change]()
    let fields = diff.stdout.split(separator: 0, omittingEmptySubsequences: true)
    guard fields.count % 2 == 0 else { return false }
    for i in stride(from: 0, to: fields.count, by: 2) {
      let info = String(decoding: fields[i], as: UTF8.self).dropFirst().split(separator: " ")
      guard info.count == 5 else { return false }
      let name = String(decoding: fields[i + 1], as: UTF8.self)
      // Not a name this disk can hold, or one that must never be written.
      guard Data(name.utf8) == Data(fields[i + 1]), !name.split(separator: "/", omittingEmptySubsequences: false)
        .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else {
        failed.append(name)
        continue
      }
      changes.append(Change(old: String(info[0]), new: String(info[1]), id: String(info[3]), name: name))
    }
    let converted = exact ? convertedByGit(changes) : []
    let same = unchangedOnDisk(changes)
    changes.removeAll { same.contains($0.name) }

    // All old versions first. A folder has to be empty before a file can take its name. What
    // only goes comes before what is replaced: it can be the same file in another case, and
    // its folder has to go with it.
    let kept = keptSpellings(changes)
    for change in changes.filter({ $0.new == "000000" }) + changes.filter({ $0.new != "000000" }) where !(change.old == "160000" && change.isSubmodule) && !kept.contains(change.name) {
      clear(change)
    }
    var files = [Change]()
    for change in changes where change.new != "000000" {
      guard makeFolder(change.folder), makeRoom(change) else {
        failed.append(change.name)
        continue
      }
      if change.isSubmodule {
        if mkdir(base + "/" + change.name, 0o777) != 0 && errno != EEXIST { failed.append(change.name) }
      } else { files.append(change) }
    }
    // Attributes decide how Git writes the others.
    checkOut(files.filter { ($0.name as NSString).lastPathComponent == ".gitattributes" })
    checkOut(files.filter { ($0.name as NSString).lastPathComponent != ".gitattributes" })
    converted.forEach { writeBlob($0, over: true) }
    failed += files.filter { !isThere($0) }.map(\.name)
    return true
  }

  /// Already as it was saved. With filters, Git calls files changed that nobody touched.
  private func unchangedOnDisk(_ changes: [Change]) -> Set<String> {
    // Not under a name that only differs in case from one that has to go.
    let gone = Git.volumeIgnoresCase(path) ? Set(changes.filter { $0.new == "000000" }.map { Git.checkoutKey($0.name, ignoringCase: true) }) : []
    let files = changes.filter { $0.new.hasPrefix("100") && isThere($0) && (gone.isEmpty || !gone.contains(Git.checkoutKey($0.name, ignoringCase: true))) }
    let ids = rawIDs(files.map(\.name))
    return Set(files.filter { ids[$0.name] == $0.id }.map(\.name))
  }

  /// Files with the committed content, but not with the bytes Git just wrote for it: someone had
  /// changed only the line endings, or the attributes. One that isn't as Git wrote it is left alone.
  private func convertedByGit(_ changes: [Change]) -> [Change] {
    let tree = Shell.runBytes(["git", "-C", main, "ls-tree", "-r", "-z", work], timeout: 60, env: Shell.gitEnvironment())
    let edited = Shell.runBytes(["git", "-C", path, "diff-index", "-z", "--name-only", "--no-renames", head], timeout: 60, env: Shell.gitEnvironment())
    guard tree.result.ok, edited.result.ok else { return [] }
    let skip = Set(changes.map(\.name)).union(edited.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    let files = tree.stdout.split(separator: 0).compactMap { entry -> Change? in
      let parts = String(decoding: entry, as: UTF8.self).split(separator: "\t", maxSplits: 1), info = parts[0].split(separator: " ")
      guard parts.count == 2, info.count == 3, info[0].hasPrefix("100"), !skip.contains(String(parts[1])) else { return nil }
      return Change(old: String(info[0]), new: String(info[0]), id: String(info[2]), name: String(parts[1]))
    }.filter(isThere)
    let ids = rawIDs(files.map(\.name))
    return files.filter { ids[$0.name] != nil && ids[$0.name] != $0.id }
  }

  private func rawIDs(_ names: [String]) -> [String: String] {
    // One name per line, so a name with a line break is asked about by itself.
    let plain = names.filter { !$0.contains("\n") && !$0.contains("\r") && !$0.hasPrefix("\"") }
    var found = [String: String]()
    if !plain.isEmpty, let list = write(plain.map { $0 + "\n" }) {
      defer { try? FileManager.default.removeItem(at: list) }
      let ids = git(["hash-object", "--no-filters", "--stdin-paths"], list, nil).stdout.split(separator: "\n")
      if ids.count == plain.count { for (name, id) in zip(plain, ids) { found[name] = String(id) } }
    }
    for name in names where found[name] == nil {
      let result = git(["hash-object", "--no-filters", "--", name], nil, nil)
      if result.ok { found[name] = result.stdout.trimmingCharacters(in: .newlines) }
    }
    return found
  }

  /// Where case doesn't count, two names in a tree can be one file. Don't delete it under one
  /// name when the saved work has it under the other.
  private func keptSpellings(_ changes: [Change]) -> Set<String> {
    let gone = changes.filter { $0.new == "000000" }
    guard !gone.isEmpty, Git.volumeIgnoresCase(path) else { return [] }
    let tree = Shell.runBytes(["git", "-C", main, "ls-tree", "-r", "-z", "--name-only", work], timeout: 60, env: Shell.gitEnvironment())
    guard tree.result.ok else { return Set(gone.map(\.name)) }
    let written = Set(changes.filter { $0.new != "000000" }.map(\.name))
    let staying = Set(tree.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { !written.contains($0) }
      .map { Git.checkoutKey($0, ignoringCase: true) })
    return Set(gone.map(\.name).filter { staying.contains(Git.checkoutKey($0, ignoringCase: true)) })
  }

  /// Never through a link, which could lead out of the checkout.
  private func open(_ folder: String) -> Int32 {
    Darwin.open(folder.isEmpty ? base : base + "/" + folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
  }

  private func info(_ name: String) -> stat? {
    let fd = open((name as NSString).deletingLastPathComponent)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var found = stat()
    return fstatat(fd, (name as NSString).lastPathComponent, &found, AT_SYMLINK_NOFOLLOW) == 0 ? found : nil
  }

  private mutating func clear(_ change: Change) {
    let fd = open(change.folder)
    guard fd >= 0 else { return }  // its folder isn't there either
    defer { close(fd) }
    let leaf = (change.name as NSString).lastPathComponent
    var found = stat()
    guard fstatat(fd, leaf, &found, AT_SYMLINK_NOFOLLOW) == 0 else { return }
    if found.st_mode & S_IFMT == S_IFDIR {
      // Only a submodule's empty folder. Something else in the way is found by `makeRoom`.
      if change.old == "160000" { _ = unlinkat(fd, leaf, AT_REMOVEDIR) }
      return
    }
    if unlinkat(fd, leaf, 0) != 0 {
      if change.new == "000000" { failed.append(change.name) }
      return
    }
    guard change.new == "000000" else { return }
    var folder = change.folder
    while !folder.isEmpty {
      let parent = open((folder as NSString).deletingLastPathComponent)
      guard parent >= 0 else { return }
      defer { close(parent) }
      // Fails, as it should, while anything is left in it.
      guard unlinkat(parent, (folder as NSString).lastPathComponent, AT_REMOVEDIR) == 0 else { return }
      folder = (folder as NSString).deletingLastPathComponent
    }
  }

  private func makeFolder(_ folder: String) -> Bool {
    var fd = open("")
    guard fd >= 0 else { return false }
    defer { close(fd) }
    for part in folder.split(separator: "/").map(String.init) {
      if mkdirat(fd, part, 0o777) != 0 && errno != EEXIST { return false }
      let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { return false }
      close(fd)
      fd = next
    }
    return true
  }

  /// Only an empty folder gives way. Whatever is in it isn't in the saved work.
  private func makeRoom(_ change: Change) -> Bool {
    guard let found = info(change.name) else { return true }
    if change.isSubmodule { return found.st_mode & S_IFMT == S_IFDIR }
    let fd = open(change.folder)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return found.st_mode & S_IFMT == S_IFDIR && removeEmpty((change.name as NSString).lastPathComponent, in: fd)
  }

  /// A folder with nothing but folders in it.
  private func removeEmpty(_ name: String, in parent: Int32) -> Bool {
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

  private func isThere(_ change: Change) -> Bool {
    guard let found = info(change.name) else { return false }
    switch found.st_mode & S_IFMT {
    case S_IFLNK: return change.isLink
    case S_IFREG: return change.new == (found.st_mode & 0o100 != 0 ? "100755" : "100644")
    default: return false
    }
  }

  private func write(_ items: [String]) -> URL? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-restore-\(UUID())")
    return (try? Data(items.joined().utf8).write(to: file)) == nil ? nil : file
  }

  private func checkOut(_ files: [Change]) {
    guard !files.isEmpty else { return }
    let index = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-restore-\(UUID())").path
    defer { try? FileManager.default.removeItem(atPath: index) }
    if git(["read-tree", work], nil, index).ok { checkOut(files, index) }
    // Git couldn't, for one because a filter is missing. The bytes themselves are known.
    for change in files where info(change.name) == nil { writeBlob(change) }
    guard exact else { return }
    // A filter can turn the saved bytes into others than there were.
    let regular = files.filter { !$0.isLink && isThere($0) }
    let ids = rawIDs(regular.map(\.name))
    for change in regular where ids[change.name] != change.id { writeBlob(change, over: true) }
  }

  /// Without `-f`, so Git never replaces what is there. It can give up on all files because of
  /// one, so those that are missing afterwards are tried again in halves.
  private func checkOut(_ files: [Change], _ index: String) {
    guard let list = write(files.map { $0.name + "\0" }) else { return }
    defer { try? FileManager.default.removeItem(at: list) }
    if git(["checkout-index", "-q", "-z", "--stdin"], list, index).ok { return }
    let missing = files.filter { info($0.name) == nil }
    guard files.count > 1, !missing.isEmpty else { return }
    if missing.count == 1 { return checkOut(missing, index) }
    checkOut(Array(missing.prefix(missing.count / 2)), index)
    checkOut(Array(missing.dropFirst(missing.count / 2)), index)
  }

  private func writeBlob(_ change: Change, over: Bool = false) {
    let blob = Shell.runBytes(["git", "cat-file", "blob", change.id], cwd: main, timeout: 120, env: Shell.gitEnvironment())
    let fd = open(change.folder), leaf = (change.name as NSString).lastPathComponent
    guard blob.result.ok, fd >= 0 else { if fd >= 0 { close(fd) }; return }
    defer { close(fd) }
    if change.isLink {
      _ = symlinkat(String(decoding: blob.stdout, as: UTF8.self), fd, leaf)
      return
    }
    let file = openat(fd, leaf, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | (over ? O_TRUNC : O_CREAT | O_EXCL), change.new == "100755" ? 0o777 : 0o666)
    guard file >= 0 else { return }
    defer { close(file) }
    try? FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: blob.stdout)
  }
}
