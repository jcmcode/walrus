import Foundation

extension SkillStore {
  /// The skill folders and links among `added` that Walrus put there, relative to `top`.
  ///
  /// `added` is what Git would newly commit from this working tree and `tracked` what it already
  /// has. Walrus's copies are meant to be ignored, but a branch's own rules can show them, and
  /// a snapshot of "all changes" would then commit them for good. This doesn't rely on those
  /// rules or on a refresh having run. An edited copy still counts as Walrus's. A skill with
  /// tracked files, or that no record proves is Walrus's, is the user's, whatever is in it.
  /// Throws when it can't tell.
  /// A recovery branch keeps a folder that only has a library skill's files (`savingAlike`), as
  /// nothing may be lost or hold up a removal. Any other snapshot asks, like `Git.stageAll`.
  package func managed(_ added: [String], tracked: [String], in top: String, savingAlike: Bool = false) throws -> [String] {
    let found = try claims(added, tracked: tracked, in: top)
    if let first = found.unclear.first ?? (savingAlike ? nil : found.alike.first) { throw Self.unsure(first, lost: found.lost) }
    return found.ours + found.leftovers
  }

  struct Claims {
    var ours = [String]()
    /// Something says a folder is Walrus's, but nothing proves it.
    var unclear = [String]()
    /// No more than the same files as a library skill. The user's, unless a record was lost.
    var alike = [String]()
    /// Old copies in `.agents/.walrus-*` that no record names. Never a skill of the user's, so
    /// they stop nothing, but nothing proves they may go either.
    var leftovers = [String]()
    var lost = false
  }

  func claims(_ added: [String], tracked: [String], in top: String) throws -> Claims {
    var result = Claims()
    struct Root { let base, provider, name: String; let info: stat; let path: String }
    let top = Git.canonicalPath(top)
    var paths = [String: Int]()
    for file in added {
      let parts = file.components(separatedBy: "/")
      for i in parts.indices.dropLast() {
        let provider = parts[i].lowercased()
        if provider == ".agents", Self.isHistory(parts[i + 1]) {
          paths[parts[...(i + 1)].joined(separator: "/")] = i
        } else if [".agents", ".claude"].contains(provider), parts[i + 1].lowercased() == "skills", i + 2 < parts.count {
          paths[parts[...(i + 2)].joined(separator: "/")] = i
        }
      }
    }
    let known = tracked.map { $0.lowercased() }
    paths = paths.filter { path, _ in
      let path = path.lowercased()
      return !known.contains { $0 == path || $0.hasPrefix(path + "/") }
    }
    guard !paths.isEmpty else { return result }

    // Look at the folders before the records: a copy is recorded before it is put in place.
    let roots = try paths.sorted { $0.key < $1.key }.map { path, depth in
      let parts = path.components(separatedBy: "/")
      let base = ([top] + parts[..<depth]).joined(separator: "/")
      let parent = try SkillFolder(([top] + parts.dropLast()).joined(separator: "/"))
      guard let info = try parent.info(parts[parts.count - 1]) else {
        throw SkillProblem("\(path) changed while it was being copied. Try again.")
      }
      return Root(base: base, provider: parts[depth].lowercased(), name: parts[parts.count - 1], info: info, path: path)
    }
    if access(directory.path, F_OK) != 0 {
      if errno == ENOENT { return result }
      throw skillIO("Skills")
    }
    let support = try SkillFolder(directory.path)
    let library = try? SkillFolder(self.library.path)
    func missing() throws -> Bool { try support.info(stateURL.lastPathComponent) == nil }
    var state = SkillState()
    // Reading settings that are damaged sets them aside.
    if try !missing() { do { state = try locked { $0 } } catch { guard try missing() else { throw error } } }
    if try missing() {
      // Without any records only the names can tell: a skill Walrus never had isn't its copy.
      result.lost = try support.names().contains { $0.hasPrefix("unreadable-skills-") }
      let earlier = (try? SkillFolder("previous-skills", in: support.fd).names()) ?? []
      result.leftovers = roots.filter { Self.isHistory($0.name) }.map(\.path)
      let known = roots.filter { root in
        !Self.isHistory(root.name) && ((try? library?.info(root.name)) != nil
          || earlier.contains { $0.count > 37 && $0.dropLast(37) == root.name.prefix(48) })
      }.map(\.path)
      if result.lost { result.unclear = known } else { result.alike = known }
      return result
    }

    enum Owner { case walrus, user, unclear, alike, leftover }
    /// Proof only (`SkillOwnership`). What looks like a copy that a stash or a backup brought
    /// back is said, not guessed. The next refresh gives it to the user.
    func owner(_ base: String, _ name: String, _ info: stat) -> Owner {
      let records = state.copies.filter { $0.name == name }, here = records.filter { $0.path == base }
      if here.contains(where: { $0.owns(info) }) { return .walrus }
      let moves = (try? SkillFolder(base)).map { checkout in records.map { $0.moved(info, name: name, to: checkout) } } ?? []
      if moves.contains(.same) { return .walrus }
      if moves.contains(.unsure) || here.contains(where: { $0.match(info) == .unsure }) { return .unclear }
      guard info.st_mode & S_IFMT == S_IFDIR,
        let folder = try? SkillFolder(base + "/.agents/skills/" + name) else { return .user }
      func matches(_ stamp: SkillStamp) -> Bool { (try? SkillFiles.placed(in: folder, stamp: stamp).hash) == stamp.hash }
      if here.compactMap(\.copy).contains(where: matches) { return .unclear }
      let original = library.flatMap { try? SkillFiles.scan(SkillFolder(name, in: $0.fd), importing: true) }
        .map { SkillStamp(info, hash: $0.hash, files: $0.manifest) }
      return ([original].compactMap { $0 } + records.compactMap(\.copy)).contains(where: matches) ? .alike : .user
    }
    func owner(of root: Root) -> Owner {
      if Self.isHistory(root.name) {
        let relative = ".agents/" + root.name
        return state.layouts.values.contains { $0.folders[relative]?.owns(root.info) == true }
          || state.layouts[root.base]?.history.map({ ".walrus-" + $0.uuidString }) == root.name ? .walrus : .leftover
      }
      if state.uncertain(root.base, name: root.name) { return .unclear }
      if root.provider == ".agents" { return owner(root.base, root.name, root.info) }
      let links = (state.copies.compactMap(\.link) + state.layouts.values.flatMap(\.links.values)).map { $0.match(root.info) }
      if links.contains(.same) { return .walrus }
      if links.contains(.unsure) { return .unclear }
      guard root.info.st_mode & S_IFMT == S_IFLNK,
        (try? FileManager.default.destinationOfSymbolicLink(atPath: top + "/" + root.path)) == "../../.agents/skills/" + root.name,
        let agents = try? SkillFolder(root.base + "/.agents/skills"), let copy = try? agents.info(root.name) else { return .user }
      return owner(root.base, root.name, copy)
    }
    for root in roots {
      switch owner(of: root) {
      case .walrus: result.ours.append(root.path)
      case .unclear: result.unclear.append(root.path)
      case .alike: result.alike.append(root.path)
      case .leftover: result.leftovers.append(root.path)
      case .user: break
      }
    }
    return result
  }

  /// A staged skill counts as the user's, so that always works. Lost settings start again with
  /// the next choice of projects.
  private static func unsure(_ path: String, lost: Bool = false) -> SkillProblem {
    SkillProblem((lost ? "Walrus couldn’t read its skill settings. " : "") + "Couldn’t tell whether Walrus or you put \(path) there. If it’s yours, stage it in Changes, then try again."
      + (lost ? " Otherwise, choose projects for your skills again." : ""))
  }
}
