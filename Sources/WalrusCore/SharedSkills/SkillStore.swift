import CryptoKit
import Foundation

package struct SkillScope: Codable, Equatable, Sendable {
  package var all: Bool
  /// In All Projects mode these are the explicit switch-offs.
  package var projects: Set<UUID>
  package init(all: Bool = false, projects: Set<UUID> = []) {
    self.all = all
    self.projects = projects
  }

  package init(from decoder: Decoder) throws {
    self.init()
    guard let fields = try? decoder.container(keyedBy: CodingKeys.self) else { return }
    let ids = fields.contains(.projects) ? try? fields.decode([String].self, forKey: .projects) : []
    let valid = (ids ?? []).compactMap(UUID.init(uuidString:))
    projects = Set(valid)
    if (try? fields.decode(Bool.self, forKey: .all)) == true {
      if ids?.count == valid.count { all = true }
      else { projects = [] }
    }
  }

  package func enabled(_ id: UUID) -> Bool { all != projects.contains(id) }
  package func visibility(_ project: Project, projects: [Project]) -> String? {
    let root = project.path + "/"
    if enabled(project.id) {
      let children = projects.filter { $0.path.hasPrefix(root) && !enabled($0.id) }
      guard !children.isEmpty else { return nil }
      return "Also visible in " + children.map(\.name).joined(separator: ", ") + ". Agents can read parent folders."
    }
    if let parent = projects.first(where: { root.hasPrefix($0.path + "/") && enabled($0.id) }) {
      return "Also visible here from \(parent.name). Agents can read parent folders."
    }
    return nil
  }

  package mutating func set(_ id: UUID, _ enabled: Bool) {
    if enabled != all { projects.insert(id) } else { projects.remove(id) }
  }
}

package struct SkillRow: Sendable, Identifiable {
  package var id: String { url.path }
  package let name: String
  package let url: URL
  package let summary: String
  package let source: String?
  package let hash: String?
  package let scope: SkillScope?
  package var issues: [SkillIssue] = []

  package init(_ name: String, url: URL, summary: String = "", source: String? = nil,
    hash: String? = nil, scope: SkillScope? = nil)
  {
    self.name = name
    self.url = url
    self.summary = summary
    self.source = source
    self.hash = hash
    self.scope = scope
  }
}

package struct SkillIssue: Sendable, Identifiable {
  package var id: String { path + message }
  package let path: String
  package let message: String
  package let edit: String?
  package let output: Bool
  package init(_ path: String, _ message: String, edit: String? = nil, output: Bool = false) {
    self.output = output
    self.path = path
    self.message = message
    self.edit = edit
  }
}

/// Keep As Original or Discard, with what the user was looking at. The hashes make it safe to
/// carry out later: anything that changed since is refused, as it is right away.
struct SkillChoice: Codable, Equatable {
  let name, path, edit: String
  let output, keep: Bool
  let original: String?
}

/// Preserve entries this version cannot understand. In particular a malformed
/// selection must never look like an explicit switch-off.
struct SkillState {
  typealias Object = [String: Any]
  var scopes = [String: SkillScope]()
  var copies = [SkillCopy]()
  var outputs = [String: [String]]()
  private var extra = Object()
  private var unknownScopes = Object()
  private var unknownCopies = [Any]()
  /// Entries of the saved list from a newer build, or damaged. They are written back as they are.
  private var unknownSaved = [Any]()
  /// The list itself makes no sense, so nothing can be recorded in it.
  var savedUnreadable: Bool { extra["saved"] != nil }
  private var scopeFields = [String: Object]()
  private var copyFields = [String: Object]()
  var saved = [SavedSkill]()
  var layouts = [String: SkillLayout]()
  var removed = [String: SkillStamp]()
  /// Which project's skills a folder gets when more than one could claim it. The host starts
  /// chats knowing only the chat's own project, so refresh writes the answer here.
  var owners = [String: UUID]()
  /// Keep and Discard choices that still wait for their checkout, in case the app quits first.
  var choices = [SkillChoice]()

  func unreadable(_ name: String) -> Bool { unknownScopes[name] != nil }
  /// With a name, a record that says it is about another skill doesn't count.
  func uncertain(_ path: String, name: String? = nil) -> Bool {
    unknownCopies.contains { raw in
      if let name, let other = (raw as? Object)?["name"] as? String, other != name { return false }
      guard let value = (raw as? Object)?["path"] as? String else { return true }
      return SkillFolder.absolute(value) == path
    }
  }

  mutating func select(_ name: String, _ choice: SkillScope?) {
    unknownScopes[name] = nil
    scopes[name] = choice
    if choice != nil { removed[name] = nil }
  }

  var partial: Bool { !unknownScopes.isEmpty || !unknownCopies.isEmpty }

  init() {}
  init(_ data: Data) throws {
    let error = SkillProblem("Couldn’t read the saved skill settings.")
    guard var values = try JSONSerialization.jsonObject(with: data) as? Object,
      let rawScopes = (values.removeValue(forKey: "scopes") ?? Object()) as? Object,
      let rawCopies = (values.removeValue(forKey: "copies") ?? [Any]()) as? [Any] else { throw error }
    if let saved = values.removeValue(forKey: "outputs") {
      guard let saved = saved as? [String: [String]] else { throw error }
      outputs = saved
    }
    func read<T: Decodable>(_ key: String, _ fallback: T) -> T {
      guard let raw = values[key], JSONSerialization.isValidJSONObject(raw), let bytes = try? JSONSerialization.data(withJSONObject: raw),
        let result = try? JSONDecoder().decode(T.self, from: bytes) else { return fallback }
      values[key] = nil
      return result
    }
    if let list = values["saved"] as? [Any] {
      values["saved"] = nil
      for raw in list {
        if JSONSerialization.isValidJSONObject(raw), let bytes = try? JSONSerialization.data(withJSONObject: raw),
          let entry = try? JSONDecoder().decode(SavedSkill.self, from: bytes) { saved.append(entry) }
        else { unknownSaved.append(raw) }
      }
    }
    layouts = read("layouts", layouts)
    removed = read("removed", removed)
    owners = read("owners", owners)
    choices = read("choices", choices)
    extra = values
    struct Scope: Decodable { var all: Bool?; var projects: Set<UUID>? }
    for (name, raw) in rawScopes {
      if let object = raw as? Object, !object.isEmpty,
        object["all"] != nil || object["projects"] != nil,
        !(object["all"] is NSNull), !(object["projects"] is NSNull),
        let data = try? JSONSerialization.data(withJSONObject: object),
        let scope = try? JSONDecoder().decode(Scope.self, from: data) {
        scopeFields[name] = object.filter { !["all", "projects"].contains($0.key) }
        scopes[name] = SkillScope(all: scope.all ?? false, projects: scope.projects ?? [])
      } else {
        unknownScopes[name] = raw
      }
    }
    for raw in rawCopies {
      if let object = raw as? Object,
        let data = try? JSONSerialization.data(withJSONObject: object),
        let copy = try? JSONDecoder().decode(SkillCopy.self, from: data),
        SkillImport.valid(copy.name), copy.path.hasPrefix("/"),
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(copy)) as? Object {
        copies.append(copy)
        copyFields[copy.key] = object.filter { encoded[$0.key] == nil && !($0.value is NSNull) }
      } else {
        unknownCopies.append(raw)
      }
    }
  }

  func encoded() throws -> Data {
    var values = extra
    let encoder = JSONEncoder()
    var all = try JSONSerialization.jsonObject(with: encoder.encode(scopes)) as? Object ?? [:]
    for (name, fields) in scopeFields {
      if let object = all[name] as? Object { all[name] = fields.merging(object) { _, new in new } }
    }
    for (key, value) in unknownScopes { all[key] = value }
    values["scopes"] = all
    var records = try JSONSerialization.jsonObject(with: encoder.encode(copies)) as? [Object] ?? []
    for (index, copy) in copies.enumerated() {
      if let fields = copyFields[copy.key] { records[index].merge(fields) { old, _ in old } }
    }
    values["copies"] = (records as [Any]) + unknownCopies
    if values["layouts"] == nil { values["layouts"] = try JSONSerialization.jsonObject(with: encoder.encode(layouts)) }
    if values["saved"] == nil {
      values["saved"] = (try JSONSerialization.jsonObject(with: encoder.encode(saved)) as? [Any] ?? []) + unknownSaved
    }
    if values["removed"] == nil { values["removed"] = try JSONSerialization.jsonObject(with: encoder.encode(removed)) }
    values["owners"] = owners.mapValues(\.uuidString)
    if values["choices"] == nil, !choices.isEmpty {
      values["choices"] = try JSONSerialization.jsonObject(with: encoder.encode(choices))
    }
    values["outputs"] = outputs
    return try JSONSerialization.data(withJSONObject: values)
  }
}

/// Protected by the settings file lock. Always compare the bytes from disk,
/// including after an update by the other process.
private final class SkillCache: @unchecked Sendable {
  var last: (Data, SkillState)?
}

package struct SkillStore: Sendable {
  private let cache = SkillCache()
  package let directory: URL
  package var library: URL { directory.appendingPathComponent("skills") }
  var stateURL: URL { directory.appendingPathComponent("project-skills.json") }

  package init(directory: URL) {
    self.directory = URL(fileURLWithPath: Git.canonicalPath(directory.path), isDirectory: true)
  }

  /// Only hold the settings lock for short read/merge/write operations. Concurrent
  /// launches and the window can prepare different worktrees independently.
  func withLock<T>(_ name: String, wait: TimeInterval = 1.8, _ body: () throws -> T) throws -> T {
    let lock = try openLock(name, wait: wait)
    defer { close(lock) }
    return try body()
  }

  private static let busy = "Skills are busy. Walrus will try again on the next refresh."

  func openLock(_ name: String, wait: TimeInterval = 1.8) throws -> Int32 {
    let root = try SkillFolder(directory.path)
    // Darwin can return ENOENT when two processes first create the same lock.
    var lock: Int32 = -1
    for _ in 0..<8 {
      lock = openat(root.fd, name, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
      if lock >= 0 || errno != ENOENT { break }
      usleep(1000)
    }
    guard lock >= 0 else { throw skillIO("Skills") }
    let until = ProcessInfo.processInfo.systemUptime + wait
    while flock(lock, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < until else {
        close(lock)
        throw SkillProblem(Self.busy)
      }
      usleep(10000)
    }
    return lock
  }

  func locked<T>(_ body: (inout SkillState) throws -> T) throws -> T {
    try withLock("project-skills.lock") {
      let root = try SkillFolder(directory.path)
      let name = stateURL.lastPathComponent
      var state = SkillState()
      if let original = try root.info(name) {
        do {
          let bytes = try root.read(name)
          if let (saved, previous) = cache.last, saved == bytes { state = previous }
          else {
            state = try SkillState(bytes)
            cache.last = (bytes, state)
          }
          // Every time, because a disk that was away can be back.
          if state.lacksDisks { state.identifyDisks() }
        } catch {
          guard original.st_mode & S_IFMT == S_IFREG,
            try root.info(name)?.st_ino == original.st_ino else { throw error }
          let backup = "unreadable-skills-\(UUID()).json"
          guard renameatx_np(root.fd, name, root.fd, backup, UInt32(RENAME_EXCL)) == 0 else { throw error }
          throw SkillProblem("Walrus saved the unreadable settings as \(backup). Your skill copies are still in place.")
        }
      }
      return try body(&state)
    }
  }

  func save(_ state: SkillState) throws {
    let data = try state.encoded()
    guard data.count <= SkillFiles.maxSize else { throw SkillProblem("The skill records are too large to save.") }
    try data.write(to: stateURL, options: .atomic)
    cache.last = (data, state)
  }

  package func prepare() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let root = try SkillFolder(directory.path)
    _ = try SkillFolder("skills", in: root.fd, create: true)
    _ = try SkillFolder("skill-notices", in: root.fd, create: true)
    _ = try SkillFolder("previous-skills", in: root.fd, create: true)
  }

  /// Even a broken or unreadable original has a directory identity. Scope
  /// edits do not require parsing its instructions, and a stale removal or
  /// replacement still refuses a different original.
  func fingerprint(_ name: String) throws -> String? {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
      throw SkillProblem("Check the library folder name.")
    }
    let folder = try SkillFolder(library.path)
    guard let info = try folder.info(name) else { return nil }
    if let files = try? SkillFiles.scan(SkillFolder(name, in: folder.fd), importing: true) { return files.hash }
    return "unreadable-\(info.st_dev)-\(info.st_ino)-\(info.st_ctimespec.tv_sec)-\(info.st_ctimespec.tv_nsec)"
  }

  package func add(_ item: SkillImport, to project: UUID, replacing hash: String? = nil) throws {
    try prepare()
    try withLock("skills-library.lock") {
      try publish(item, replacing: hash)
      try locked { state in
        var scope = state.scopes[item.name] ?? SkillScope()
        scope.set(project, true)
        state.select(item.name, scope)
        try save(state)
      }
    }
  }

  private func publish(_ item: SkillImport, replacing hash: String?) throws {
    let name = item.name
    guard !item.incomplete, SkillImport.valid(name) else { throw SkillProblem("Enter a name and description.") }
    let base = try SkillFolder(directory.path)
    let library = try SkillFolder("skills", in: base.fd)
    let backups = try SkillFolder("previous-skills", in: base.fd, create: true)
    guard try fingerprint(name) == hash else { throw SkillProblem("The original changed. Review it before replacing.") }
    let temp = name + "-" + UUID().uuidString
    do {
      try item.contents.stage(in: backups, as: temp)
      guard try fingerprint(name) == hash,
        renameatx_np(backups.fd, temp, library.fd, name, UInt32(hash == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
      else { throw SkillProblem("The original changed. Review it before replacing.") }
    } catch {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent("previous-skills/" + temp))
      throw error
    }
  }

  package func choose(_ row: SkillRow, scope: SkillScope?) throws {
    try withLock("skills-library.lock") {
      guard row.source == nil, try fingerprint(row.name) == row.hash else {
        throw SkillProblem("The skill changed. Review it again.")
      }
      // Keep a short-lived manifest until removal has reconciled even if
      // all previous receipts were lost and a script left extra files.
      var removal: SkillStamp?
      if scope == nil, let hash = row.hash, let folder = try? SkillFolder(library.path),
        let info = try folder.info(row.name) {
        let files = try? SkillFiles.scan(SkillFolder(row.name, in: folder.fd), importing: true)
        if let files, files.hash != hash { throw SkillProblem("The original changed. Review it again.") }
        removal = SkillStamp(info, hash: hash, files: files?.manifest)
      }
      try locked { state in
        guard state.scopes[row.name] == row.scope || state.unreadable(row.name) else { throw SkillProblem("The selection changed. Review it again.") }
        if scope == nil, row.hash != nil {
          let base = try SkillFolder(directory.path)
          let library = try SkillFolder("skills", in: base.fd)
          let backups = try SkillFolder("previous-skills", in: base.fd, create: true)
          let dest = String(row.name.prefix(48)) + "-" + UUID().uuidString
          guard renameatx_np(library.fd, row.name, backups.fd, dest, UInt32(RENAME_EXCL)) == 0
          else { throw skillIO(row.name) }
        }
        state.select(row.name, scope)
        if scope == nil { state.removed[row.name] = removal }
        try save(state)
      }
    }
  }

  package func resolve(_ issue: SkillIssue, row: SkillRow, keep: Bool) throws {
    guard let edit = issue.edit else { throw SkillProblem("The copy changed. Review it again.") }
    let choice = SkillChoice(name: row.name, path: issue.path, edit: edit, output: issue.output, keep: keep, original: row.hash)
    try locked { state in
      guard !state.choices.contains(choice) else { return }
      state.choices.append(choice)
      try save(state)
    }
    do { try carryOut(choice) } catch {
      forget(choice)
      throw error
    }
  }

  /// Choices the last run quit on, before its checkout was free. Call before anything else can
  /// make one. Returns why one couldn't be carried out. One whose checkout is busy again stays.
  package func finishChoices() -> String? {
    guard let waiting = try? currentState().choices else { return nil }
    var problem: String?
    for choice in waiting {
      do { try carryOut(choice) } catch {
        guard (error as? SkillProblem)?.errorDescription != Self.busy else { continue }
        forget(choice)
        problem = "\(choice.name): " + error.localizedDescription
      }
    }
    return problem
  }

  private func forget(_ choice: SkillChoice) {
    try? locked { state in
      state.choices.removeAll { $0 == choice }
      try save(state)
    }
  }

  private func carryOut(_ choice: SkillChoice) throws {
    let name = choice.name, keep = choice.keep, expected = choice.edit
    // The window's own scan can hold this lock. Nothing retries a choice the user just made.
    try checkoutLock(choice.path, wait: 10) {
      let changed = SkillProblem("The copy changed. Review it again.")
      if choice.output {
        guard let saved = try locked({ $0.saved.first { $0.location == choice.path && $0.edited && $0.name == name } })
        else { throw changed }
        let files = try SkillFiles.edited(saved.folder(), placed: nil)
        guard files.hash == expected else { throw changed }
        try withLock("skills-library.lock") {
          guard try fingerprint(name) == choice.original else { throw changed }
          var output: SavedSkill?
          if keep {
            try publish(SkillImport(files, folder: name), replacing: choice.original)
            // Keep the script output available when promoting a saved edit.
            var info = stat()
            let folder = try saved.folder()
            guard fstat(folder.fd, &info) == 0 else { throw changed }
            let remaining = SavedSkill(name: saved.name, project: saved.project, checkout: saved.checkout,
              location: saved.location, edited: false, stamp: SkillStamp(info, hash: files.hash, files: files.manifest),
              removal: saved.removal, left: saved.left)
            if try !remaining.restored(to: nil) { output = remaining }
          }
          try locked { state in
            if keep && choice.original == nil { state.select(name, SkillScope()) }
            state.saved.removeAll { $0 == saved }
            if let output { state.saved.append(output) }
            state.choices.removeAll { $0 == choice }
            try save(state)
          }
        }
        return
      }
      let receipt = try locked { $0.copies.first { $0.path == choice.path && $0.name == name } }
      guard let old = receipt?.copy else { throw changed }
      let checkout = try SkillCheckout(choice.path)
      let folder = try checkout.parent(".agents", create: false)
      guard try checkout.git?.tracked(name, shared: checkout.shared()) != true,
        let info = try folder?.info(name), old.owns(info), let folder else { throw changed }
      let directory = try SkillFolder(name, in: folder.fd)
      let placed = try SkillFiles.placed(in: directory, stamp: old)
      guard placed.hash == expected else { throw changed }
      let files = try keep ? SkillFiles.edited(directory, placed: old.files) : placed
      try withLock("skills-library.lock") {
        guard try fingerprint(name) == choice.original else { throw changed }
        if keep { try publish(SkillImport(files, folder: name), replacing: choice.original) }
        try locked { state in
          guard let i = state.copies.firstIndex(where: { $0 == receipt }) else { throw changed }
          state.copies[i].copy = SkillStamp(info, hash: files.hash, files: files.manifest)
          state.choices.removeAll { $0 == choice }
          try save(state)
        }
      }
    }
  }

  func checkoutKey(_ path: String) -> String {
    "skills-" + SHA256.hash(data: Data(path.utf8)).prefix(2).map { String(format: "%02x", $0) }.joined() + ".lock"
  }

  func checkoutLock<T>(_ path: String, wait: TimeInterval = 1.8, _ body: () throws -> T) throws -> T {
    try withLock(checkoutKey(path), wait: wait, body)
  }

  /// Only live skills and links. Setup also skips private generation folders.
  package func verifiedPaths(in path: String) -> [String] {
    ((try? checkedPaths(in: path)) ?? []).filter { !$0.hasPrefix(".agents/.walrus-") }
  }

  /// For worktree cleanup only. Exact checkout-relative files and links whose
  /// contents still match. Never exempt a directory or a script's output.
  package func verifiedPlacedFiles(in path: String) -> [String] {
    (try? checkedPaths(in: path, filesOnly: true)) ?? []
  }

  package func checkedPaths(in path: String, filesOnly: Bool = false) throws -> [String] {
    let path = Git.canonicalPath(path)
    guard try hasState() else { return [] }
    return try checkoutLock(path) { try placedPaths(in: path, filesOnly: filesOnly) }
  }

  /// False when no skill was ever set up. Settings that were moved aside aren't the same.
  private func hasState() throws -> Bool {
    if access(directory.path, F_OK) != 0 {
      if errno == ENOENT { return false }
      throw skillIO("Skills")
    }
    let root = try SkillFolder(directory.path)
    if try root.info(stateURL.lastPathComponent) != nil { return true }
    if try root.names().contains(where: { $0.hasPrefix("unreadable-skills-") }) {
      throw SkillProblem("Some skill settings could not be read.")
    }
    return false
  }

  func currentState() throws -> SkillState { try hasState() ? locked { $0 } : SkillState() }

  /// The caller holds the checkout lock.
  func placedPaths(in path: String, filesOnly: Bool) throws -> [String] {
    let (copies, layout) = try locked { state in
      guard !state.uncertain(path) else { throw SkillProblem("Some skill settings could not be read.") }
      return (state.copies.filter { $0.path == path }, state.layouts[path])
    }
    guard !copies.isEmpty || layout != nil else { return [] }
    let checkout = try SkillCheckout(path)
    var links = try layout?.verified(in: checkout) ?? []
    if !filesOnly, let id = layout?.history {
      let dir = ".agents/.walrus-" + id.uuidString
      if let (parent, leaf) = try? checkout.root.parent(of: dir), let info = try parent.info(leaf),
        layout?.folders[dir]?.owns(info) == true { links.append(dir) }
    }
    return try links + copies.flatMap { try checkout.verified($0, filesOnly: filesOnly) }
  }
}
