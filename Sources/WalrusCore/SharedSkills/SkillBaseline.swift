import Foundation

extension SkillStore {
  /// The skill folders and links among `added` that Walrus put there, relative to `top`.
  ///
  /// `added` is what Git would newly commit from this working tree and `tracked` what it already
  /// has. Walrus's copies are meant to be ignored, but a branch's own rules can show them, and
  /// a snapshot of "all changes" would then commit them for good. This doesn't rely on those
  /// rules or on a refresh having run. An edited copy still counts as Walrus's. A skill with
  /// tracked files, or that no record says Walrus put here, is the user's, whatever is in it.
  /// Throws when it can't tell.
  package func managed(_ added: [String], tracked: [String], in top: String) throws -> [String] {
    struct Root { let base, provider, name: String; let info: stat; let path: String }
    let top = Git.canonicalPath(top)
    var paths = [String: Int]()
    for file in added {
      let parts = file.components(separatedBy: "/")
      for i in parts.indices.dropLast() {
        let provider = parts[i].lowercased()
        if provider == ".agents", parts[i + 1].hasPrefix(".walrus-"), UUID(uuidString: String(parts[i + 1].dropFirst(8))) != nil {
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
    guard !paths.isEmpty else { return [] }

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
      if errno == ENOENT { return [] }
      throw skillIO("Skills")
    }
    let support = try SkillFolder(directory.path)
    if try support.info(stateURL.lastPathComponent) == nil {
      guard try !support.names().contains(where: { $0.hasPrefix("unreadable-skills-") }) else { throw Self.unsure(roots[0].path, lost: true) }
      return []
    }
    let state = try locked { $0 }

    var common: String??
    func repository() -> String? {
      if let common { return common }
      let found = (try? SkillGit.inspect(top))?.common
      common = found
      return found
    }
    /// By identity at the recorded place or in a checkout that moved. By contents only at the
    /// recorded place, for a copy that a stash or a backup brought back.
    func ownsCopy(_ base: String, _ name: String, _ info: stat) -> Bool {
      let here = state.copies.filter { $0.path == base && $0.name == name }
      if here.contains(where: { $0.copy?.owns(info) == true || $0.pending?.owns(info) == true })
        || state.copies.contains(where: { $0.moved(info, name: name, common: repository) }) { return true }
      guard info.st_mode & S_IFMT == S_IFDIR,
        let folder = try? SkillFolder(base + "/.agents/skills/" + name) else { return false }
      return here.compactMap(\.placed).contains { (try? SkillFiles.placed(in: folder, stamp: $0).hash) == $0.hash }
    }
    return try roots.filter { root in
      guard !state.uncertain(root.base, name: root.name) else { throw Self.unsure(root.path) }
      if root.name.hasPrefix(".walrus-") {
        let relative = ".agents/" + root.name
        if state.layouts.values.contains(where: { $0.folders[relative]?.owns(root.info) == true })
          || state.layouts[root.base]?.history.map({ ".walrus-" + $0.uuidString }) == root.name { return true }
        throw Self.unsure(root.path)
      }
      if root.provider == ".agents" { return ownsCopy(root.base, root.name, root.info) }
      if state.copies.contains(where: { $0.link?.owns(root.info) == true })
        || state.layouts.values.contains(where: { $0.links.values.contains { $0.owns(root.info) } }) { return true }
      guard root.info.st_mode & S_IFMT == S_IFLNK,
        (try? FileManager.default.destinationOfSymbolicLink(atPath: top + "/" + root.path)) == "../../.agents/skills/" + root.name,
        let agents = try? SkillFolder(root.base + "/.agents/skills"), let copy = try? agents.info(root.name) else { return false }
      return ownsCopy(root.base, root.name, copy)
    }.map(\.path)
  }

  /// A staged skill counts as the user's, so that always works. Lost settings start again with
  /// the next choice of projects.
  private static func unsure(_ path: String, lost: Bool = false) -> SkillProblem {
    SkillProblem((lost ? "Walrus couldn’t read its skill settings. " : "") + "Couldn’t tell whether Walrus or you put \(path) there. If it’s yours, stage it in Changes, then try again."
      + (lost ? " Otherwise, choose projects for your skills again." : ""))
  }
}
