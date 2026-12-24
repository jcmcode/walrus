import CryptoKit
import Foundation

/// What shows that Walrus put a skill folder where it is. The user can have written, downloaded
/// or copied the very same files, so matching contents only count together with one of these.
/// Without one the folder and its links are the user's: never moved, replaced, hidden from Git,
/// left out of a snapshot or treated as saved.
extension SkillCopy {
  /// The copy this record says is at its path. A stash or a backup brings it back with a new
  /// identity. Nil while the copy itself waits in staging: what is at the path then is new.
  var placed: SkillStamp? {
    guard let copy else { return nil }
    if let id = staging, let parent = stageParent ?? common,
      let info = try? SkillFolder(parent).info("walrus-skill-" + id.uuidString), copy.owns(info) { return nil }
    return copy
  }

  /// The folder Walrus made, in a checkout that was moved or renamed since. One the user moved
  /// out of a checkout that is still there is theirs, unless it stayed in the repository.
  func moved(_ info: stat, name: String, common: () -> String?) -> Bool {
    guard name == self.name, copy?.owns(info) == true || pending?.owns(info) == true else { return false }
    if access(path, F_OK) != 0 && errno == ENOENT { return true }
    guard let recorded = self.common else { return false }
    return recorded == common()
  }
}

/// An attribute on the folder itself, naming the place it was made for. It outlives the records
/// and comes back with a backup, but a copy somewhere else doesn't match it.
enum SkillMark {
  private static let key = "com.walrus.skill-copy"

  private static func value(_ checkout: String, _ name: String) -> [UInt8] {
    Array(SHA256.hash(data: Data((checkout + "/.agents/skills/" + name).utf8)))
  }

  /// Only a lost record needs it, so failing to write it is no reason to stop.
  static func set(_ folder: SkillFolder, _ checkout: String, _ name: String) {
    guard !matches(folder, checkout, name) else { return }
    let value = value(checkout, name)
    _ = fsetxattr(folder.fd, key, value, value.count, 0, 0)
  }

  static func matches(_ folder: SkillFolder, _ checkout: String, _ name: String) -> Bool {
    let value = value(checkout, name)
    var found = [UInt8](repeating: 0, count: value.count + 1)
    return fgetxattr(folder.fd, key, &found, found.count, 0, 0) == value.count && found.prefix(value.count).elementsEqual(value)
  }

  static func clear(_ folder: SkillFolder) { _ = fremovexattr(folder.fd, key, 0) }
}
