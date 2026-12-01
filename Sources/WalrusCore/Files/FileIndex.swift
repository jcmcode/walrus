import Foundation

/// Files in a working directory (tracked + untracked, respecting .gitignore when in a repo).
/// Synchronous: call off the main thread.
public enum FileIndex {
  public static func list(cwd: String, limit: Int = 20000) -> [String] {
    guard limit > 0 else { return [] }
    let r = Shell.run(["git", "-C", cwd, "ls-files", "-z", "-co", "--exclude-standard"], timeout: 10)
    if r.ok {
      return r.stdout.utf8.split(separator: 0, maxSplits: limit).prefix(limit)
        .map { String(decoding: $0, as: UTF8.self) }
    }
    // Outside a repository, skip hidden and expensive directories.
    var out: [String] = []
    let skip: Set<String> = [".git", "node_modules", ".build", "target", "build", "dist", ".venv"]
    let base = URL(fileURLWithPath: cwd)
    guard let e = FileManager.default.enumerator(
      at: base, includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles, .producesRelativePathURLs])
    else { return [] }
    for case let url as URL in e {
      if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
      out.append(url.relativePath)
      if out.count >= limit { break }
    }
    return out
  }

  /// Simple fuzzy score (subsequence match, bonuses for basename / consecutive chars). nil = no match.
  public static func score(_ query: String, _ path: String) -> Int? {
    if query.isEmpty { return 0 }
    var queryChars = query.lowercased().makeIterator()
    var wanted = queryChars.next()
    var score = 0, basenameBonus = 0, last = -2, length = 0
    for c in path.lowercased() {
      if c == "/" { basenameBonus = 0 }
      if c == wanted {
        score += 1 + (length == last + 1 ? 3 : 0)
        if c != "/" { basenameBonus += 2 }
        last = length
        wanted = queryChars.next()
      }
      length += 1
    }
    return wanted == nil ? score + basenameBonus - length / 20 : nil
  }
}
