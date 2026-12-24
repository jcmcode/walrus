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
    let ids = try? fields.decode([String].self, forKey: .projects)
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
  package init(_ path: String, _ message: String, edit: String? = nil) {
    self.path = path
    self.message = message
    self.edit = edit
  }
}

struct SkillState: Codable {
  var scopes = [String: SkillScope]()
  var copies = [SkillCopy]()

  init() {}
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    copies = try c.decodeIfPresent([SkillCopy].self, forKey: .copies) ?? []
    let values = (try? c.decode([String: SkillScope?].self, forKey: .scopes)) ?? [:]
    scopes = values.compactMapValues { $0 }
  }
}

package struct SkillStore: Sendable {
  package let directory: URL
  package var library: URL { directory.appendingPathComponent("skills") }
  var stateURL: URL { directory.appendingPathComponent("project-skills.json") }

  package init(directory: URL) { self.directory = directory }

  /// The app and a host finishing a turn during an update can both launch agents.
  /// Serialize the read, receipt and publication across processes.
  func locked<T>(_ body: (inout SkillState) throws -> T) throws -> T {
    let root = try SkillFolder(directory.path)
    let lock = openat(root.fd, "project-skills.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard lock >= 0 else { throw skillIO("Skills") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX) == 0 else { throw skillIO("Skills") }
    var state = SkillState()
    if try root.info(stateURL.lastPathComponent) != nil {
      state = try JSONDecoder().decode(SkillState.self, from: root.read(stateURL.lastPathComponent))
    }
    return try body(&state)
  }

  func save(_ state: SkillState) throws {
    try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
  }

  package func prepare() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let root = try SkillFolder(directory.path)
    _ = try SkillFolder("skills", in: root.fd, create: true)
  }

  private func original(_ name: String) throws -> SkillFiles? {
    guard SkillImport.valid(name) else { throw SkillProblem("Invalid skill name.") }
    let folder = try SkillFolder(library.path)
    guard try folder.info(name) != nil else { return nil }
    return try SkillFiles.scan(SkillFolder(name, in: folder.fd), importing: true)
  }

  package func add(_ item: SkillImport, to project: UUID, replacing hash: String? = nil) throws {
    try prepare()
    try locked { state in
      try publish(item, replacing: hash)
      if hash == nil || state.scopes[item.name] == nil {
        state.scopes[item.name] = SkillScope(projects: [project])
      }
      try save(state)
    }
  }

  /// Keep replaced and removed originals outside every discovery path. Even an
  /// editor racing the rename cannot lose an unsaved version or a sibling file.
  private func publish(_ item: SkillImport, replacing hash: String?) throws {
    let name = item.name
    guard !item.incomplete, SkillImport.valid(name) else { throw SkillProblem("Enter a name and description.") }
    let base = try SkillFolder(directory.path)
    let library = try SkillFolder("skills", in: base.fd)
    let backups = try SkillFolder("previous-skills", in: base.fd, create: true)
    guard try original(name)?.hash == hash else { throw SkillProblem("The original changed. Review it before replacing.") }
    let temp = name + "-" + UUID().uuidString
    try item.contents.stage(in: backups, as: temp)
    guard try original(name)?.hash == hash,
      renameatx_np(backups.fd, temp, library.fd, name, UInt32(hash == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
    else { throw SkillProblem("The original changed. Review it before replacing.") }
  }

  package func choose(_ row: SkillRow, scope: SkillScope?) throws {
    try locked { state in
      guard row.source == nil, let hash = row.hash, try original(row.name)?.hash == hash,
        state.scopes[row.name] == row.scope else { throw SkillProblem("The skill changed. Review it again.") }
      if scope == nil {
        let base = try SkillFolder(directory.path)
        let library = try SkillFolder("skills", in: base.fd)
        let backups = try SkillFolder("previous-skills", in: base.fd, create: true)
        let dest = row.name + "-" + UUID().uuidString
        guard renameatx_np(library.fd, row.name, backups.fd, dest, UInt32(RENAME_EXCL)) == 0
        else { throw skillIO(row.name) }
      }
      state.scopes[row.name] = scope
      try save(state)
    }
  }

  package func resolve(_ issue: SkillIssue, row: SkillRow, keep: Bool) throws {
    try locked { state in
      guard let expected = issue.edit, try original(row.name)?.hash == row.hash,
        let i = state.copies.firstIndex(where: { $0.path == issue.path && $0.name == row.name }),
        let old = state.copies[i].copy else { throw SkillProblem("The skill changed. Review it again.") }
      let checkout = try SkillCheckout(issue.path)
      let folder = try checkout.parent(".agents", create: false)
      guard try checkout.git?.tracked(row.name) != true,
        let info = try folder?.info(row.name), old.owns(info), let folder else { throw SkillProblem("The copy changed.") }
      let files = try SkillFiles.scan(SkillFolder(row.name, in: folder.fd))
      guard files.hash == expected else { throw SkillProblem("The copy changed. Review it again.") }
      if keep {
        let clean = try SkillFiles.scan(SkillFolder(row.name, in: folder.fd), importing: true)
        guard clean.hash == files.hash else { throw SkillProblem("Move Git and Finder metadata outside the copy first.") }
        try publish(SkillImport(clean, folder: row.name), replacing: row.hash)
      }
      state.copies[i].copy = SkillStamp(info, hash: expected)
      try save(state)
    }
  }

  /// Used by cleanup before applying its ignored-file count and byte limits.
  /// A parent directory match alone is never evidence that any file is ours.
  package func verifiedPaths(in path: String) -> [String] {
    guard FileManager.default.fileExists(atPath: stateURL.path) else { return [] }
    return (try? locked { state in
      let checkout = try SkillCheckout(path)
      return try state.copies.filter { $0.path == SkillFolder.absolute(path) && SkillImport.valid($0.name) }.flatMap {
        try checkout.verified($0)
      }
    }) ?? []
  }
}
