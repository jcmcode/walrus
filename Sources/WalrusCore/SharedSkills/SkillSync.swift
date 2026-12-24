import Foundation

extension SkillStore {
  /// Launches touch only their own checkout. The sidebar reconciles all known
  /// locations and prunes only after a complete read of the project index.
  package func beforeLaunch(_ thread: ThreadInfo, project: Project) throws {
    guard !thread.isHidden, thread.projectID == project.id,
      FileManager.default.fileExists(atPath: stateURL.path) else { return }
    _ = try refresh(projects: [project], threads: [thread], launch: thread)
  }

  package func refresh(projects: [Project], threads: [ThreadInfo], home: String? = nil,
    complete: Bool = true, removed: Set<UUID> = [], worktreeRoot: String = "sibling", launch: ThreadInfo? = nil) throws -> [UUID: [SkillRow]]
  {
    try prepare()
    return try locked { state in
      let names = try SkillFolder(library.path).names().filter(SkillImport.valid)
      let ids = Set(projects.map(\.id))
      if launch == nil, complete || !removed.isEmpty {
        let previous = state.scopes
        state.scopes = state.scopes.filter { names.contains($0.key) }
        for name in state.scopes.keys {
          if complete { state.scopes[name]?.projects.formIntersection(ids) }
          else { state.scopes[name]?.projects.subtract(removed) }
        }
        if previous != state.scopes { try save(state) }
      }
      var locations = [String: UUID]()
      let paths = Dictionary(projects.map { ($0.id, SkillFolder.absolute($0.path)) }, uniquingKeysWith: { a, _ in a })
      for thread in threads where thread.isWorktree && ids.contains(thread.projectID) && !thread.isHidden {
        locations[SkillFolder.absolute(thread.effectiveWorktreePath)] = thread.projectID
      }
      if launch == nil {
        for project in projects where state.scopes.values.contains(where: { $0.enabled(project.id) }) {
          let managed = SkillFolder.absolute(Git.worktreeFolder(repo: project.path, root: worktreeRoot)) + "/"
          for tree in Git.worktrees(project.path) where tree.path.hasPrefix(managed) && !tree.isPrunable {
            if locations[tree.path] == nil { locations[tree.path] = project.id }
          }
        }
      }
      for project in projects { locations[SkillFolder.absolute(project.path)] = project.id }
      if let launch {
        let main = paths[launch.projectID] ?? launch.cwd
        var path = launch.isWorktree ? launch.effectiveWorktreePath : main
        if !launch.isWorktree, launch.cwd != main, let top = Git.topLevel(launch.cwd),
          top != Git.topLevel(main) { path = top }
        locations = [SkillFolder.absolute(path): launch.projectID]
      } else {
        // Receipts also cover a host-created subagent the window hasn't seen yet.
        for copy in state.copies where locations[copy.path] == nil && (complete || ids.contains(copy.project) || removed.contains(copy.project)) {
          locations[copy.path] = copy.project
        }
      }

      var rows = [UUID: [SkillRow]]()
      let all = Set(names).union(state.copies.map(\.name).filter(SkillImport.valid))
      for name in all.sorted() {
        if let launch, state.scopes[name]?.enabled(launch.projectID) != true,
          !state.copies.contains(where: { $0.name == name && locations[$0.path] != nil }) { continue }
        let url = library.appendingPathComponent(name)
        var item: SkillImport?
        var problem: String?
        var hash: String?
        if names.contains(name) {
          do {
            let files = try SkillFiles.scan(SkillFolder(url.path), importing: true)
            hash = files.hash
            item = try SkillImport(files, folder: name)
          } catch { problem = error.localizedDescription }
        }
        let scope = state.scopes[name]
        var issues = [UUID: [SkillIssue]]()
        for (path, id) in locations.sorted(by: { $0.key < $1.key }) {
          let existing = state.copies.first { $0.name == name && $0.path == path }
          let enabled = ids.contains(id) && scope?.enabled(id) == true
          guard existing != nil || enabled else { continue }
          if enabled && problem != nil { continue }
          var receipt = existing ?? SkillCopy(project: id, path: path, name: name)
          func record(_ current: SkillCopy?) throws {
            if let current, state.copies.contains(current) { return }
            state.copies.removeAll { $0.name == name && $0.path == path }
            if let current { state.copies.append(current) }
            try save(state)
          }
          do {
            let present = FileManager.default.fileExists(atPath: path)
            if !present && enabled { continue }
            if present {
              let checkout = try SkillCheckout(path)
              if enabled, let main = paths[id], main != path {
                guard let git = checkout.git, try SkillGit.inspect(main)?.common == git.common else {
                  throw SkillProblem("This worktree no longer belongs to the project.")
                }
              }
              if let issue = try checkout.reconcile(&receipt, desired: enabled ? item?.contents : nil, save: record) {
                issues[id, default: []].append(issue)
                if issue.edit != nil { continue }
              }
            }
            if !enabled || item == nil {
              if let common = receipt.common, !state.copies.contains(where: {
                $0.name == name && $0.common == common && $0.prefix == receipt.prefix && $0.path != path
              }), FileManager.default.fileExists(atPath: common) {
                let git = SkillGit(path: path, common: common, prefix: receipt.prefix ?? "", metadata: try SkillFolder(common))
                try git.exclude(name, enabled: false)
              }
              try record(nil)
            }
          } catch {
            issues[id, default: []].append(SkillIssue(path, error.localizedDescription))
          }
        }
        for project in projects where names.contains(name) || issues[project.id] != nil {
          var row = SkillRow(name, url: url, summary: item?.summary ?? "", hash: hash, scope: scope)
          row.issues = issues[project.id] ?? []
          if let problem { row.issues.append(SkillIssue(url.path, problem)) }
          rows[project.id, default: []].append(row)
        }
      }
      if launch == nil {
        let personal = home.map { Self.discovered($0, source: "Home", owned: []) } ?? []
        for project in projects {
          rows[project.id, default: []] += Self.discovered(project.path, source: "Project", owned: state.copies)
          rows[project.id, default: []] += personal
        }
      }
      return rows
    }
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
        if info.st_mode & S_IFMT != S_IFLNK {
          guard let skill = try? SkillFolder(name, in: folder.fd), (try? skill.info("SKILL.md")) != nil else { continue }
        }
        rows.append(SkillRow(name, url: URL(fileURLWithPath: base + "/" + name, isDirectory: true),
          source: source + " · " + provider))
      }
    }
    return rows
  }
}
