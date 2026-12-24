import Foundation

struct SkillStamp: Codable, Equatable {
  let device: Int32
  let inode: UInt64
  let seconds: Int
  let nanos: Int
  let hash: String

  init(_ info: stat, hash: String) {
    device = info.st_dev
    inode = info.st_ino
    seconds = info.st_birthtimespec.tv_sec
    nanos = info.st_birthtimespec.tv_nsec
    self.hash = hash
  }
  func owns(_ info: stat) -> Bool { self == Self(info, hash: hash) }
}

struct SkillCopy: Codable, Equatable {
  let project: UUID
  let path: String
  let name: String
  var common: String?
  var prefix: String?
  var copy: SkillStamp?
  var link: SkillStamp?
  var pending: SkillStamp?
  var staging: UUID?
  var target: String { "../../.agents/skills/" + name }
}

struct SkillCheckout {
  let path: String
  let root: SkillFolder
  let git: SkillGit?

  init(_ path: String) throws {
    let location = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path.lowercased() + "/"
    let protected = [".agents", ".claude", ".cursor", ".codex", ".gemini", ".gemini/antigravity"].contains {
      location.hasPrefix(Paths.home.lowercased() + "/" + $0 + "/skills/")
    }
    guard !protected, path.hasPrefix("/"), path != "/", !path.contains("\0"), path != Paths.home,
      !path.components(separatedBy: "/").contains("..") else { throw SkillProblem("Choose a project folder outside the home skills folders.") }
    self.path = path
    root = try SkillFolder(path)
    var home = stat(), project = stat()
    guard fstat(root.fd, &project) == 0, stat(Paths.home, &home) == 0,
      project.st_dev != home.st_dev || project.st_ino != home.st_ino else {
      throw SkillProblem("Choose a project folder other than your home folder.")
    }
    git = try SkillGit.inspect(path)
  }

  func parent(_ name: String, create: Bool) throws -> SkillFolder? {
    do {
      if !create, try root.info(name) == nil { return nil }
      let provider = try SkillFolder(name, in: root.fd, create: create)
      if !create, try provider.info("skills") == nil { return nil }
      let skills = try SkillFolder("skills", in: provider.fd, create: create)
      guard try provider.info(".git") == nil, try skills.info(".git") == nil else {
        throw SkillProblem("Another repository owns this folder.")
      }
      return skills
    } catch { throw SkillProblem("Can’t use \(name)/skills. Check for a link, file or nested repository.") }
  }

  private func matchesLink(_ item: SkillCopy, _ parent: SkillFolder) throws -> Bool {
    guard let info = try parent.info(item.name), item.link?.owns(info) == true,
      info.st_mode & S_IFMT == S_IFLNK else { return false }
    var bytes = [UInt8](repeating: 0, count: 256)
    let n = readlinkat(parent.fd, item.name, &bytes, bytes.count)
    return n == item.target.utf8.count && bytes.prefix(n).elementsEqual(item.target.utf8)
  }

  func verified(_ item: SkillCopy) throws -> [String] {
    guard let agents = try parent(".agents", create: false), let info = try agents.info(item.name),
      let copy = item.copy, copy.owns(info), try git?.tracked(item.name) != true,
      try SkillFiles.scan(SkillFolder(item.name, in: agents.fd)).hash == copy.hash else { return [] }
    var paths = [".agents/skills/" + item.name]
    if let claude = try parent(".claude", create: false), try matchesLink(item, claude) {
      paths.append(".claude/skills/" + item.name)
    }
    return paths
  }

  /// Quarantine before deleting. Re-read the moved tree so even an intervening
  /// save or exchange cannot turn a preflight match into recursive user-data loss.
  private func retire(_ stamp: SkillStamp, from parent: SkillFolder, name: String) throws {
    guard let info = try parent.info(name), stamp.owns(info) else { return }
    let folder = try SkillFolder(name, in: parent.fd)
    let files = try SkillFiles.scan(folder)
    guard files.hash == stamp.hash else { throw SkillProblem("An edited copy was preserved at \(name).") }
    for path in files.entries.keys.sorted().reversed() {
      let flag = files.entries[path]?.data == nil ? AT_REMOVEDIR : 0
      let (container, leaf) = try folder.parent(of: path)
      guard unlinkat(container.fd, leaf, flag) == 0 else { throw skillIO(path) }
    }
    guard unlinkat(parent.fd, name, AT_REMOVEDIR) == 0 else { throw skillIO(name) }
  }

  private var stage: SkillFolder { git?.metadata ?? root }

  /// Intent is durable before either rename. An interrupted exchange may leave
  /// either generation in the staging directory. Only retire a proven match.
  private func recover(_ item: inout SkillCopy, agents: SkillFolder?) throws {
    guard let id = item.staging else { return }
    let temp = "walrus-skill-" + id.uuidString
    if let info = try agents?.info(item.name), let pending = item.pending, pending.owns(info) {
      if let old = item.copy { try retire(old, from: stage, name: temp) }
      item.copy = pending
    } else if let pending = item.pending {
      try retire(pending, from: stage, name: temp)
    } else if let old = item.copy {
      try retire(old, from: stage, name: temp)
      if try agents?.info(item.name) == nil { item.copy = nil }
    }
    item.staging = nil
    item.pending = nil
  }

  /// A receipt without files is intentional until the final exclude edit has
  /// succeeded. A crash at any earlier point can replay the operation.
  func reconcile(_ item: inout SkillCopy, desired: SkillFiles?, save: (SkillCopy) throws -> Void) throws -> SkillIssue? {
    let name = item.name
    let conflict = SkillProblem("An existing skill takes precedence.")
    guard SkillImport.valid(name) else { throw conflict }
    if try git?.tracked(name) == true { throw SkillProblem("A tracked skill takes precedence.") }
    let agents = try parent(".agents", create: desired != nil)
    let claude = try parent(".claude", create: desired != nil)
    try recover(&item, agents: agents)
    let current = try agents?.info(name)
    var displaced = false
    if let current, let stamp = item.copy, stamp.owns(current), let agents {
      let files = try SkillFiles.scan(SkillFolder(name, in: agents.fd))
      if files.hash != stamp.hash {
        return SkillIssue(path, "Edited copy", edit: files.hash)
      }
    } else {
      if current != nil && desired != nil { throw conflict }
      displaced = current != nil
      item.copy = nil
    }
    if let claude, try claude.info(name) != nil {
      if try !matchesLink(item, claude) {
        if desired != nil { throw conflict }
        displaced = true
        item.link = nil
      }
    } else { item.link = nil }

    if let previous = item.common, previous != git?.common {
      throw SkillProblem("The repository at this path changed.")
    }
    item.common = git?.common
    item.prefix = git?.prefix
    if let desired {
      try save(item)
      try git?.exclude(name, enabled: true)
      try git?.checkIgnored(name, files: desired)
    } else if let claude, try matchesLink(item, claude) {
      guard unlinkat(claude.fd, name, 0) == 0 else { throw skillIO(name) }
      item.link = nil
    }

    if let agents, desired?.hash != item.copy?.hash {
      let id = UUID(), temp = "walrus-skill-" + id.uuidString
      if let desired {
        try desired.stage(in: stage, as: temp)
        guard let stamp = try stage.info(temp), try SkillFiles.scan(SkillFolder(temp, in: stage.fd)).hash == desired.hash
        else { throw SkillProblem("Couldn’t verify the staged copy.") }
        item.pending = SkillStamp(stamp, hash: desired.hash)
      }
      item.staging = id
      try save(item)
      guard try git?.tracked(name) != true,
        try agents.info(name).map({ item.copy?.owns($0) == true }) ?? (item.copy == nil) else { throw conflict }
      if let stamp = item.copy,
        try SkillFiles.scan(SkillFolder(name, in: agents.fd)).hash != stamp.hash {
        throw SkillProblem("The copy changed during the update. Review it again.")
      }
      if desired != nil {
        let flags = UInt32(current == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renameatx_np(stage.fd, temp, agents.fd, name, flags) == 0 else { throw skillIO(name) }
      } else {
        guard renameatx_np(agents.fd, name, stage.fd, temp, UInt32(RENAME_EXCL)) == 0 else { throw skillIO(name) }
      }
      try recover(&item, agents: agents)
      try save(item)
    }

    if desired != nil, item.link == nil, let claude {
      // Build the link privately as well. Never claim an existing link merely
      // because it happens to have the same relative target.
      let temp = "walrus-link-" + UUID().uuidString
      guard symlinkat(item.target, stage.fd, temp) == 0, let info = try stage.info(temp) else { throw skillIO(name) }
      defer { unlinkat(stage.fd, temp, 0) }
      item.link = SkillStamp(info, hash: item.target)
      try save(item)
      guard renameatx_np(stage.fd, temp, claude.fd, name, UInt32(RENAME_EXCL)) == 0 else { throw skillIO(name) }
    }
    return displaced ? SkillIssue(path, "An existing skill takes precedence.") : nil
  }
}
