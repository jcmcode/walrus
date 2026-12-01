import Foundation

/// Files in a working directory (tracked + untracked, respecting .gitignore when in a repo).
/// Synchronous: call off the main thread.
public enum FileIndex {
  public static func list(cwd: String, limit: Int = 20000) -> [String] {
    let r = Shell.run(["git", "-C", cwd, "ls-files", "-co", "--exclude-standard"], timeout: 10)
    if r.ok {
      return Array(r.stdout.split(separator: "\n").map(String.init).prefix(limit))
    }
    // Not a repo: shallow walk, skipping heavy dirs.
    var out: [String] = []
    let skip: Set<String> = [".git", "node_modules", ".build", "target", "build", "dist", ".venv"]
    let base = URL(fileURLWithPath: cwd)
    guard let e = FileManager.default.enumerator(
      at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    else { return [] }
    for case let url as URL in e {
      if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
      out.append(String(url.path.dropFirst(base.path.count + 1)))
      if out.count >= limit { break }
    }
    return out
  }

  /// Simple fuzzy score (subsequence match, bonuses for basename / consecutive chars). nil = no match.
  public static func score(_ query: String, _ path: String) -> Int? {
    if query.isEmpty { return 0 }
    let q = Array(query.lowercased()), p = Array(path.lowercased())
    let baseStart = (path.lastIndex(of: "/").map { path.distance(from: path.startIndex, to: $0) + 1 }) ?? 0
    var qi = 0, score = 0, last = -2
    for (i, c) in p.enumerated() where qi < q.count && c == q[qi] {
      score += 1 + (i == last + 1 ? 3 : 0) + (i >= baseStart ? 2 : 0)
      last = i
      qi += 1
    }
    return qi == q.count ? score - p.count / 20 : nil
  }
}
