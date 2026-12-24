import Foundation

extension SkillStore {
  package var notices: URL { directory.appendingPathComponent("skill-notices") }

  private func warn(_ id: UUID, _ message: String) {
    do {
      let root = try SkillFolder(directory.path)
      _ = try SkillFolder("skill-notices", in: root.fd, create: true)
      try Data(message.utf8).write(to: notices.appendingPathComponent(id.uuidString), options: .atomic)
    } catch { /* A read-only support folder also fails the window's refresh. */ }
  }

  package func warning(for project: UUID) -> String? {
    try? String(contentsOf: notices.appendingPathComponent(project.uuidString), encoding: .utf8)
  }

  /// Neither a stuck filesystem nor Git can hold up ACP or a terminal.
  /// The independent worker still finishes any journalled changes safely.
  package func prepareLaunch(_ thread: ThreadInfo, project: Project) async {
    await withCheckedContinuation { continuation in
      let gate = DispatchSemaphore(value: 0)
      DispatchQueue.global(qos: .userInitiated).async {
        defer { gate.signal() }
        do { try beforeLaunch(thread, project: project) }
        catch { warn(project.id, error.localizedDescription) }
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let timeout = gate.wait(timeout: .now() + 2) == .timedOut
        continuation.resume()
        if timeout { warn(project.id, "The chat started before Walrus could finish checking skills.") }
      }
    }
  }

  package func beforeLaunch(_ thread: ThreadInfo, project: Project) throws {
    guard !thread.isHidden, thread.projectID == project.id,
      FileManager.default.fileExists(atPath: stateURL.path) else { return }
    if warning(for: project.id) != nil {
      try? FileManager.default.removeItem(at: notices.appendingPathComponent(project.id.uuidString))
    }
    let rows = try refresh(projects: [project], threads: [thread], launch: thread)
    if let problem = rows[project.id]?.flatMap(\.issues).first(where: { !$0.output }) {
      warn(project.id, problem.message)
    }
  }

  package func refresh(projects: [Project], threads: [ThreadInfo], home: String? = nil,
    complete: Bool = true, removed: Set<UUID> = [], worktreeRoot: String = "sibling", launch: ThreadInfo? = nil) throws -> [UUID: [SkillRow]]
  {
    try prepare()
    let libraryFolder = try SkillFolder(library.path)
    let names = Set(try libraryFolder.names().filter { !SkillFiles.skip($0) })
    let ids = Set(projects.map(\.id))
    var state = try locked { state in
      if launch == nil, complete || !removed.isEmpty {
        let previous = state.scopes
        state.scopes = state.scopes.filter { names.contains($0.key) || state.protected.contains($0.key) }
        for name in state.scopes.keys where !state.protected.contains(name) {
          if complete { state.scopes[name]?.projects.formIntersection(ids) }
          else { state.scopes[name]?.projects.subtract(removed) }
        }
        if previous != state.scopes { try save(state) }
      }
      return state
    }

    let paths = Dictionary(projects.map { ($0.id, Git.canonicalPath($0.path)) }, uniquingKeysWith: { a, _ in a })
    var locations = [String: UUID]()
    var checkouts = [String: Result<SkillCheckout, Error>]()
    func checkout(_ path: String) throws -> SkillCheckout {
      if let found = checkouts[path] { return try found.get() }
      let result = Result { try SkillCheckout(path) }
      checkouts[path] = result
      return try result.get()
    }
    var trees = [String: [GitWorktree]]()
    func siblings(_ git: SkillGit) -> [GitWorktree] {
      if let known = trees[git.common] { return known }
      var list = Git.worktrees(git.path)
      // With a submodule or --separate-git-dir Git may report the common
      // directory itself in the first slot. Use the verified project root.
      if let first = list.first, !first.isBare, first.path == git.common {
        let main = paths.values.compactMap { try? checkout($0).git }.first { $0.common == git.common } ?? git
        list[0].path = main.prefix.isEmpty ? main.path : String(main.path.dropLast(main.prefix.count))
      }
      trees[git.common] = list
      return list
    }
    if let launch {
      let main = paths[launch.projectID] ?? launch.cwd
      var path = launch.isWorktree ? launch.effectiveWorktreePath : main
      if !launch.isWorktree, Git.canonicalPath(launch.cwd) != main, let top = Git.topLevel(launch.cwd),
        top != Git.topLevel(main) { path = top }
      locations[Git.canonicalPath(path)] = launch.projectID
    } else {
      for thread in threads where thread.isWorktree && ids.contains(thread.projectID) && !thread.isHidden {
        locations[Git.canonicalPath(thread.effectiveWorktreePath)] = thread.projectID
      }
      for project in projects {
        guard let path = paths[project.id] else { continue }
        if state.scopes.values.contains(where: { $0.enabled(project.id) }) || state.copies.contains(where: { $0.project == project.id }),
          let git = try? checkout(path).git {
          let managed = Git.canonicalPath(Git.worktreeFolder(repo: project.path, root: worktreeRoot)) + "/"
          for tree in siblings(git) where tree.path.hasPrefix(managed) && !tree.isPrunable {
            if locations[tree.path] == nil { locations[tree.path] = project.id }
          }
        }
        locations[path] = project.id
      }
      for copy in state.copies where locations[copy.path] == nil && (complete || ids.contains(copy.project) || removed.contains(copy.project)) {
        locations[copy.path] = copy.project
      }
    }

    // Git shares its exclude file. An unrecorded skill anywhere in the
    // repository takes precedence, even in a worktree Walrus didn't create.
    var conflicts = [String: SkillIssue]()
    func group(_ git: SkillGit, _ name: String) -> String { git.common + "\0" + git.prefix + name }
    func conflict(_ git: SkillGit, _ name: String) throws -> SkillIssue? {
      let key = group(git, name)
      if let issue = conflicts[key] { return issue }
      let list = siblings(git)
      guard !list.isEmpty else { throw SkillProblem("Couldn’t check the other worktrees.") }
      for tree in list where !tree.isBare {
        let path = git.prefix.isEmpty ? tree.path : tree.path + "/" + String(git.prefix.dropLast())
        guard FileManager.default.fileExists(atPath: path) else { continue }
        let receipt = state.copies.first { $0.name == name && $0.path == path }
        do {
          // At launch the sibling checks need only directory identities.
          // Refresh additionally checks every index, including sparse paths.
          if launch != nil && path != git.path {
            if try SkillCheckout(path, inspect: false).foreign(name, receipt: receipt) {
              conflicts[key] = SkillIssue(path, "An existing skill takes precedence in another worktree.")
              break
            }
            continue
          }
          let other = try checkout(path)
          guard other.git?.common == git.common else { throw SkillProblem("Another repository owns this folder.") }
          let tracked = try other.git?.tracked(name, shared: other.shared()) == true
          if try tracked || (other.foreign(name, receipt: receipt)) {
            let message = tracked ? "Git already tracks this skill." : "An existing skill takes precedence."
            conflicts[key] = SkillIssue(path, message + " Walrus leaves this name visible to Git in all worktrees.")
            break
          }
        } catch {
          conflicts[key] = SkillIssue(path, error.localizedDescription)
          break
        }
      }
      return conflicts[key]
    }
    var reviewed = Set<String>()
    var rows = [UUID: [SkillRow]]()
    let all = names.union(state.copies.map(\.name)).union(state.outputs.keys)
    let ordered = locations.sorted { $0.key < $1.key }
    let referenced = Set(threads.filter(\.isWorktree).map { Git.canonicalPath($0.effectiveWorktreePath) }).union(paths.values)
    for name in all.sorted() {
      if let launch, state.scopes[name]?.enabled(launch.projectID) != true,
        !state.copies.contains(where: { $0.name == name && locations[$0.path] != nil }) { continue }
      let url = library.appendingPathComponent(name)
      var item: SkillImport?
      var problem: String?
      var hash: String?
      if names.contains(name) {
        do {
          let files = try SkillFiles.scan(SkillFolder(name, in: libraryFolder.fd), importing: true)
          hash = files.hash
          item = try SkillImport(files, folder: name)
        } catch {
          if hash == nil { hash = try? fingerprint(name) }
          problem = error.localizedDescription
        }
      }
      let scope = state.scopes[name]
      var issues = [UUID: [SkillIssue]]()
      if !state.protected.contains(name), SkillImport.valid(name) {
        for (path, id) in ordered {
          var existing = state.copies.first { $0.name == name && $0.path == path }
          let enabled = ids.contains(id) && scope?.enabled(id) == true
          guard existing != nil || enabled else { continue }
          if scope == nil && names.contains(name) { continue }

          func record(_ current: SkillCopy?) throws {
            guard existing != current else { return }
            try locked { latest in
              guard latest.scopes[name] == scope, !latest.protected.contains(name),
                latest.copies.first(where: { $0.name == name && $0.path == path }) == existing else {
                throw SkillProblem("Skills changed during refresh. Try again.")
              }
              latest.copies.removeAll { $0.name == name && $0.path == path }
              if let current { latest.copies.append(current) }
              if let outputs = current?.output {
                latest.outputs[name] = Array(Set((latest.outputs[name] ?? []) + outputs)).sorted()
              }
              try save(latest)
              state = latest
              existing = current
            }
          }
          func forget(_ receipt: SkillCopy, force: Bool = false) throws {
            if let common = receipt.common, FileManager.default.fileExists(atPath: common) {
              try withLock("skills-exclude.lock") {
                let needed = try locked { latest in
                  latest.copies.contains {
                    $0.name == name && $0.common == common && $0.prefix == receipt.prefix && $0.path != path
                  }
                }
                if force || !needed {
                  let git = SkillGit(path: path, common: common, prefix: receipt.prefix ?? "", metadata: try SkillFolder(common))
                  try git.exclude(name, enabled: false)
                }
              }
            }
            if receipt.retired?.isEmpty != false { try record(nil) }
          }
          do {
            guard FileManager.default.fileExists(atPath: path) else {
              if let receipt = existing, !referenced.contains(path), let common = receipt.common,
                let list = trees[common], !list.isEmpty, !list.contains(where: { $0.path == path }),
                access(path, F_OK) != 0, errno == ENOENT {
                try forget(receipt)
              }
              continue
            }
            let target = try checkout(path)
            if enabled, let main = paths[id], main != path {
              guard let git = target.git, try checkout(main).git?.common == git.common else {
                throw SkillProblem("This worktree no longer belongs to the project.")
              }
            }
            var collision: SkillIssue?
            if let git = target.git, enabled || existing != nil {
              let key = group(git, name)
              if !reviewed.contains(key) {
                _ = try conflict(git, name)
                reviewed.insert(key)
              }
              collision = conflicts[key]
              if let collision, enabled, !issues[id, default: []].contains(where: { $0.id == collision.id }) {
                issues[id, default: []].append(collision)
              }
            }
            if enabled && problem != nil && collision == nil { continue }
            let desired = enabled && collision == nil ? item?.contents : nil
            guard desired != nil || existing != nil else { continue }
            try checkoutLock(path) {
              var receipt = existing ?? SkillCopy(project: id, path: path, name: name)
              do {
                if let issue = try target.reconcile(&receipt, desired: desired, store: self, launch: launch != nil, save: record) {
                  issues[id, default: []].append(issue)
                  if issue.edit != nil { return }
                }
                if desired == nil { try forget(receipt, force: collision != nil) }
              } catch {
                if receipt.copy == nil && receipt.link == nil && receipt.pending == nil && receipt.staging == nil {
                  try forget(receipt)
                }
                throw error
              }
            }
          } catch {
            issues[id, default: []].append(SkillIssue(path, error.localizedDescription))
          }
        }
      }
      let saved = (state.outputs[name] ?? []).filter { FileManager.default.fileExists(atPath: $0) }
      for project in projects where names.contains(name) || issues[project.id] != nil || !saved.isEmpty {
        var row = SkillRow(name, url: url, summary: item?.summary ?? "", hash: hash, scope: scope)
        row.issues = issues[project.id] ?? []
        if let problem { row.issues.append(SkillIssue(url.path, problem)) }
        for output in saved { row.issues.append(SkillIssue(output, "Saved files from this skill", output: true)) }
        rows[project.id, default: []].append(row)
      }
    }
    // Claude falls back to the main checkout's .claude/skills if this
    // directory is absent. An empty directory opts a linked project out.
    // Only touch known Walrus locations, never arbitrary Git siblings.
    if !state.copies.isEmpty {
      for (path, id) in ordered where ids.contains(id) {
        guard let root = try? SkillFolder(path), let marker = try? root.info(".git"),
          marker.st_mode & S_IFMT == S_IFREG, let target = try? checkout(path),
          let git = target.git, git.prefix.isEmpty, let first = siblings(git).first,
          !first.isBare, first.path != path, state.copies.contains(where: {
            $0.path == first.path && $0.common == git.common && $0.copy != nil && state.scopes[$0.name]?.enabled(id) != true
          }) else { continue }
        do {
          if try target.shared() { _ = try target.parent(".agents", create: true) }
          else { _ = try target.parent(".claude", create: true) }
        } catch { warn(id, "Claude may also see the main checkout’s skills. " + error.localizedDescription) }
      }
    }
    if state.partial {
      for project in projects {
        warn(project.id, "Some skill settings couldn’t be read. Walrus left those entries untouched.")
      }
    }
    if launch == nil {
      let personal = home.map { Self.discovered($0, source: "Home", owned: []) } ?? []
      for project in projects {
        rows[project.id, default: []] += Self.discovered(Git.canonicalPath(project.path), source: "Project", owned: state.copies)
        rows[project.id, default: []] += personal
      }
    }
    return rows
  }

  private static func discovered(_ path: String, source: String, owned: [SkillCopy]) -> [SkillRow] {
    var rows = [SkillRow]()
    for provider in [".agents", ".claude", ".codex", ".cursor", ".gemini", ".gemini/antigravity"] {
      let base = path + "/" + provider + "/skills"
      guard let folder = try? SkillFolder(base), let names = try? folder.names() else { continue }
      for name in names where !name.hasPrefix(".") {
        guard let info = try? folder.info(name) else { continue }
        if owned.contains(where: { receipt in
          guard receipt.path == SkillFolder.absolute(path), receipt.name == name else { return false }
          return receipt.copy?.owns(info) == true || receipt.link?.owns(info) == true
        }) { continue }
        if info.st_mode & S_IFMT == S_IFLNK {
          guard FileManager.default.fileExists(atPath: base + "/" + name + "/SKILL.md") else { continue }
        } else {
          guard let skill = try? SkillFolder(name, in: folder.fd), (try? skill.info("SKILL.md")) != nil else { continue }
        }
        rows.append(SkillRow(name, url: URL(fileURLWithPath: base + "/" + name, isDirectory: true),
          source: source + " · " + provider))
      }
    }
    return rows
  }
}
