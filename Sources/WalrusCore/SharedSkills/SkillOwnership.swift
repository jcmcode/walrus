import Foundation

/// The only proof that a skill folder is Walrus's: the record has the identity (`SkillStamp`) of
/// this very folder, either at this path or in a checkout that moved here
/// as a whole. A withdrawn copy leaves the record, so putting one back proves nothing.
///
/// Matching files, a record for the path, a rule in info/exclude or a missing old path are not
/// proof. The user can write, download, copy, back up or move the same files. Such a folder and
/// its links are the user's: never moved, replaced, hidden from Git, left out of a snapshot or
/// treated as saved elsewhere. At worst a copy of Walrus's stays behind, where Git and the
/// Skills list show it.
extension SkillCopy {
  func relocated(to path: String) -> SkillCopy {
    func follow(_ parent: String) -> String {
      parent.hasPrefix(self.path + "/") ? path + parent.dropFirst(self.path.count) : parent
    }
    var next = self
    next.path = path
    next.stageParent = stageParent.map(follow)
    next.linkStage = linkStage.map { LinkStage(parent: follow($0.parent), id: $0.id) }
    next.retired = retired?.map { old in
      var old = old
      old.parent = follow(old.parent)
      return old
    }
    // Git's folder can have moved along. The next update writes it again.
    next.common = common.map(follow)
    return next
  }

  func match(_ info: stat) -> SkillStamp.Match {
    let found = [copy, pending].compactMap { $0?.match(info) }
    return found.contains(.same) ? .same : found.contains(.unsure) ? .unsure : .other
  }
  func owns(_ info: stat) -> Bool { match(info) == .same }

  /// `info` is the folder this record placed, and `checkout`, now somewhere else, is the one it
  /// was placed in. A folder the user moved into another checkout is theirs.
  func moved(_ info: stat, name: String, to checkout: SkillFolder) -> SkillStamp.Match {
    var current = stat()
    guard name == self.name, match(info) != .other, fstat(checkout.fd, &current) == 0,
      let place = root?.match(current), place != .other, !stays(current) else { return .other }
    return place == .same && owns(info) ? .same : .unsure
  }

  /// A cloned disk has the same IDs. While the recorded checkout is mounted as well, on a
  /// device of its own, the other one is a duplicate and not a move.
  func stays(_ other: stat) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && info.st_dev != other.st_dev && root?.match(info) == .same
  }
}

extension SkillStore {
  /// Lets records follow a checkout that moved or was renamed, also when a link or another folder
  /// answers at its old path. The folder's identity is the proof, and nothing on disk changes.
  func relocate(to paths: Set<String>) throws -> SkillState {
    struct Key: Hashable { let inode: UInt64, seconds: Int, nanos: Int }
    var folders: [Key: (path: String, info: Darwin.stat)] = [:]
    for path in paths {
      var info = stat()
      if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { 
        folders[Key(inode: info.st_ino, seconds: info.st_birthtimespec.tv_sec, nanos: info.st_birthtimespec.tv_nsec)] = (path, info)
      }
    }
    return try locked { state in
      var moves = [String: String]()
      for copy in state.copies {
        guard let root = copy.root, let now = folders[Key(inode: root.inode, seconds: root.seconds, nanos: root.nanos)],
          now.path != copy.path, root.owns(now.info), !copy.stays(now.info),
          !state.copies.contains(where: { $0.path == now.path && $0.name == copy.name && $0.copy != nil }) else { continue }
        state.copies.removeAll { $0 == copy || ($0.path == now.path && $0.name == copy.name) }
        state.copies.append(copy.relocated(to: now.path))
        moves[copy.path] = now.path
      }
      guard !moves.isEmpty else { return state }
      for (old, new) in moves where state.layouts[new] == nil { state.layouts[new] = state.layouts.removeValue(forKey: old) }
      try save(state)
      return state
    }
  }

  /// Which of Walrus's own `paths` (from `managed`) hold something Walrus didn't place, such as
  /// an edit or a script's output. Leaving those out has to be said.
  func changed(_ paths: [String], in top: String) throws -> [String] {
    let state = try locked { $0 }
    return try paths.filter { path in
      let (parent, name) = try SkillFolder(Git.canonicalPath(top)).parent(of: path)
      guard let info = try parent.info(name), info.st_mode & S_IFMT == S_IFDIR else { return false }
      func differs(_ folder: SkillFolder, _ stamp: SkillStamp?, live: SkillFolder? = nil) throws -> Bool {
        guard let files = stamp?.files else { return true }
        let found = try SkillFiles.leftovers(folder, placed: files, live: live)
        return found.changed || !found.extra.isEmpty
      }
      let folder = try SkillFolder(name, in: parent.fd)
      guard name.hasPrefix(".walrus-") else {
        let record = state.copies.first { $0.owns(info) }
        return try differs(folder, record?.pending?.owns(info) == true ? record?.pending : record?.copy)
      }
      return try folder.names().contains { leaf in
        guard let old = try folder.info(leaf), old.st_mode & S_IFMT == S_IFDIR else { return !leaf.hasPrefix("walrus-link-") }
        let record = state.copies.first { $0.retired?.contains { $0.stamp.owns(old) } == true }
        let live = record.flatMap { try? SkillFolder("skills/" + $0.name, in: parent.fd) }
        return try differs(SkillFolder(leaf, in: folder.fd), record?.retired?.first { $0.stamp.owns(old) }?.stamp, live: live)
      }
    }
  }
}
