import Foundation

struct SkillStamp: Codable, Equatable {
  let device: Int32
  let inode: UInt64
  let seconds: Int
  let nanos: Int
  let hash: String

  let files: [String: String]?

  init(_ info: stat, hash: String, files: [String: String]? = nil) {
    self.files = files
    device = info.st_dev
    inode = info.st_ino
    seconds = info.st_birthtimespec.tv_sec
    nanos = info.st_birthtimespec.tv_nsec
    self.hash = hash
  }
  func owns(_ info: stat) -> Bool { self == Self(info, hash: hash, files: files) }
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
  struct LinkStage: Codable, Equatable {
    let parent: String
    let id: UUID
  }
  var linkStage: LinkStage?
  var stageParent: String?
  var removing: Bool?
  var retired: [RetiredSkill]?
  var output: [String]?

  mutating func retire(_ old: RetiredSkill) {
    if retired == nil { retired = [] }
    retired?.append(old)
  }
  mutating func remember(_ path: String) {
    if output == nil { output = [] }
    output?.append(path)
  }
  var target: String { "../../.agents/skills/" + name }
}

struct SkillCheckout {
  let path: String
  let root: SkillFolder
  let git: SkillGit?

  init(_ path: String, inspect: Bool = true) throws {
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
    git = try inspect ? SkillGit.inspect(path) : nil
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

  /// Only this exact shared layout is allowed. All access still goes through
  /// the pinned .agents descriptors, never through the checkout link.
  func shared() throws -> Bool {
    guard try root.info(".claude") != nil, let provider = try? SkillFolder(".claude", in: root.fd),
      try provider.info(".git") == nil, let entry = try provider.info("skills"), entry.st_mode & S_IFMT == S_IFLNK
    else { return false }
    var bytes = [UInt8](repeating: 0, count: 4096)
    let n = readlinkat(provider.fd, "skills", &bytes, bytes.count)
    guard n > 0, n < bytes.count else { return false }
    var target = String(decoding: bytes.prefix(n), as: UTF8.self)
    while target.hasSuffix("/") { target.removeLast() }
    return target == "../.agents/skills" || target == path + "/.agents/skills"
  }

  func verified(_ item: SkillCopy) throws -> [String] {
    let shared = try shared()
    guard let agents = try parent(".agents", create: false), let info = try agents.info(item.name),
      let copy = item.copy, copy.owns(info), try git?.tracked(item.name, shared: shared) != true,
      try SkillFiles.placed(in: SkillFolder(item.name, in: agents.fd), stamp: copy).hash == copy.hash else { return [] }
    var paths = [".agents/skills/" + item.name]
    if !shared, let claude = try parent(".claude", create: false), try matchesLink(item, claude) {
      paths.append(".claude/skills/" + item.name)
    }
    return paths
  }

  func foreign(_ name: String, receipt: SkillCopy?) throws -> Bool {
    let agents = try parent(".agents", create: false)
    if let current = try agents?.info(name), receipt?.copy?.owns(current) != true,
      receipt?.pending?.owns(current) != true { return true }
    if try !shared(), let claude = try parent(".claude", create: false), try claude.info(name) != nil {
      guard let receipt, try matchesLink(receipt, claude) else { return true }
    }
    return false
  }

  private func staging(_ support: URL) throws -> String {
    var local = stat(), storage = stat()
    guard fstat(root.fd, &local) == 0, stat(support.path, &storage) == 0 else { throw skillIO(path) }
    if local.st_dev == storage.st_dev {
      let base = try SkillFolder(support.path)
      _ = try SkillFolder("skill-copies", in: base.fd, create: true)
      return support.path + "/skill-copies"
    }
    let url = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
      appropriateFor: URL(fileURLWithPath: path), create: true)
    let parent = Git.canonicalPath(url.path)
    guard !parent.hasPrefix(path + "/"), stat(parent, &storage) == 0, local.st_dev == storage.st_dev else {
      throw SkillProblem("Can’t prepare files on the project’s disk.")
    }
    return parent
  }

  /// The exchange is the publication point. Decide which generation is live
  /// by identity, then queue the old files for separately resumable cleanup.
  private func recover(_ item: inout SkillCopy, agents: SkillFolder?) throws {
    guard let id = item.staging else { return }
    let parent = item.stageParent ?? git?.common ?? path
    let temp = "walrus-skill-" + id.uuidString
    let current = try agents?.info(item.name)
    if let pending = item.pending, let current, pending.owns(current) {
      if let old = item.copy {
        item.retire(RetiredSkill(parent: parent, id: id, stamp: old))
      }
      item.copy = pending
    } else if item.removing == true || (item.stageParent == nil && item.pending == nil) {
      if let old = item.copy, current.map({ !old.owns($0) }) ?? true {
        item.retire(RetiredSkill(parent: parent, id: id, stamp: old))
        item.copy = nil
      }
    } else if let stage = try? SkillFolder(parent), let info = try stage.info(temp) {
      if let pending = item.pending, pending.owns(info) {
        item.retire(RetiredSkill(parent: parent, id: id, stamp: pending))
      } else if item.pending == nil && item.stageParent != nil {
        // An incomplete private build, never published to the checkout.
        try FileManager.default.removeItem(atPath: parent + "/" + temp)
      }
    }
    item.pending = nil
    item.removing = nil
    item.staging = nil
    item.stageParent = nil
  }

  func reconcile(_ item: inout SkillCopy, desired: SkillFiles?, store: SkillStore,
    launch: Bool, save: (SkillCopy) throws -> Void) throws -> SkillIssue?
  {
    let name = item.name
    let conflict = SkillProblem("An existing skill takes precedence.")
    guard SkillImport.valid(name) else { throw conflict }
    let shared = try shared()
    let tracked = try git?.tracked(name, shared: shared) == true
    if tracked && desired != nil { throw SkillProblem("A tracked skill takes precedence.") }
    let agents = try parent(".agents", create: desired != nil)
    let claude = try shared ? nil : parent(".claude", create: desired != nil)
    if let stage = item.linkStage {
      let folder = try SkillFolder(stage.parent)
      let temp = "walrus-link-" + stage.id.uuidString
      if let info = try folder.info(temp), info.st_mode & S_IFMT == S_IFLNK {
        guard unlinkat(folder.fd, temp, 0) == 0 else { throw skillIO(temp) }
      }
      item.linkStage = nil
    }
    let interruptedRemoval = item.staging != nil && item.pending == nil && (item.stageParent == nil || item.removing == true)
    try recover(&item, agents: agents)
    let current = try agents?.info(name)
    var displaced = false
    if tracked {
      item.copy = nil
    } else if let current, let stamp = item.copy, stamp.owns(current), let agents {
      // Old receipts only had a whole-directory digest. When the original
      // still matches, it supplies the placed paths even after a script ran.
      let baseline: SkillStamp
      if stamp.files == nil, let desired, desired.hash == stamp.hash {
        baseline = SkillStamp(current, hash: stamp.hash, files: desired.manifest)
      } else { baseline = stamp }
      let files = try SkillFiles.placed(in: SkillFolder(name, in: agents.fd), stamp: baseline)
      if files.hash != stamp.hash { return SkillIssue(path, "Edited copy", edit: files.hash) }
      if stamp.files == nil { item.copy = SkillStamp(current, hash: stamp.hash, files: files.manifest) }
      if current.st_mode & 0o700 != 0o700 {
        let folder = try SkillFolder(name, in: agents.fd)
        guard fchmod(folder.fd, current.st_mode & 0o777 | 0o700) == 0 else { throw skillIO(name) }
      }
    } else {
      if current != nil && desired != nil { throw conflict }
      if current == nil, item.copy != nil, desired != nil, git?.stashed(name) == true {
        throw SkillProblem("This copy is in a Git stash. Restore the stash before updating it.")
      }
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

    if desired != nil {
      if let previous = item.common, previous != git?.common {
        throw SkillProblem("The repository at this path changed.")
      }
      item.common = git?.common
      item.prefix = git?.prefix
    }
    try save(item)
    if let desired, let git {
      let changed = try store.withLock("skills-exclude.lock") { try git.exclude(name, enabled: true) }
      if changed || desired.hash != item.copy?.hash || (!shared && item.link == nil) {
        try git.checkIgnored(name, files: desired, shared: shared)
      }
    } else if desired == nil, let claude, try matchesLink(item, claude) {
      if !tracked || git?.tracksLink(name) == false {
        guard unlinkat(claude.fd, name, 0) == 0 else { throw skillIO(name) }
      }
      item.link = nil
    }

    let update = desired?.hash != item.copy?.hash
    let stagePath = try update || (desired != nil && item.link == nil && !shared) ? staging(store.directory) : nil
    if let agents, update, let stagePath {
      let stage = try SkillFolder(stagePath)
      let id = UUID(), temp = "walrus-skill-" + id.uuidString
      item.staging = id
      item.stageParent = stagePath
      item.removing = desired == nil
      try save(item)
      if let desired {
        do {
          try desired.stage(in: stage, as: temp)
          let built = try SkillFolder(temp, in: stage.fd)
          guard let stamp = try stage.info(temp), try SkillFiles.scan(built).hash == desired.hash
          else { throw SkillProblem("Couldn’t verify the staged copy.") }
          if let files = item.copy?.files {
            try SkillFiles.carry(from: SkillFolder(name, in: agents.fd), to: built, placed: files)
          }
          item.pending = SkillStamp(stamp, hash: desired.hash, files: desired.manifest)
          try save(item)
        } catch {
          try? FileManager.default.removeItem(atPath: stagePath + "/" + temp)
          if (try? stage.info(temp)) == nil {
            item.staging = nil
            item.stageParent = nil
            item.pending = nil
            item.removing = nil
          }
          throw error
        }
      }
      guard try git?.tracked(name, shared: shared, refresh: true) != true,
        try agents.info(name).map({ item.copy?.owns($0) == true }) ?? (item.copy == nil) else { throw conflict }
      if let stamp = item.copy,
        try SkillFiles.placed(in: SkillFolder(name, in: agents.fd), stamp: stamp).hash != stamp.hash {
        throw SkillProblem("The copy changed during the update. Review it again.")
      }
      if desired != nil {
        guard renameatx_np(stage.fd, temp, agents.fd, name, UInt32(current == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
        else { throw skillIO(name) }
      } else {
        guard renameatx_np(agents.fd, name, stage.fd, temp, UInt32(RENAME_EXCL)) == 0 else { throw skillIO(name) }
      }
      try recover(&item, agents: agents)
      try save(item)
    }

    if desired != nil, item.link == nil, let claude, let stagePath {
      let stage = try SkillFolder(stagePath)
      let id = UUID(), temp = "walrus-link-" + id.uuidString
      item.linkStage = SkillCopy.LinkStage(parent: stagePath, id: id)
      try save(item)
      guard symlinkat(item.target, stage.fd, temp) == 0, let info = try stage.info(temp) else { throw skillIO(name) }
      defer { unlinkat(stage.fd, temp, 0) }
      item.link = SkillStamp(info, hash: item.target)
      try save(item)
      guard renameatx_np(stage.fd, temp, claude.fd, name, UInt32(RENAME_EXCL)) == 0 else { throw skillIO(name) }
      item.linkStage = nil
    }

    let live = agents.flatMap { try? SkillFolder(name, in: $0.fd) }
    let keep = desired == nil || interruptedRemoval || (launch && !update) ? 0 : 2
    let retired = item.retired ?? []
    var remaining = [RetiredSkill]()
    for old in retired.dropLast(keep) {
      do {
        var current = live
        if current == nil, let last = retired.last, last.id != old.id {
          current = try? SkillFolder(last.path)
        }
        if try !old.clean(live: current) { item.remember(old.path) }
      } catch { remaining.append(old) }
    }
    remaining += retired.suffix(keep)
    item.retired = remaining.isEmpty ? nil : remaining
    try save(item)
    return displaced ? SkillIssue(path, "An existing skill takes precedence.") : nil
  }
}
