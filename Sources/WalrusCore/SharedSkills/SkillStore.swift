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
    projects = Set((ids ?? []).compactMap(UUID.init(uuidString:)))
    if (try? fields.decode(Bool.self, forKey: .all)) == true {
      if let ids, ids.allSatisfy({ UUID(uuidString: $0) != nil }) { all = true }
      else { projects = [] }
    }
  }

  package func enabled(_ id: UUID) -> Bool { all != projects.contains(id) }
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
  var protected = Set<String>()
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
    extra = values
    struct Scope: Decodable { var all: Bool?; var projects: Set<UUID>? }
    for (name, raw) in rawScopes {
      if let object = raw as? Object, !object.isEmpty,
        object.keys.allSatisfy({ $0 == "all" || $0 == "projects" }),
        !object.values.contains(where: { $0 is NSNull }),
        let data = try? JSONSerialization.data(withJSONObject: object),
        let scope = try? JSONDecoder().decode(Scope.self, from: data) {
        scopes[name] = SkillScope(all: scope.all ?? false, projects: scope.projects ?? [])
      } else {
        protected.insert(name)
        unknownScopes[name] = raw
      }
    }
    for raw in rawCopies {
      if let object = raw as? Object,
        let data = try? JSONSerialization.data(withJSONObject: object),
        let copy = try? JSONDecoder().decode(SkillCopy.self, from: data),
        SkillImport.valid(copy.name), copy.path.hasPrefix("/"),
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(copy)) as? Object,
        (encoded as NSDictionary).isEqual(to: object) {
        copies.append(copy)
      } else {
        unknownCopies.append(raw)
        if let name = (raw as? Object)?["name"] as? String { protected.insert(name) }
      }
    }
  }

  func encoded() throws -> Data {
    var values = extra
    let encoder = JSONEncoder()
    var all = try JSONSerialization.jsonObject(with: encoder.encode(scopes)) as? Object ?? [:]
    for (key, value) in unknownScopes { all[key] = value }
    values["scopes"] = all
    values["copies"] = (try JSONSerialization.jsonObject(with: encoder.encode(copies)) as? [Any] ?? []) + unknownCopies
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
  func withLock<T>(_ name: String, _ body: () throws -> T) throws -> T {
    let root = try SkillFolder(directory.path)
    let lock = openat(root.fd, name, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard lock >= 0 else { throw skillIO("Skills") }
    defer { close(lock) }
    let until = ProcessInfo.processInfo.systemUptime + 1.8
    while flock(lock, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < until else {
        throw SkillProblem("Skills are busy. Walrus will try again on the next refresh.")
      }
      usleep(10000)
    }
    return try body()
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
        state.scopes[item.name] = scope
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
      try locked { state in
        guard state.scopes[row.name] == row.scope else { throw SkillProblem("The selection changed. Review it again.") }
        if scope == nil, row.hash != nil {
          let base = try SkillFolder(directory.path)
          let library = try SkillFolder("skills", in: base.fd)
          let backups = try SkillFolder("previous-skills", in: base.fd, create: true)
          let dest = String(row.name.prefix(48)) + "-" + UUID().uuidString
          guard renameatx_np(library.fd, row.name, backups.fd, dest, UInt32(RENAME_EXCL)) == 0
          else { throw skillIO(row.name) }
        }
        state.scopes[row.name] = scope
        try save(state)
      }
    }
  }

  package func resolve(_ issue: SkillIssue, row: SkillRow, keep: Bool) throws {
    try checkoutLock(issue.path) {
      let changed = SkillProblem("The copy changed. Review it again.")
      let receipt = try locked { $0.copies.first { $0.path == issue.path && $0.name == row.name } }
      guard let expected = issue.edit, let old = receipt?.copy else { throw changed }
      let checkout = try SkillCheckout(issue.path)
      let folder = try checkout.parent(".agents", create: false)
      guard try checkout.git?.tracked(row.name, shared: checkout.shared()) != true,
        let info = try folder?.info(row.name), old.owns(info), let folder else { throw changed }
      let files = try SkillFiles.placed(in: SkillFolder(row.name, in: folder.fd), stamp: old)
      guard files.hash == expected else { throw changed }
      try withLock("skills-library.lock") {
        guard try fingerprint(row.name) == row.hash else { throw changed }
        if keep { try publish(SkillImport(files, folder: row.name), replacing: row.hash) }
        try locked { state in
          guard let i = state.copies.firstIndex(where: { $0 == receipt }) else { throw changed }
          state.copies[i].copy = SkillStamp(info, hash: expected, files: files.manifest)
          try save(state)
        }
      }
    }
  }

  func checkoutLock<T>(_ path: String, _ body: () throws -> T) throws -> T {
    let key = SHA256.hash(data: Data(path.utf8)).prefix(2).map { String(format: "%02x", $0) }.joined()
    return try withLock("skills-\(key).lock", body)
  }

  /// Cleanup must keep uncertain files. Setup must skip uncertain files.
  package func verifiedPaths(in path: String) -> [String] { (try? checkedPaths(in: path)) ?? [] }

  package func checkedPaths(in path: String) throws -> [String] {
    let path = Git.canonicalPath(path)
    if access(directory.path, F_OK) != 0 {
      if errno == ENOENT { return [] }
      throw skillIO("Skills")
    }
    let root = try SkillFolder(directory.path)
    guard try root.info(stateURL.lastPathComponent) != nil else {
      if try root.names().contains(where: { $0.hasPrefix("unreadable-skills-") }) { throw skillIO("Skills") }
      return []
    }
    return try checkoutLock(path) {
      let copies = try locked { state in
        guard !state.partial else { throw SkillProblem("Some skill settings could not be read.") }
        return state.copies.filter { $0.path == path }
      }
      guard !copies.isEmpty else { return [] }
      let checkout = try SkillCheckout(path)
      return try copies.flatMap { try checkout.verified($0) }
    }
  }
}
