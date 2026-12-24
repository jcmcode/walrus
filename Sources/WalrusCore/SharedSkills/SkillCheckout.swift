import Foundation

struct SkillCopy: Codable, Equatable {
  var project: UUID
  var path: String
  let name: String
  var common: String?
  var prefix: String?
  /// The checkout folder itself. When it moves, this is how its copies are known again.
  var root: SkillStamp?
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
  /// Leave a durable reminder until the shared rules have been reconciled.
  var withdrawn: Bool?
  var retired: [RetiredSkill]?
  var output: [String]?
  var key: String { path + "\0" + name }
  var savedEdit: Bool?
  var editPaths: [String]?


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

  func verified(_ item: SkillCopy, filesOnly: Bool) throws -> [String] {
    let shared = try shared()
    if let info = try parent(".agents", create: false)?.info(item.name), item.match(info) == .unsure { throw SkillUnsure() }
    guard let agents = try parent(".agents", create: false), let info = try agents.info(item.name),
      let copy = item.copy, copy.owns(info), try git?.tracked(item.name, shared: shared) != true,
      try SkillFiles.placed(in: SkillFolder(item.name, in: agents.fd), stamp: copy).hash == copy.hash else { return [] }
    let prefix = ".agents/skills/" + item.name
    var paths = filesOnly ? (copy.files ?? [:]).compactMap { $0.value == "-" ? nil : prefix + "/" + $0.key } : [prefix]
    if filesOnly {
      for old in item.retired ?? [] where old.parent.hasPrefix(path + "/.agents/.walrus-") {
        guard let base = try? SkillFolder(old.parent), let info = try base.info(old.name), old.stamp.owns(info),
          try SkillFiles.placed(in: SkillFolder(old.name, in: base.fd), stamp: old.stamp).hash == old.stamp.hash else { continue }
        let relative = String(old.path.dropFirst(path.count + 1))
        paths += (old.stamp.files ?? [:]).compactMap { $0.value == "-" ? nil : relative + "/" + $0.key }
      }
    }
    if !shared, let claude = try parent(".claude", create: false), try matchesLink(item, claude) {
      paths.append(".claude/skills/" + item.name)
    }
    return paths
  }

  /// Whether Walrus placed what is at this path (`SkillOwnership`). Nothing there counts too.
  /// `previous` has the records of this skill elsewhere, in case the whole checkout moved.
  /// Throws when the disk can't be confirmed. That is no user's folder to make way for either.
  func recognize(_ item: inout SkillCopy, previous: [SkillCopy] = []) throws -> Bool {
    let name = item.name
    var known = false
    if let agents = try parent(".agents", create: false), let current = try agents.info(name) {
      if !item.owns(current) {
        guard let old = previous.first(where: { $0.moved(current, name: name, to: root) == .same }) else {
          if item.match(current) == .unsure || previous.contains(where: { $0.moved(current, name: name, to: root) == .unsure }) { throw SkillUnsure() }
          return false
        }
        item.copy = old.pending?.owns(current) == true ? old.pending : old.copy
      }
      known = true
    }
    if try !shared(), let claude = try? parent(".claude", create: false), let link = try claude.info(name) {
      // A link with Walrus's exact target belongs to the copy, whoever made it. Without a folder
      // there it leads nowhere, so it is no skill of the user's either.
      var candidate = item
      candidate.link = SkillStamp(link, hash: item.target)
      guard try matchesLink(candidate, claude) else { return false }
      item.link = candidate.link
    }
    return true
  }

  /// Said on top of "An existing skill takes precedence", because the folder may be a copy of
  /// Walrus's that a stash or a backup brought back, or whose record was lost.
  func resembles(_ name: String, original: SkillFiles?, previous: [SkillCopy]) -> Bool {
    guard let agents = try? parent(".agents", create: false), let folder = try? SkillFolder(name, in: agents.fd) else { return false }
    var stamps = previous.compactMap(\.copy)
    if let original { stamps.append(SkillStamp(stat(), hash: original.hash, files: original.manifest)) }
    return stamps.contains { (try? SkillFiles.placed(in: folder, stamp: $0).hash) == $0.hash }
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
        if item.savedEdit == true {
          let location = parent + "/" + temp
          item.remember(location)
          item.editPaths = (item.editPaths ?? []) + [location]
        } else { item.retire(RetiredSkill(parent: parent, id: id, stamp: old)) }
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
    item.savedEdit = nil
    item.pending = nil
    item.removing = nil
    item.staging = nil
    item.stageParent = nil
  }

  func reconcile(_ item: inout SkillCopy, desired: SkillFiles?, store: SkillStore,
    restoring: [SavedSkill], save: (SkillCopy) throws -> Void) throws -> SkillIssue?
  {
    let name = item.name
    let conflict = SkillProblem("An existing skill takes precedence.")
    guard SkillImport.valid(name) else { throw conflict }
    let shared = try shared()
    let targets = shared ? [SkillGit.targets(name)[0]] : SkillGit.targets(name)
    let tracked = try git?.tracked(name, shared: shared, removing: desired == nil) == true
    if tracked && desired != nil { throw SkillProblem("A tracked skill takes precedence.") }
    if desired != nil { try store.ensureFolders(self, project: item.project, agents: true, shared: shared) }
    let agents = try parent(".agents", create: false)
    let claude: SkillFolder?
    if shared { claude = nil }
    else if desired == nil { claude = try? parent(".claude", create: false) }
    else { claude = try parent(".claude", create: false) }
    if let stage = item.linkStage {
      let temp = "walrus-link-" + stage.id.uuidString
      if let folder = try? SkillFolder(stage.parent), let info = try folder.info(temp), info.st_mode & S_IFMT == S_IFLNK {
        guard unlinkat(folder.fd, temp, 0) == 0 else { throw skillIO(temp) }
      }
      item.linkStage = nil
    }
    let interruptedRemoval = item.staging != nil && item.pending == nil && (item.stageParent == nil || item.removing == true)
    try recover(&item, agents: agents)
    let current = try agents?.info(name)
    var displaced = false
    if tracked && git?.tracksCopy(name) == true {
      item.copy = nil
    } else if let current, let stamp = item.copy, stamp.owns(current), let agents {
      // Old receipts only had a whole-directory digest. When the original
      // still matches, it supplies the placed paths even after a script ran.
      let baseline: SkillStamp
      if stamp.files == nil, let desired, desired.hash == stamp.hash {
        baseline = SkillStamp(current, hash: stamp.hash, files: desired.manifest)
      } else { baseline = stamp }
      let folder = try SkillFolder(name, in: agents.fd)
      let files = try? SkillFiles.placed(in: folder, stamp: baseline)
      if let files, files.hash == stamp.hash {
        item.savedEdit = nil
        if stamp.files == nil { item.copy = SkillStamp(current, hash: stamp.hash, files: files.manifest) }
      } else {
        if desired != nil {
          guard let files else { throw SkillProblem("Can’t read an edited file. Show the copy to check it.") }
          // Only the user can decide about an edit, so it stays even where Git can see it.
          let shown = git.map { $0.shows(targets) ?? !$0.ignores(targets[0] + "/SKILL.md") } == true
          return SkillIssue(path, shown ? "Edited copy that Git doesn’t ignore" : "Edited copy", edit: files.hash)
        }
        // Preserve the entire directory, even if a placed file became a link.
        item.savedEdit = true
      }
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
      item.withdrawn = nil
      item.common = git?.common
      item.prefix = git?.prefix
      var folder = stat()
      if fstat(root.fd, &folder) == 0 { item.root = SkillStamp(folder, hash: "") }
    }
    try save(item)
    if let desired, let git {
      let changed = try store.withLock("skills-exclude.lock") { try git.exclude(name, enabled: true) }
      if changed || desired.hash != item.copy?.hash || (!shared && item.link == nil)
        || git.shows(targets) != false {
        do { try git.checkIgnored(name, files: desired, shared: shared) }
        catch let shown as SkillShown {
          // Edits were returned above, so what is still here is unchanged. Take it back before
          // someone stages it. Its script output goes to the saved files.
          if item.copy != nil || item.link != nil {
            _ = try reconcile(&item, desired: nil, store: store, restoring: [], save: save)
          }
          throw shown
        }
      }
    } else if desired == nil, let claude, try matchesLink(item, claude) {
      if !tracked || git?.tracksLink(name) == false {
        guard unlinkat(claude.fd, name, 0) == 0 else { throw skillIO(name) }
      }
      item.link = nil
    }

    let update = desired?.hash != item.copy?.hash
    let replacing = update && item.copy != nil && desired != nil
    let stagePath = try replacing ? store.history(self, project: item.project) :
      (update || (desired != nil && item.link == nil && !shared) ? staging(store.directory) : nil)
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
          for output in restoring where !output.edited {
            if let source = try? output.folder() {
              try SkillFiles.carry(from: source, to: built, placed: output.stamp.files ?? [:])
            }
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
      let nowTracked = try git?.tracked(name, shared: shared, refresh: true, removing: desired == nil) == true
      guard !nowTracked || (desired == nil && git?.tracksCopy(name) == false),
        try agents.info(name).map({ item.copy?.owns($0) == true }) ?? (item.copy == nil) else { throw conflict }
      if item.savedEdit != true, let stamp = item.copy,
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
    // Old generations sit beside the skills folder, under an ignore rule of their own.
    let exposed = item.retired?.contains { old in
      guard old.parent.hasPrefix(path + "/.agents/.walrus-") else { return false }
      let relative = String(old.path.dropFirst(path.count + 1))
      return git.map { $0.shows([relative]) ?? !$0.ignores(relative) } == true
    } == true
    var retired = item.retired ?? []
    let keep = desired == nil || interruptedRemoval || exposed ? 0 : RetiredSkill.keeping(&retired)
    var remaining = [RetiredSkill](), unsure: RetiredSkill?
    for (index, old) in retired.enumerated() {
      if index >= retired.count - keep, let date = old.date, date.timeIntervalSinceNow > -86400 {
        remaining.append(old)
        continue
      }
      // The disk is known and this isn't the folder Walrus put aside, as after a stash. It is no
      // copy to clean up any more, and the Skills list shows the folder.
      if old.parent.hasPrefix(path + "/.agents/.walrus-"), let info = try? SkillFolder(old.parent).info(old.name),
        old.stamp.match(info) == .other { continue }
      do {
        var current = live
        if current == nil, let last = retired.last, last.id != old.id {
          current = try? SkillFolder(last.path)
        }
        if try !old.clean(live: current) {
          // Offload any files unique to a retired generation before the
          // checkout can be discarded. Journal the destination first.
          if old.parent.hasPrefix(path + "/.agents/.walrus-") {
            let destination = try staging(store.directory)
            let saved = destination + "/" + old.name
            item.remember(saved)
            try save(item)
            let from = try SkillFolder(old.parent), to = try SkillFolder(destination)
            guard let info = try from.info(old.name), old.stamp.owns(info),
              renameatx_np(from.fd, old.name, to.fd, old.name, UInt32(RENAME_EXCL)) == 0 else { throw skillIO(name) }
          } else { item.remember(old.path) }
        }
      } catch {
        if error is SkillUnsure { unsure = old }
        remaining.append(old)
      }
    }
    item.retired = remaining.isEmpty ? nil : remaining
    try save(item)
    if let unsure, !displaced {
      return SkillIssue(unsure.path, "Walrus can’t confirm that an older copy is its own, so it left that one in place. Delete it if you don’t need it.")
    }
    return displaced ? SkillIssue(path, "An existing skill takes precedence.") : nil
  }
}
