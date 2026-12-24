import Foundation

/// Files in a working directory (tracked + untracked, respecting .gitignore when in a repo).
/// Synchronous: call off the main thread.
public enum FileIndex {
  /// The files plus, when the listing failed, a short reason. An empty `files` with a nil
  /// `error` is a genuinely empty folder; views show the error instead of an unexplained blank.
  public struct Listing: Equatable, Sendable {
    public var files: [String]
    public var error: String?
    public init(files: [String], error: String? = nil) {
      self.files = files
      self.error = error
    }
  }

  /// `git ls-files` on a huge monorepo can take well over 10 s the first time (cold cache), and
  /// the index is the only source of truth inside a repository (see below), so give it room
  /// before reporting a timeout.
  public static let listTimeout: TimeInterval = 30

  public static func list(cwd: String, limit: Int = 20000) -> [String] {
    listing(cwd: cwd, limit: limit).files
  }

  public static func listing(cwd: String, limit: Int = 20000, timeout: TimeInterval = listTimeout) -> Listing {
    guard limit > 0 else { return Listing(files: []) }
    let r = Shell.run(["git", "-C", cwd, "ls-files", "-z", "-co", "--exclude-standard"], timeout: timeout)
    if r.ok {
      return Listing(files: r.stdout.utf8.split(separator: 0, maxSplits: limit).prefix(limit)
        .map { String(decoding: $0, as: UTF8.self) })
    }
    /// git failing inside a repository (a timeout on a huge tree, a broken index) must not fall
    /// back to a walk: it knows no `.gitignore` and would list ignored files such as `.env`.
    /// Same rule as `FileContentSearch`. Say why the list is empty instead.
    if FileContentSearch.isRepository(cwd) { return Listing(files: [], error: failureMessage(r)) }
    // Outside a repository, skip hidden and expensive directories.
    var out: [String] = []
    let skip = skippedDirectories
    let base = URL(fileURLWithPath: cwd)
    guard let e = FileManager.default.enumerator(
      at: base, includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles, .producesRelativePathURLs])
    else { return Listing(files: []) }
    for case let url as URL in e {
      if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
      out.append(url.relativePath)
      if out.count >= limit { break }
    }
    return Listing(files: out)
  }

  /// One line for a failed `git ls-files`: a timeout, or the first line git printed.
  package static func failureMessage(_ r: Shell.Result) -> String {
    if r.status == 124 { return "Listing files timed out" }
    let first = r.stderr.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    return "Couldn't list files: " + (first ?? "git exited with status \(r.status)")
  }

  /// Directories not worth walking outside a repository, where no ignore rules say so.
  package static let skippedDirectories: Set<String> = [
    ".git", "node_modules", ".build", "target", "build", "dist", ".venv",
  ]

  /// Simple fuzzy score (subsequence match, bonuses for basename / consecutive chars). nil = no match.
  public static func score(_ query: String, _ path: String) -> Int? {
    score(lowercaseQuery: query.lowercased(), path: path)
  }

  private static func score(lowercaseQuery: String, path: String) -> Int? {
    if lowercaseQuery.isEmpty { return 0 }
    var queryChars = lowercaseQuery.makeIterator()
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

  package struct Match: Equatable, Sendable {
    package let path: String
    package let score: Int
  }

  /// Keep only the best requested hits and one batch of candidates. Stable sorting
  /// preserves index order for ties, including when later batches score equally.
  package static func matches(_ paths: [String], query: String, limit: Int, showInitial: Bool = false) -> [Match] {
    guard limit > 0 else { return [] }
    if query.isEmpty { return showInitial ? paths.prefix(limit).map { Match(path: $0, score: 0) } : [] }
    let lowercase = query.lowercased()
    var best: [Match] = []
    var cutoff: Int?
    for (i, path) in paths.enumerated() {
      if i.isMultiple(of: 64), Task.isCancelled { return [] }
      guard let score = score(lowercaseQuery: lowercase, path: path),
        cutoff.map({ score > $0 }) ?? true else { continue }
      best.append(Match(path: path, score: score))
      if best.count - limit >= limit {
        best.sort { $0.score > $1.score }
        best.removeLast(best.count - limit)
        cutoff = best.last?.score
      }
    }
    return Array(best.sorted { $0.score > $1.score }.prefix(limit))
  }
}
