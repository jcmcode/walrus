import Foundation

/// Timeout delivery must not wait for a free Git worker thread.
private final class SkillDeadline: @unchecked Sendable {
  private let lock = NSLock()
  private var waiter: CheckedContinuation<Void, Never>?
  private var done = false

  init(_ waiter: CheckedContinuation<Void, Never>) { self.waiter = waiter }
  func finish() {
    lock.withLock {
      done = true
      waiter?.resume()
      waiter = nil
    }
  }
  func expire(_ notice: () -> Void) {
    lock.withLock {
      guard !done else { return }
      waiter?.resume()
      waiter = nil
      notice()
    }
  }
}

extension SkillStore {
  package var notices: URL { directory.appendingPathComponent("skill-notices") }

  private func warn(_ id: UUID, _ message: String) {
    if warning(for: id) == message { return }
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
      let gate = SkillDeadline(continuation)
      let timer = Task.detached(priority: .high) {
        do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
        gate.expire { warn(project.id, "The chat started before skills were ready. Start a new chat to use them.") }
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          try beforeLaunch(thread, project: project)
          gate.finish()
          timer.cancel()
          if warning(for: project.id)?.hasPrefix("The chat started") == true { clearWarning(project.id) }
        } catch {
          warn(project.id, error.localizedDescription)
          gate.finish()
          timer.cancel()
        }
      }
    }
  }

  private func clearWarning(_ id: UUID) {
    guard warning(for: id) != nil, let parent = try? SkillFolder(notices.path) else { return }
    _ = unlinkat(parent.fd, id.uuidString, 0)
  }

  package func beforeLaunch(_ thread: ThreadInfo, project: Project) throws {
    guard !thread.isHidden, !thread.isRemote, thread.projectID == project.id,
      FileManager.default.fileExists(atPath: stateURL.path) else { return }
    let rows = try refresh(projects: [project], threads: [thread], launch: thread)
    if let problem = rows[project.id]?.flatMap(\.issues).first(where: { !$0.output }) {
      warn(project.id, problem.message)
    }
  }

  package func refresh(projects: [Project], threads: [ThreadInfo], home: String? = nil,
    complete: Bool = true, removed: Set<UUID> = [], worktreeRoot: String = "sibling", launch: ThreadInfo? = nil) throws -> [UUID: [SkillRow]]
  {
    // A project or chat on a device only has an empty stand-in folder here.
    let projects = projects.filter { !$0.isRemote }, threads = threads.filter { !$0.isRemote }
    try prepare()
    let libraryFolder = try SkillFolder(library.path)
    var ids = Set(projects.map(\.id))
    let paths = Dictionary(projects.map { ($0.id, Git.canonicalPath($0.path)) }, uniquingKeysWith: { a, _ in a })
    var claims = [String: [UUID]]()
    for thread in threads where launch == nil && thread.isWorktree && ids.contains(thread.projectID) && !thread.isHidden {
      claims[Git.canonicalPath(thread.effectiveWorktreePath), default: []].append(thread.projectID)
    }
    // A change can be saved while this runs. Adding publishes the folder before its scope and
    // removing does both under this lock, so read the names here or a new scope looks stale.
    var names = Set<String>()
    var state = try locked { state in
      names = Set(try libraryFolder.names().filter { !SkillFiles.skip($0) })
      if launch == nil, !state.scopes.isEmpty || !state.copies.isEmpty {
        let owners = Self.owners(projects: projects, paths: paths, claims: claims,
          previous: state.owners.filter { complete ? ids.contains($0.value) : !removed.contains($0.value) }, complete: complete)
        if owners != state.owners {
          state.owners = owners
          try save(state)
        }
      }
      if launch == nil, complete || !removed.isEmpty {
        let previous = state.scopes
        state.scopes = state.scopes.filter { names.contains($0.key) }
        for name in state.scopes.keys {
          if complete { state.scopes[name]?.projects.formIntersection(ids) }
          else { state.scopes[name]?.projects.subtract(removed) }
        }
        if previous != state.scopes { try save(state) }
      }
      return state
    }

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
      // Git keeps the capitals a folder had when it was added.
      for i in list.indices where !list[i].isBare { list[i].path = Git.canonicalPath(list[i].path) }
      trees[git.common] = list
      return list
    }
    if let launch {
      let main = paths[launch.projectID] ?? launch.cwd
      var path = launch.isWorktree ? launch.effectiveWorktreePath : main
      if !launch.isWorktree, Git.canonicalPath(launch.cwd) != main, let top = Git.topLevel(launch.cwd),
        top != Git.topLevel(main) { path = top }
      path = Git.canonicalPath(path)
      // The folder keeps the skills the last refresh gave it, not those of whoever starts here.
      let owner = state.owners[path] ?? launch.projectID
      ids.insert(owner)
      locations[path] = owner
      state = try relocate(to: [path])
    } else {
      for (path, projects) in claims { locations[path] = state.owners[path] ?? projects[0] }
      for project in projects {
        guard let path = paths[project.id] else { continue }
        if !state.scopes.isEmpty || !state.removed.isEmpty || state.copies.contains(where: { $0.project == project.id }),
          let git = try? checkout(path).git {
          let managed = Git.canonicalPath(Git.worktreeFolder(repo: project.path, root: worktreeRoot)) + "/"
          for tree in siblings(git) where tree.path.hasPrefix(managed) && !tree.isPrunable {
            if locations[tree.path] == nil { locations[tree.path] = project.id }
          }
        }
        locations[path] = project.id
      }
      // Git reports the new path after `git worktree move`. That brings in a worktree outside
      // Walrus's own folder too, but only one that already holds a copy.
      state = try relocate(to: Set(locations.keys).union(trees.values.joined().filter { !$0.isBare }.map(\.path)))
      for copy in state.copies where locations[copy.path] == nil && (complete || ids.contains(copy.project) || removed.contains(copy.project)) {
        locations[copy.path] = copy.project
      }
    }

    if launch == nil {
      for (path, layout) in state.layouts where locations[path] == nil && (complete || removed.contains(layout.project)) {
        locations[path] = layout.project
      }
    }
    var rows = [UUID: [SkillRow]]()
    let all = names.union(state.copies.map(\.name)).union(state.outputs.keys)
      .union(state.saved.map(\.name)).union(state.removed.keys)
    let ordered = locations.sorted { $0.key < $1.key }
    for name in all.sorted() {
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
      var conflicts = [String: SkillIssue]()
      var reviewed = Set<String>()
      var withdraw = [String: SkillGit]()
      let previous = state.copies.filter { $0.name == name }
      func key(_ git: SkillGit) -> String { git.common + "\0" + git.prefix }
      func receipt(_ state: SkillState, _ path: String) -> SkillCopy? {
        state.copies.first { $0.name == name && $0.path == path }
      }
      func precedence(_ checkout: SkillCheckout) -> String {
        "An existing skill takes precedence." + (checkout.resembles(name, original: item?.contents, previous: previous)
          ? " Its files match, but Walrus can’t tell whether it put them there. Delete that folder to use Walrus’s copy." : "")
      }
      func note(_ issue: SkillIssue, _ id: UUID) {
        if !issues[id, default: []].contains(where: { $0.id == issue.id }) {
          issues[id, default: []].append(issue)
        }
      }
      // Only a positive finding about this name can pause other checkouts.
      // Never hold two checkout locks, or a settings lock during Git or a scan.
      func collision(_ git: SkillGit) throws -> SkillIssue? {
        let group = key(git)
        guard reviewed.insert(group).inserted else { return conflicts[group] }
        let list = siblings(git)
        guard !list.isEmpty else { throw SkillProblem("Couldn’t check the other worktrees.") }
        for tree in list where !tree.isBare {
          let path = git.prefix.isEmpty ? tree.path : tree.path + "/" + String(git.prefix.dropLast())
          guard FileManager.default.fileExists(atPath: path) else { continue }
          do {
            let fast = launch != nil && path != git.path
            let other = try fast ? SkillCheckout(path, inspect: false) : checkout(path)
            guard fast || other.git?.common == git.common else { continue }
            let tracked = try other.git?.tracked(name, shared: other.shared()) == true
            var current = receipt(state, path) ?? SkillCopy(project: UUID(), path: path, name: name)
            var foreign = false
            if !tracked, try !other.recognize(&current, previous: previous) {
              foreign = try checkoutLock(path) {
                let latest = try locked { $0 }
                var fresh = receipt(latest, path) ?? SkillCopy(project: current.project, path: path, name: name)
                return try !other.recognize(&fresh, previous: previous)
              }
            }
            if tracked || foreign {
              // The rules must not hide it, also when the record that asked for them is lost.
              if foreign { withdraw[group] = git }
              let message = tracked ? "Git already tracks this skill." : precedence(other)
              conflicts[group] = SkillIssue(path, message + " Walrus pauses this name across the repository.")
              break
            }
          } catch {
            // A sibling can still be creating its parents. Diagnose any
            // persistent obstruction under that checkout's lock below.
            continue
          }
        }
        return conflicts[group]
      }

      if SkillImport.valid(name), !state.unreadable(name), scope != nil || !names.contains(name) {
        for (path, id) in ordered {
          let enabled = ids.contains(id) && scope?.enabled(id) == true
          let recorded = receipt(state, path)
          guard recorded != nil || enabled || (scope != nil || state.removed[name] != nil)
            && (try? SkillCheckout(path, inspect: false).parent(".agents", create: false)?.info(name)) != nil else { continue }
          do {
            if Git.removalPending(path) { continue }
            guard FileManager.default.fileExists(atPath: path) else {
              if let old = recorded, let common = old.common, Self.removed(old, from: trees[common] ?? []) {
                try checkoutLock(path) {
                  // Old generations had a rule of their own in the shared file.
                  if let id = state.layouts[path]?.history, let metadata = try? SkillFolder(common) {
                    let git = SkillGit(path: path, common: common, prefix: old.prefix ?? "", metadata: metadata)
                    _ = try withLock("skills-exclude.lock") {
                      try git.exclude(".agents/.walrus-" + id.uuidString, enabled: false, history: true)
                    }
                  }
                  state = try locked { latest in
                    latest.copies.removeAll { $0 == old }
                    latest.layouts[path] = nil
                    try save(latest)
                    return latest
                  }
                }
                if let metadata = try? SkillFolder(common) {
                  let git = SkillGit(path: path, common: common, prefix: old.prefix ?? "", metadata: metadata)
                  withdraw[key(git)] = git
                }
              }
              continue
            }
            let target = try checkout(path)
            if Self.waits(path, target.git) { continue }
            if enabled, let main = paths[id], main != path {
              guard let git = target.git, try checkout(main).git?.common == git.common else {
                throw SkillProblem("This worktree no longer belongs to the project.")
              }
            }
            let conflict = try target.git.flatMap { try collision($0) }
            if let conflict, enabled {
              note(conflict, id)
              if launch != nil { continue }
            }
            if enabled && problem != nil && conflict == nil { continue }
            let desired = enabled && conflict == nil ? item?.contents : nil
            try checkoutLock(path) {
              state = try locked { $0 }
              guard state.scopes[name] == scope, !state.unreadable(name), !Self.waits(path, target.git) else { return }
              var existing = receipt(state, path)
              var current = existing ?? SkillCopy(project: id, path: path, name: name)
              if enabled { current.project = id }
              let tracked = try target.git?.tracked(name, shared: target.shared(), removing: desired == nil) == true
              if !tracked {
                let ours = try target.recognize(&current, previous: previous)
                // Git checkouts were told by `collision`. A plain folder has no siblings to check.
                if !ours && desired != nil { throw SkillProblem(precedence(target)) }
                if !ours && existing == nil { return }
              }
              if desired == nil && existing == nil && current.copy == nil { return }
              if let git = target.git, desired == nil { withdraw[key(git)] = git }
              func record(_ next: SkillCopy?) throws {
                guard existing != next else { return }
                let additions = (next?.output ?? []).compactMap { location -> SavedSkill? in
                  guard let folder = try? SkillFolder(location) else { return nil }
                  var info = stat()
                  guard fstat(folder.fd, &info) == 0 else { return nil }
                  return SavedSkill(name: name, project: next?.project ?? id, checkout: path, location: location,
                    edited: next?.editPaths?.contains(location) == true, stamp: SkillStamp(info, hash: "", files: [:]))
                }
                try locked { latest in
                  // Save a completed filesystem step even if the user toggled
                  // the scope during it. The queued refresh needs its receipt.
                  guard receipt(latest, path) == existing,
                    existing != nil || next == nil || latest.scopes[name] == scope
                  else { throw SkillProblem("The skill changed. Try again.") }
                  latest.copies.removeAll { $0.name == name && $0.path == path }
                  if let next { latest.copies.append(next) }
                  for saved in additions where !latest.saved.contains(saved) { latest.saved.append(saved) }
                  try save(latest)
                  state = latest
                  existing = next
                }
              }
              let restore = Array(state.saved.filter { $0.checkout == path && $0.name == name && !$0.edited && $0.removal == nil }.reversed())
              do {
                if let issue = try target.reconcile(&current, desired: desired, store: self, restoring: restore, save: record),
                  issue.edit != nil || conflict == nil { note(issue, id) }
                if desired == nil && current.retired?.isEmpty != false {
                  if let git = target.git {
                    current.common = git.common
                    current.prefix = git.prefix
                    current.withdrawn = true
                    try record(current)
                  } else { try record(nil) }
                }
                if desired != nil, !restore.isEmpty, let parent = try target.parent(".agents", create: false),
                  let live = try? SkillFolder(name, in: parent.fd) {
                  let cleared = restore.filter { (try? $0.restored(to: live)) == true }
                  if !cleared.isEmpty {
                    state = try locked { latest in
                      latest.saved.removeAll { cleared.contains($0) }
                      try save(latest)
                      return latest
                    }
                  }
                }
              } catch {
                if current.copy == nil && current.link == nil && current.pending == nil && current.staging == nil
                  && current.retired?.isEmpty != false {
                  try record(nil)
                  if let git = target.git { withdraw[key(git)] = git }
                }
                throw error
              }
            }
          } catch { note(SkillIssue(path, error.localizedDescription), id) }
        }
      }
      // Publication saves intent before acquiring the exclude lock. A new
      // placement either has a receipt here, or must re-add the rules first.
      if launch == nil {
        for git in withdraw.values {
          let list = trees[git.common] ?? []
          guard !list.isEmpty else { continue }
          let unrecorded = list.contains { tree in
            guard !tree.isBare else { return false }
            let path = git.prefix.isEmpty ? tree.path : tree.path + "/" + String(git.prefix.dropLast())
            guard let other = try? checkout(path), other.git?.common == git.common,
              (try? other.git?.tracked(name, shared: other.shared())) != true else { return false }
            var match = SkillCopy(project: UUID(), path: path, name: name)
            _ = try? other.recognize(&match, previous: previous)
            return match.copy != nil
          }
          func belongs(_ copy: SkillCopy) -> Bool {
            copy.name == name && copy.common == git.common && copy.prefix == git.prefix
          }
          do {
            try withLock("skills-exclude.lock") {
              let needed = try locked { latest in
                // A checkout that is away can't keep the user's own skill hidden here. Its copy
                // is withdrawn once it is back.
                // Nor can a record that has nothing left at these paths.
                latest.copies.contains { belongs($0) && $0.withdrawn != true
                  && ($0.copy != nil || $0.link != nil || $0.pending != nil)
                  && (conflicts[key(git)] == nil || access($0.path, F_OK) == 0) }
              }
              if !unrecorded && !needed { try git.exclude(name, enabled: false) }
              state = try locked { latest in
                let count = latest.copies.count
                latest.copies.removeAll { belongs($0) && $0.withdrawn == true && $0.copy == nil &&
                  $0.link == nil && $0.staging == nil && $0.retired == nil }
                if count != latest.copies.count { try save(latest) }
                return latest
              }
            }
          } catch {
            if let id = locations[git.path] { note(SkillIssue(git.path, error.localizedDescription), id) }
          }
        }
      }
      if launch == nil, complete, let pending = state.removed[name], issues.isEmpty,
        !state.copies.contains(where: { $0.name == name }) {
        try locked { latest in
          if latest.removed[name] == pending {
            latest.removed[name] = nil
            try save(latest)
          }
        }
      }
      for project in projects {
        let outputs = state.saved.filter { $0.name == name && ($0.project == project.id ||
          ($0.edited && complete && !ids.contains($0.project))) }
        var row = SkillRow(name, url: url, summary: item?.summary ?? "", hash: hash, scope: scope)
        row.issues = launch == nil ? issues[project.id] ?? [] : issues.values.flatMap { $0 }
        if let problem { row.issues.append(SkillIssue(url.path, problem)) }
        if let scope, let message = scope.visibility(project, projects: projects) {
          row.issues.append(SkillIssue(project.path, message))
        }
        for output in outputs {
          guard let (message, folder) = output.status() else { continue }
          var digest: String?
          if let folder {
            if output.edited { digest = (try? SkillFiles.edited(folder, placed: nil).hash) ?? "unreadable" }
            else if (try? SkillFiles.meaningful(folder)) == false { continue }
          }
          row.issues.append(SkillIssue(output.location, message, edit: digest, output: true))
        }
        // Old output records didn't contain a project. Keep them accessible
        // without multiplying the row across the sidebar.
        if project.id == projects.first?.id {
          for path in state.outputs[name] ?? [] where FileManager.default.fileExists(atPath: path) {
            row.issues.append(SkillIssue(path, "Saved files from this skill", output: true))
          }
        }
        if names.contains(name) || !row.issues.isEmpty { rows[project.id, default: []].append(row) }
      }
    }
    var warnings = [UUID: String]()
    for (path, id) in ordered {
      guard !state.copies.isEmpty || state.layouts[path] != nil, !Git.removalPending(path),
        let target = try? checkout(path), !Self.waits(path, target.git) else { continue }
      var main: String?
      if let git = target.git, git.prefix.isEmpty, let first = siblings(git).first,
        !first.isBare, first.path != path { main = first.path }
      if main == nil && state.layouts[path] == nil { continue }
      do {
        let warning = try checkoutLock(path) { () -> String? in
          if Self.waits(path, target.git) { return nil }
          let known = try locked { latest in
            Set(latest.copies.filter { $0.path == main && ($0.copy != nil || $0.link != nil) }.map(\.name))
          }
          return try finishLayout(target, project: id, main: main, active: ids.contains(id), known: known)
        }
        if let warning { warnings[id] = warning }
      } catch { warnings[id] = "Check the skill folders. " + error.localizedDescription }
    }
    // Old copies whose record is lost would otherwise be seen by nobody but Git.
    for (path, id) in ordered where launch == nil && ids.contains(id) {
      guard let agents = try? SkillFolder(path + "/.agents"), let names = try? agents.names() else { continue }
      let history = try locked { $0.layouts[path]?.history.map { ".walrus-" + $0.uuidString } }
      for name in names where Self.isHistory(name) && name != history {
        let url = URL(fileURLWithPath: path + "/.agents/" + name, isDirectory: true)
        var row = SkillRow("Old skill copies", url: url, source: "Project · .agents")
        row.issues = [SkillIssue(url.path, "Walrus no longer keeps track of these. Delete the folder if you don’t need them")]
        rows[id, default: []].append(row)
      }
    }
    for project in projects {
      if state.partial && (state.uncertain(paths[project.id] ?? "") || names.contains(where: state.unreadable)) {
        warnings[project.id] = "Some skill settings couldn’t be read. Choose projects again for any affected skill."
      }
      if let warning = warnings[project.id] { warn(project.id, warning) }
      else { clearWarning(project.id) }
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

  /// Folders more than one project could claim. A project's own root always wins. A worktree
  /// with chats from several keeps the project it had, so a launch can't change its skills.
  private static func owners(projects: [Project], paths: [UUID: String], claims: [String: [UUID]],
    previous: [String: UUID], complete: Bool) -> [String: UUID] {
    var owners = complete ? [:] : previous
    for (path, ids) in claims where Set(ids).count > 1 {
      owners[path] = previous[path].flatMap { ids.contains($0) ? $0 : nil } ?? ids[0]
    }
    for project in projects { if let path = paths[project.id] { owners[path] = project.id } }
    return owners
  }

  /// Git has dropped the worktree and its folder is gone, so nothing is left to hide there. A
  /// chat that still names it can be restored: that places the skill and its rules again.
  /// A disk that isn't mounted, or a removal that can still be undone, isn't an answer.
  private static func removed(_ copy: SkillCopy, from trees: [GitWorktree]) -> Bool {
    let path = copy.path, prefix = copy.prefix ?? ""
    let root = prefix.isEmpty ? path : String(path.dropLast(prefix.count))
    guard !trees.isEmpty, !Git.removalPending(root), !Git.removalSetAside(root), access(path, F_OK) != 0, errno == ENOENT else { return false }
    // A project below the root of a checkout that is still there: only its own folder went.
    if !prefix.isEmpty, access(root, F_OK) == 0 { return true }
    guard !trees.contains(where: { $0.path == root }) else { return false }
    let parts = path.split(separator: "/")
    return parts.first != "Volumes" || parts.count < 2 || access("/Volumes/" + parts[1], F_OK) == 0
  }

  /// A removal or a recreate of this checkout was cut off. Recovery tells its files from someone
  /// else's by comparing them, so nothing may be added or taken away before it is done. The
  /// refresh after that catches up.
  private static func waits(_ path: String, _ git: SkillGit?) -> Bool {
    let prefix = git?.prefix ?? ""
    return Git.removalPending(prefix.isEmpty ? path : String(path.dropLast(prefix.count)))
  }

  /// The name of a folder for replaced copies. Nobody else makes one like it.
  static func isHistory(_ name: String) -> Bool {
    name.hasPrefix(".walrus-") && UUID(uuidString: String(name.dropFirst(8))) != nil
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
          return receipt.match(info) != .other || receipt.link.map { $0.match(info) != .other } == true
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
