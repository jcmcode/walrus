import Foundation

/// Multiple skills share these parents. Their ownership outlives an individual
/// receipt. Only an unchanged directory we created may be removed with rmdir.
struct SkillLayout: Codable, Equatable {
  let project: UUID
  var folders = [String: SkillStamp]()
  var links = [String: SkillStamp]()
  var history: UUID?
  var empty: Bool { folders.isEmpty && links.isEmpty && history == nil }

  func verified(in checkout: SkillCheckout) throws -> [String] {
    guard !links.isEmpty, let parent = try checkout.parent(".claude", create: false) else { return [] }
    return try links.compactMap { name, stamp in
      guard !name.contains("/"), let info = try parent.info(name), stamp.owns(info),
        info.st_mode & S_IFMT == S_IFLNK else { return nil }
      return ".claude/skills/" + name
    }
  }
}

extension SkillStore {
  private func saveLayout(_ layout: SkillLayout, at path: String) throws {
    try locked { state in
      let next = layout.empty ? nil : layout
      if state.layouts[path] == next { return }
      state.layouts[path] = next
      try save(state)
    }
  }

  /// Called under the checkout lock. mkdirat winning the race, not the
  /// absence of an earlier stat result, confers ownership.
  func ensureFolders(_ checkout: SkillCheckout, project: UUID, agents: Bool, shared: Bool) throws {
    let providers = (agents || shared ? [".agents"] : []) + (shared ? [] : [".claude"])
    for provider in providers {
      if try checkout.parent(provider, create: false) != nil { continue }
      for path in [provider, provider + "/skills"] {
        let (parent, leaf) = try checkout.root.parent(of: path)
        if mkdirat(parent.fd, leaf, 0o700) == 0 {
          guard let info = try parent.info(leaf) else { throw skillIO(path) }
          var layout = try locked { $0.layouts[checkout.path] } ?? SkillLayout(project: project)
          layout.folders[path] = SkillStamp(info, hash: "")
          do { try saveLayout(layout, at: checkout.path) }
          catch {
            if (try? parent.info(leaf))?.st_ino == info.st_ino { _ = unlinkat(parent.fd, leaf, AT_REMOVEDIR) }
            throw error
          }
        } else if errno != EEXIST { throw skillIO(path) }
        let folder = try SkillFolder(leaf, in: parent.fd)
        guard try folder.info(".git") == nil else { throw SkillProblem("Another repository owns this folder.") }
      }
    }
  }

  /// The exchanged directory must stay exactly three levels below the
  /// checkout. A running process can continue using ../../../ for its root.
  func history(_ checkout: SkillCheckout, project: UUID) throws -> String {
    var layout = try locked { $0.layouts[checkout.path] } ?? SkillLayout(project: project)
    let id = layout.history ?? UUID()
    let relative = ".agents/.walrus-" + id.uuidString
    let (parent, leaf) = try checkout.root.parent(of: relative)
    if layout.history == nil {
      guard try parent.info(leaf) == nil else { throw skillIO(leaf) }
      layout.history = id
      try saveLayout(layout, at: checkout.path)
    }
    if let git = checkout.git {
      _ = try withLock("skills-exclude.lock") { try git.exclude(relative, enabled: true, history: true) }
      guard git.ignores(relative + "/probe") else { throw SkillProblem("Git doesn’t ignore the old skill files.") }
    }
    if mkdirat(parent.fd, leaf, 0o700) == 0, let info = try parent.info(leaf) {
      layout.folders[relative] = SkillStamp(info, hash: "")
      try saveLayout(layout, at: checkout.path)
    }
    guard let info = try parent.info(leaf), layout.folders[relative]?.owns(info) == true else {
      throw SkillProblem("The folder for previous copies changed.")
    }
    return checkout.path + "/" + relative
  }

  /// Claude normally falls back to main when this folder is absent. Mirror
  /// personal skills only where Git already ignores the link. A shared rule
  /// for a personal name would hide the original from Git as well.
  func finishLayout(_ checkout: SkillCheckout, project: UUID, main: String?, active: Bool,
    known: Set<String>) throws -> String? {
    let path = checkout.path
    // Forgetting a folder or link here would also drop its rule.
    if let known = try locked({ $0.layouts[path] }) {
      let places = known.folders.map { ($0.key, $0.value) } + known.links.map { (".claude/skills/" + $0.key, $0.value) }
      for (relative, stamp) in places {
        guard let (parent, leaf) = try? checkout.root.parent(of: relative), let info = try? parent.info(leaf) else { continue }
        if stamp.match(info) == .unsure { throw SkillUnsure() }
      }
    }
    let copies = try locked { $0.copies.filter { $0.path == path && $0.copy != nil } }
    let shared = try checkout.shared()
    let isolate = main != nil && active && !known.isEmpty
    if isolate { try ensureFolders(checkout, project: project, agents: false, shared: shared) }
    var layout = try locked { $0.layouts[path] } ?? SkillLayout(project: project)
    var warning: String?
    var wanted = [String: String]()
    if let main, active, !shared, isolate || !copies.isEmpty,
      let source = try SkillCheckout(main, inspect: false).parent(".claude", create: false) {
      for name in try source.names() where !known.contains(name) && !name.hasPrefix(".") {
        guard let folder = try? SkillFolder(name, in: source.fd),
          try folder.info("SKILL.md") != nil else {
          if let info = try source.info(name), info.st_mode & S_IFMT == S_IFLNK {
            // Main can publish a link after we read 'known'. Its link
            // identity is journalled before rename, so re-read after stat.
            let managed = try locked { state in
              state.copies.contains { $0.path == main && $0.name == name && $0.link?.owns(info) == true }
            }
            if managed { continue }
            warning = "Claude may miss a linked personal skill in this worktree."
          }
          continue
        }
        wanted[name] = main + "/.claude/skills/" + name
      }
    }
    if !shared, !layout.links.isEmpty || !wanted.isEmpty,
      let folder = try checkout.parent(".claude", create: false) {
      for (name, stamp) in layout.links where !name.contains("/") {
        guard let info = try folder.info(name), stamp.owns(info) else { layout.links[name] = nil; continue }
        // A branch can also stop ignoring a link that was hidden when Walrus made it.
        let relative = ".claude/skills/" + name
        let shown = checkout.git.map { $0.shows([relative]) != false && !$0.ignores(relative) } == true
        if stamp.hash != wanted[name] || shown {
          guard unlinkat(folder.fd, name, 0) == 0 else { throw skillIO(name) }
          layout.links[name] = nil
        }
      }
      for (name, destination) in wanted where try folder.info(name) == nil {
        guard checkout.git?.ignores(".claude/skills/" + name) == true else {
          warning = "Claude may miss \(name) here. Git would show a link to it."
          continue
        }
        guard symlinkat(destination, folder.fd, name) == 0, let info = try folder.info(name) else { throw skillIO(name) }
        layout.links[name] = SkillStamp(info, hash: destination)
        try saveLayout(layout, at: path)
      }
    }
    for relative in layout.folders.keys.sorted(by: >) {
      let history = layout.history.map { relative == ".agents/.walrus-" + $0.uuidString } == true
      guard history || [".agents", ".agents/skills", ".claude", ".claude/skills"].contains(relative) else { continue }
      guard history || (copies.isEmpty && !(isolate && relative.hasPrefix(shared ? ".agents" : ".claude"))),
        let (parent, leaf) = try? checkout.root.parent(of: relative) else { continue }
      guard let info = try parent.info(leaf), layout.folders[relative]?.owns(info) == true else {
        layout.folders[relative] = nil
        continue
      }
      if unlinkat(parent.fd, leaf, AT_REMOVEDIR) == 0 { layout.folders[relative] = nil }
    }
    if let id = layout.history {
      let relative = ".agents/.walrus-" + id.uuidString
      if layout.folders[relative] == nil {
        if let git = checkout.git {
          _ = try withLock("skills-exclude.lock") { try git.exclude(relative, enabled: false, history: true) }
        }
        layout.history = nil
      }
    }
    try saveLayout(layout, at: path)
    return warning
  }
}
