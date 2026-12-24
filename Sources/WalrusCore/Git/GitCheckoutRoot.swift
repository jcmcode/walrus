import Foundation

extension Git {
  /// The checkout of `repo`'s repository that `path` (a file or folder) is in: the main one or a
  /// linked worktree, wherever it is, one inside another checkout included. Nil when it is in none.
  ///
  /// Read from the `.git` entries on the way up, without running git: menus ask this. A
  /// submodule's or an unrelated nested repository's entry leads somewhere else and is passed by.
  package static func checkoutRoot(of path: String, in repo: String) -> String? {
    guard let home = nearestGit(from: canonicalPath(repo), where: { _ in true })?.common else { return nil }
    return nearestGit(from: canonicalPath(path)) { $0 == home }?.root
  }

  private static func nearestGit(from path: String, where wanted: (String) -> Bool) -> (root: String, common: String)? {
    var folder = path
    while true {
      if let common = commonDirectory(ofCheckout: folder), wanted(common) { return (folder, common) }
      guard folder != "/", !folder.isEmpty else { return nil }
      folder = (folder as NSString).deletingLastPathComponent
    }
  }

  /// The repository a checkout's `.git` belongs to: itself, or for a linked worktree the one its
  /// `commondir` names. Nil without a `.git`.
  private static func commonDirectory(ofCheckout folder: String) -> String? {
    let entry = (folder as NSString).appendingPathComponent(".git")
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: entry, isDirectory: &isFolder) else { return nil }
    if isFolder.boolValue { return canonicalPath(entry) }
    func path(_ text: String, in base: String) -> String {
      let name = text.trimmingCharacters(in: .newlines)
      return canonicalPath(name.hasPrefix("/") ? name : (base as NSString).appendingPathComponent(name))
    }
    guard let link = try? String(contentsOfFile: entry, encoding: .utf8), link.hasPrefix("gitdir: ") else { return nil }
    let directory = path(String(link.dropFirst(8)), in: folder)
    let common = try? String(contentsOfFile: (directory as NSString).appendingPathComponent("commondir"), encoding: .utf8)
    return common.map { path($0, in: directory) } ?? directory
  }
}
