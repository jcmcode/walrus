import CryptoKit
import Foundation

/// What only this checkout has in the skill folders Walrus hides from Git. Recovery
/// branches can't see it, so every removal asks here first (`Git.removeWorktreeSaving`).
struct SkillLeftover {
  let name: String
  let project: UUID
  let checkout: String
  /// An edited copy is kept whole, output included. Otherwise only what a script added.
  let edited: Bool
  let source: SkillFolder
  /// `source` relative to the worktree, ending in a slash.
  let prefix: String
  let paths: [String]
  var files: [String] { paths.map { prefix + $0 } }
}

/// Holds the checkout's skill lock from the check until the folder is gone, so neither the
/// app nor the session host can change a copy in between. Lock order: removal, Git
/// operation, skill checkout, then the short settings lock. Nothing that holds a skill
/// lock waits for the first two.
final class SkillRemoval {
  private let store: SkillStore
  private let path: String
  private let common: String
  private let root: SkillFolder
  private var locks = [Int32]()
  private let hidden: Set<String>
  private var made = [(leftover: SkillLeftover, record: SavedSkill, digest: String)]()
  /// Unchanged copies and links, which can be placed again.
  private(set) var placed = Set<String>()
  private(set) var leftovers = [SkillLeftover]()
  /// Walrus's folders and links that this branch's own rules show to Git. They stay off the
  /// recovery branch: unchanged ones can be placed again, and the rest are in `leftovers`.
  private(set) var shown = [String]()
  private var tracked = Set<String>(), visible = Set<String>()
  private var inspected = Set<String>()
  private var removal: UUID?

  init(_ path: String, common: String, store: SkillStore) throws {
    let path = Git.canonicalPath(path)
    self.path = path
    self.common = common
    self.store = store
    guard !Git.path(store.directory.path, isInside: path) else {
      throw SkillProblem("Move Walrus’s state folder outside \(path) before removing this worktree.")
    }
    root = try SkillFolder(path)
    hidden = try Self.hiddenPaths(common)
    do { try prepare() } catch { release(); throw error }
  }

  deinit { release() }

  func release() {
    locks.forEach { close($0) }
    locks = []
  }

  private func prepare() throws {
    var state = SkillState(), unreadable = false
    var bases: Set<String> = [path]
    func load() {
      do {
        state = try store.currentState()
        unreadable = false
      } catch { (state, unreadable) = (SkillState(), true) }
    }
    /// A project can be a folder inside the worktree. Its receipts have their own lock.
    func recorded() -> Set<String> {
      Set((state.copies.map(\.path) + state.layouts.keys).filter { $0 == path || $0.hasPrefix(path + "/") })
    }
    if access(store.directory.path, F_OK) == 0 {
      load()
      bases.formUnion(recorded())
      for key in Set(bases.map(store.checkoutKey)).sorted() {
        // A refresh can hold it for a few seconds. Unlike a launch, a removal can wait.
        locks.append(try store.openLock(key, wait: 15))
      }
      load()
      guard recorded().isSubset(of: bases) else { throw SkillProblem("Skills changed. Try again.") }
    } else if errno != ENOENT { throw skillIO("Skills") }

    // What Git has or would add goes to the recovery branch, except for Walrus's own copies.
    let listing = Git.g(path, ["ls-files", "-z", "-t", "--cached", "--others", "--exclude-standard", "--with-tree=HEAD",
      "--", ":(top,icase,glob)**/.agents/**", ":(top,icase,glob)**/.claude/skills/**"])
    guard listing.ok, listing.stderr.isEmpty, !listing.stdout.contains("\u{fffd}") else { throw SkillProblem("Couldn’t check tracked skills.") }
    for entry in listing.stdout.split(separator: "\0") {
      if entry.hasPrefix("? ") { visible.insert(String(entry.dropFirst(2))) } else { tracked.insert(String(entry.dropFirst(2))) }
    }
    shown = try store.managed(Array(visible), tracked: Array(tracked), in: path)
    let roots = shown.map { $0 + "/" }
    visible = visible.filter { file in !roots.contains { (file + "/").hasPrefix($0) } }

    var candidates = [String: Set<String>](), histories = [String: Set<String>]()
    for base in bases {
      let prefix = base == path ? "" : String(base.dropFirst(path.count + 1)) + "/"
      for copy in state.copies where copy.path == base { candidates[prefix, default: []].insert(copy.name) }
      if let id = state.layouts[base]?.history { histories[prefix, default: []].insert(".walrus-" + id.uuidString) }
    }
    for line in hidden.union(shown) {
      let leaf = (line as NSString).lastPathComponent
      for folder in [".agents/skills/", ".claude/skills/"] where line.hasSuffix(folder + leaf) {
        candidates[String(line.dropLast((folder + leaf).count)), default: []].insert(leaf)
      }
      if leaf.hasPrefix(".walrus-"), line.hasSuffix(".agents/" + leaf) {
        histories[String(line.dropLast((".agents/" + leaf).count)), default: []].insert(leaf)
      }
    }
    for prefix in Set(candidates.keys).union(histories.keys).sorted() {
      try inspect(prefix, names: candidates[prefix] ?? [], histories: histories[prefix] ?? [], state: state, unreadable: unreadable)
      let base = prefix.isEmpty ? path : path + "/" + prefix.dropLast()
      placed.formUnion(((try? store.placedPaths(in: base, filesOnly: true)) ?? []).map { prefix + $0 })
    }
    placed.subtract(leftovers.flatMap(\.files))
    // Leaving a folder off the recovery branch is only safe once it was looked at here.
    if let missed = shown.first(where: { !inspected.contains($0) }) {
      throw SkillProblem("Couldn’t tell whether \(missed) has changes.")
    }
  }

  /// The paths Walrus's block in info/exclude hides, in every checkout of the repository. A
  /// personal skill or a copy whose receipt was lost can be behind them too.
  private static func hiddenPaths(_ common: String) throws -> Set<String> {
    // Walrus never writes through a link here (`SkillGit.exclude`), so one hides nothing of ours.
    let metadata = try SkillFolder(common)
    guard let kind = try metadata.info("info")?.st_mode, kind & S_IFMT == S_IFDIR else { return [] }
    let info = try SkillFolder("info", in: metadata.fd)
    guard let file = try info.info("exclude")?.st_mode, file & S_IFMT == S_IFREG else { return [] }
    var lines = Set<String>(), inside = false
    for line in String(decoding: try info.read("exclude", limit: 4 * 1024 * 1024), as: UTF8.self).components(separatedBy: "\n") {
      if line.hasPrefix("# >>> Walrus project skills") { inside = true }
      else if line == "# <<< Walrus project skills" { inside = false }
      else if inside, line.hasPrefix("/") { lines.insert(String(line.dropFirst())) }
    }
    return lines
  }

  /// Call after Git has saved the checkout. A rule added since the check could have hidden
  /// a folder from both.
  func confirm() throws {
    // Other worktrees add rules of their own meanwhile. Only a path that exists here matters.
    let added = try Self.hiddenPaths(common).subtracting(hidden)
    guard !added.contains(where: { Git.entryExists(path + "/" + $0) }) else { throw SkillProblem("Skills changed. Try again.") }
  }

  /// Nil when nothing is there, or when a link leads out of a path Walrus could have hidden.
  private func folder(_ relative: String) throws -> SkillFolder? {
    var current = root
    for part in relative.split(separator: "/") {
      guard let info = try current.info(String(part)), info.st_mode & S_IFMT == S_IFDIR else { return nil }
      current = try SkillFolder(String(part), in: current.fd)
    }
    return current
  }

  private func inspect(_ prefix: String, names: Set<String>, histories: Set<String>, state: SkillState, unreadable: Bool) throws {
    let base = prefix.isEmpty ? path : path + "/" + prefix.dropLast()
    let agents = try folder(prefix + ".agents/skills"), claude = try folder(prefix + ".claude/skills")
    let old = try histories.sorted().compactMap { name in try folder(prefix + ".agents/" + name).map { (name, $0) } }
    let present = try names.sorted().filter { try agents?.info($0) != nil || claude?.info($0) != nil }
    guard !present.isEmpty || !old.isEmpty else { return }
    guard !unreadable, !present.contains(where: { state.uncertain(base, name: $0) }), old.isEmpty || !state.uncertain(base) else {
      let shown = present.first.map { (name: String) in ".agents/skills/" + name } ?? ".agents/" + (old.first?.0 ?? "")
      throw SkillProblem("Walrus can’t read its skill records, so it can’t tell whether \(prefix + shown) has changes. Choose projects for the skill again, or move the folder.")
    }
    let receipts = state.copies.filter { $0.path == base }
    /// Without a receipt here, use the project this repository's skills belong to. An unknown
    /// one makes the Skills row show an edited copy in every project.
    let owner = receipts.first?.project ?? state.layouts[base]?.project
      ?? state.copies.first { $0.common == common }?.project ?? UUID()

    func keep(_ name: String, _ folder: SkillFolder, _ prefix: String, _ paths: [String], edited: Bool) {
      let paths = paths.filter { !tracked.contains(prefix + $0) && !visible.contains(prefix + $0) }
      guard !paths.isEmpty else { return }
      leftovers.append(SkillLeftover(name: name, project: receipts.first { $0.name == name }?.project ?? owner,
        checkout: base, edited: edited, source: folder, prefix: prefix, paths: paths))
    }
    /// The manifest of the copy Walrus put here, by identity first and then by content.
    func manifest(_ folder: SkillFolder, _ info: stat, _ stamps: [SkillStamp]) -> [String: String]? {
      for stamp in stamps.filter({ $0.owns(info) }) + stamps {
        guard stamp.files != nil || !stamp.hash.isEmpty else { continue }
        if stamp.owns(info), let files = stamp.files { return files }
        if let files = try? SkillFiles.placed(in: folder, stamp: stamp), files.hash == stamp.hash { return files.manifest }
      }
      return nil
    }

    for name in present {
      let receipt = receipts.first { $0.name == name }
      let target = SkillGit.targets(name)
      if let agents, let info = try agents.info(name) {
        inspected.insert(prefix + target[0])
        let owned = prefix + target[0]
        if info.st_mode & S_IFMT != S_IFDIR {
          keep(name, agents, prefix + ".agents/skills/", [name], edited: true)
        } else {
          let live = try SkillFolder(name, in: agents.fd)
          if tracked.contains(where: { $0.hasPrefix(owned + "/") }) {
            // Git saves the skill itself. Our rule still hides files added beside it.
            keep(name, live, owned + "/", try SkillFiles.leftovers(live, placed: [:]).all, edited: false)
          } else {
            // The user's own can hold the same files. Nothing would be saved or reported if it
            // passed for a copy that can be placed again, so this takes proof.
            let record = receipt?.owns(info) == true ? receipt
              : try folder(prefix).flatMap { root in state.copies.first { $0.moved(info, name: name, to: root) == .same } }
            let known = record.flatMap { manifest(live, info, [$0.copy, $0.pending].compactMap { $0 }) }
            let found = try SkillFiles.leftovers(live, placed: known ?? [:])
            let edited = known == nil || found.changed
            keep(name, live, owned + "/", edited ? found.all : found.extra, edited: edited)
          }
        }
      }
      if let claude, let info = try claude.info(name) {
        inspected.insert(prefix + target[1])
        // Also a link to one of the main checkout's personal skills.
        if state.copies.contains(where: { $0.link?.owns(info) == true })
          || state.layouts.values.contains(where: { $0.links.values.contains { $0.owns(info) } }) { continue }
        if info.st_mode & S_IFMT == S_IFDIR {
          let personal = try SkillFolder(name, in: claude.fd)
          keep(name, personal, prefix + target[1] + "/", try SkillFiles.leftovers(personal, placed: [:]).all, edited: true)
        } else if try claude.link(name) != "../../" + target[0] {
          keep(name, claude, prefix + ".claude/skills/", [name], edited: true)
        }
      }
    }

    // Replaced copies stay in the checkout for scripts that were still running in them.
    for (history, folder) in old {
      inspected.insert(prefix + ".agents/" + history)
      for leaf in try folder.names() {
        guard let info = try folder.info(leaf) else { throw SkillProblem("Skills changed. Try again.") }
        let place = prefix + ".agents/" + history + "/"
        if info.st_mode & S_IFMT == S_IFLNK, leaf.hasPrefix("walrus-link-") { continue }
        let id = leaf.hasPrefix("walrus-skill-") ? UUID(uuidString: String(leaf.dropFirst("walrus-skill-".count))) : nil
        guard let id, info.st_mode & S_IFMT == S_IFDIR else {
          keep("skill", folder, place, [leaf], edited: true)
          continue
        }
        let copy = try SkillFolder(leaf, in: folder.fd)
        guard let receipt = state.copies.first(where: { $0.staging == id || $0.retired?.contains { $0.id == id } == true }) else {
          let name = (try? SkillImport(SkillFiles.scan(copy, importing: true), folder: "skill").name) ?? "skill"
          let stamps = state.copies.filter { $0.name == name }.compactMap(\.copy)
          let known = manifest(copy, info, stamps)
          let found = try SkillFiles.leftovers(copy, placed: known ?? [:])
          keep(name, copy, place + leaf + "/", known == nil ? found.all : found.extra, edited: known == nil)
          continue
        }
        var stamps = [receipt.copy, receipt.pending].compactMap { $0 }.filter { $0.owns(info) }
        if let retired = receipt.retired?.first(where: { $0.id == id }) { stamps.insert(retired.stamp, at: 0) }
        // Interrupted before publication: only library files and links to the live output.
        if stamps.isEmpty, receipt.pending == nil, receipt.removing != true { continue }
        let live = try agents.flatMap { parent in
          try parent.info(receipt.name).flatMap { $0.st_mode & S_IFMT == S_IFDIR ? try SkillFolder(receipt.name, in: parent.fd) : nil }
        }
        let known = manifest(copy, info, stamps)
        let found = try SkillFiles.leftovers(copy, placed: known ?? [:], live: live)
        keep(receipt.name, copy, place + leaf + "/", found.extra, edited: false)
      }
    }
  }

  /// Copy everything out and record it for the Skills row. The name comes from the contents,
  /// so a retry after a crash finds the earlier copy instead of making another.
  /// `removal` holds the files until this worktree is recreated. With `returning` false
  /// nobody will, and they stay in the Skills row.
  func save(removal: UUID, returning: Bool) throws {
    self.removal = removal
    if access(store.directory.path, F_OK) == 0 {
      // Without anything to save, records that can't be read don't matter.
      do { try hold(returning) } catch { if !leftovers.isEmpty { throw error } }
    }
    guard !leftovers.isEmpty else { return }
    try store.prepare()
    let base = try SkillFolder(store.directory.path)
    let copies = try SkillFolder("skill-copies", in: base.fd, create: true)
    for item in leftovers {
      let digest = try item.source.digest(item.paths)
      var salt = 0, name = ""
      while true {
        let key = SHA256.hash(data: Data("\(item.checkout)\0\(item.name)\0\(item.prefix)\0\(digest)\0\(salt)".utf8))
        let id = Array(key).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        name = "walrus-skill-" + id.uuidString
        guard try copies.info(name) != nil else { break }
        // The user can have changed or emptied an earlier copy. Leave that one alone.
        if let earlier = try? SkillFolder(name, in: copies.fd), let files = try? SkillFiles.allFiles(earlier),
          (try? earlier.digest(files)) == digest { break }
        salt += 1
      }
      let location = store.directory.path + "/skill-copies/" + name
      let fresh = try copies.info(name) == nil
      if fresh {
        let temp = ".saving-" + name
        let stage = store.directory.path + "/skill-copies/" + temp
        if try copies.info(temp) != nil { try FileManager.default.removeItem(atPath: stage) }
        do {
          let target = try SkillFolder(temp, in: copies.fd, create: true)
          for path in item.paths { try item.source.copy(path, to: target) }
          guard try target.digest(SkillFiles.allFiles(target)) == digest else { throw SkillProblem("\(item.name) changed. Try again.") }
          guard renameatx_np(copies.fd, temp, copies.fd, name, UInt32(RENAME_EXCL)) == 0 else { throw skillIO(name) }
        } catch {
          try? FileManager.default.removeItem(atPath: stage)
          throw error
        }
      }
      guard let info = try copies.info(name) else { throw skillIO(name) }
      let record = SavedSkill(name: item.name, project: item.project, checkout: item.checkout, location: location,
        edited: item.edited, stamp: SkillStamp(info, hash: "", files: [:]),
        removal: removal, left: returning ? nil : true)
      if fresh { made.append((item, record, digest)) }
      try store.locked { state in
        guard !state.savedUnreadable else { throw SkillProblem("Walrus can’t read its list of saved skill files, so it couldn’t add these.") }
        state.saved.removeAll { $0.location == location }
        state.saved.append(record)
        try store.save(state)
      }
    }
  }

  /// Files saved here earlier, as when the skill was turned off, follow the same rule. Any
  /// still held for a removal before this one belonged to a worktree that never came back.
  private func hold(_ returning: Bool) throws {
    try store.updateSaved(under: path) { saved in
      if saved.removal != nil || !returning { saved.left = true }
      saved.removal = saved.removal ?? removal
    }
  }

  /// The checkout is back at its path with these files still in it.
  func undo() {
    if let removal { store.settle(path, .restored(removal), locked: true) }
    for (item, record, digest) in made {
      guard let folder = try? self.folder(item.prefix), (try? folder.digest(item.paths)) == digest,
        Git.canonicalPath(path) == path, let live = try? SkillFolder(path), live.same(root) else { continue }
      guard record.remove(ifStill: digest) else { continue }
      try? store.locked { state in
        state.saved.removeAll { $0.location == record.location }
        try store.save(state)
      }
    }
    made = []
  }

  /// A named removal saves the leftovers, so they aren't files the user is about to lose.
  func exempt(bulk: Bool) -> Set<String> { bulk ? placed : placed.union(leftovers.flatMap(\.files)) }

  /// Bulk removal and rollbacks never save anything. They keep the checkout and say why.
  func refuseLeftovers() throws(GitError) {
    let files = leftovers.flatMap(\.files)
    guard let first = files.first else { return }
    let more = files.count > 1 ? " and \(files.count - 1) more" : ""
    throw GitError("Skill files changed or were added: \(first)\(more). Remove this worktree by itself to save them in Skills.")
  }

  var summary: String { Set(leftovers.map(\.name)).sorted().joined(separator: ", ") }
}

extension SkillStore {
  enum Settled {
    /// Recreate Worktree brought it back: its output may return.
    case recreated
    /// The chat was deleted, or something else has the path now.
    case left
    /// This removal was undone.
    case restored(UUID)
  }

  func updateSaved(under path: String, _ change: (inout SavedSkill) -> Void) throws {
    try locked { state in
      var saved = state.saved
      for i in saved.indices where saved[i].checkout == path || saved[i].checkout.hasPrefix(path + "/") { change(&saved[i]) }
      guard saved != state.saved else { return }
      state.saved = saved
      try save(state)
    }
  }

  /// Best effort. If it fails, files stay in the Skills row instead of returning by themselves.
  func settle(_ path: String, _ outcome: Settled, locked: Bool = false) {
    guard access(stateURL.path, F_OK) == 0 else { return }
    let path = Git.canonicalPath(path)
    func apply() throws {
      switch outcome {
      case .recreated: try updateSaved(under: path) { if $0.left != true { $0.removal = nil } }
      case .left:
        try updateSaved(under: path) {
          $0.left = true
          $0.removal = $0.removal ?? UUID()
        }
      case .restored(let id):
        // The files never left, so a copy that still matches them would only turn up later as
        // an older version.
        let same = try self.locked { $0.saved }.filter { $0.removal == id && $0.removeIfLive() }
        try self.locked { state in
          state.saved.removeAll(where: same.contains)
          for i in state.saved.indices where state.saved[i].removal == id && state.saved[i].left != true { state.saved[i].removal = nil }
          try save(state)
        }
      }
    }
    try? locked ? apply() : checkoutLock(path, wait: 10, apply)
  }
}

private extension SavedSkill {
  func removeIfLive() -> Bool {
    guard let saved = try? folder(), let files = try? SkillFiles.allFiles(saved), !files.isEmpty,
      let live = try? SkillFolder(checkout + "/.agents/skills/" + name), let digest = try? live.digest(files) else { return false }
    return remove(ifStill: digest)
  }

  /// The user can open saved files in Finder, so only files that are still the ones compared
  /// go. False when any stay.
  func remove(ifStill digest: String) -> Bool {
    guard (try? folder()) != nil, let files = UnchangedFiles(location), let saved = try? folder(),
      let names = try? SkillFiles.allFiles(saved), (try? saved.digest(names)) == digest else { return false }
    return files.remove()
  }
}

extension SkillFiles {
  /// Finder and Python recreate these. Neither is a result anyone would look for.
  static func disposable(_ path: String) -> Bool {
    path.hasSuffix("/.DS_Store") || path == ".DS_Store" || (path.hasSuffix(".pyc") && ("/" + path).contains("/__pycache__/"))
  }

  static func allFiles(_ folder: SkillFolder) throws -> [String] { try leftovers(folder, placed: [:]).all }

  /// `extra` has files that differ from `placed` or aren't in it. A file that shares its inode
  /// with `live` is skipped, because the live copy has it.
  static func leftovers(_ folder: SkillFolder, placed: [String: String], live: SkillFolder? = nil) throws
    -> (all: [String], extra: [String], changed: Bool)
  {
    var all = [String](), extra = [String](), changed = false
    var seen = Set<String>()
    func visit(_ dir: SkillFolder, _ live: SkillFolder?, _ prefix: String) throws {
      for name in try dir.names() {
        let path = prefix + name
        guard let info = try dir.info(name) else { throw SkillProblem("Files changed at \(path). Try again.") }
        let expected = placed[path]
        if expected != nil { seen.insert(path) }
        if info.st_mode & S_IFMT == S_IFDIR {
          if let expected, expected != "-" { changed = true }
          try visit(SkillFolder(name, in: dir.fd), live.flatMap { try? SkillFolder(name, in: $0.fd) }, path + "/")
          continue
        }
        if expected == nil, disposable(path) { continue }
        all.append(path)
        if let expected {
          // Library files are limited to `maxSize`, so a larger one was changed.
          if info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxSize,
            try Entry(data: dir.read(name), mode: Int(info.st_mode & 0o111)).digest == expected { continue }
          changed = true
        }
        if let same = try? live?.info(name), same.st_dev == info.st_dev, same.st_ino == info.st_ino { continue }
        extra.append(path)
      }
    }
    try visit(folder, live, "")
    if placed.keys.contains(where: { !seen.contains($0) }) { changed = true }
    return (all, extra, changed)
  }
}

extension SkillFolder {
  func same(_ other: SkillFolder) -> Bool {
    var a = stat(), b = stat()
    return fstat(fd, &a) == 0 && fstat(other.fd, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
  }

  func link(_ name: String) throws -> String? {
    guard let info = try info(name), info.st_mode & S_IFMT == S_IFLNK else { return nil }
    var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 1)
    let count = readlinkat(fd, name, &bytes, bytes.count)
    guard count > 0, count < bytes.count else { throw skillIO(name) }
    return String(decoding: bytes.prefix(count), as: UTF8.self)
  }

  private func opened(_ path: String) throws -> Int32 {
    let file = openat(fd, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard file >= 0 else { throw skillIO(path) }
    return file
  }

  /// Script output has no size limit, so read it in pieces.
  func digest(_ paths: [String]) throws -> String {
    var hash = SHA256()
    for path in paths.sorted() {
      let (parent, leaf) = try parent(of: path)
      if let target = try parent.link(leaf) {
        hash.update(data: Data("l\0\(path)\0\(target)\0".utf8))
        continue
      }
      let file = try opened(path)
      defer { close(file) }
      var info = stat()
      guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw SkillProblem("Can’t save the special file at \(path).") }
      hash.update(data: Data("f\0\(path)\0\(info.st_mode & 0o777)\0\(info.st_size)\0".utf8))
      let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
      while let data = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !data.isEmpty { hash.update(data: data) }
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// A clone where the disk allows it, else a full copy with the same attributes.
  func copy(_ path: String, to target: SkillFolder) throws {
    var container = target
    for part in path.split(separator: "/").dropLast() { container = try SkillFolder(String(part), in: container.fd, create: true) }
    let (parent, leaf) = try parent(of: path)
    if let destination = try parent.link(leaf) {
      guard symlinkat(destination, container.fd, leaf) == 0 else { throw skillIO(path) }
      return
    }
    let file = try opened(path)
    defer { close(file) }
    if fclonefileat(file, container.fd, leaf, 0) == 0 { return }
    guard errno != EEXIST else { throw skillIO(path) }
    let copy = openat(container.fd, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
    guard copy >= 0 else { throw skillIO(path) }
    defer { close(copy) }
    guard fcopyfile(file, copy, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else { throw skillIO(path) }
  }
}
