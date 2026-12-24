import Foundation

/// A directory tree built from flat relative paths (from FileIndex.list).
public struct FileNode: Identifiable, Equatable, Sendable {
  public var name: String
  public var path: String  // relative to root, no trailing slash
  public let isDir: Bool
  public let children: [FileNode]
  /// Count once when building the tree off the main thread, even for collapsed folders.
  public let fileCount: Int
  public var id: String { path }
  public init(name: String, path: String, isDir: Bool, children: [FileNode] = []) {
    self.name = name
    self.path = path
    self.isDir = isDir
    self.children = children
    fileCount = isDir ? children.reduce(0) { $0 + $1.fileCount } : 1
  }
}

public enum FileTree {
  /// POSIX separates components at every slash, including one followed by a combining mark.
  public static func components(_ path: String) -> [String] {
    path.unicodeScalars.split(separator: "/").map(String.init)
  }

  /// Build a sorted tree (directories first, then case-insensitive name order).
  public static func build(_ paths: [String]) -> [FileNode] {
    final class Box {
      var dirs: [String: Box] = [:]
      // Unmerged paths can occur once per git stage. A row needs a unique path.
      var files = Set<String>()
    }
    let root = Box()
    for p in paths {
      let parts = components(p)
      guard !parts.isEmpty else { continue }
      var cur = root
      for d in parts.dropLast() {
        let n = cur.dirs[d] ?? Box()
        cur.dirs[d] = n
        cur = n
      }
      cur.files.insert(parts.last!)
    }
    func make(_ b: Box, prefix: String) -> [FileNode] {
      let dirs = b.dirs.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        .map { name -> FileNode in
          let path = prefix + name
          return FileNode(name: name, path: path, isDir: true, children: make(b.dirs[name]!, prefix: path + "/"))
        }
      let files = b.files.filter { b.dirs[$0] == nil }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        .map { FileNode(name: $0, path: prefix + $0, isDir: false) }
      return dirs + files
    }
    return make(root, prefix: "")
  }

  /// Flatten visible rows given the expanded directory set. Returns (node, depth).
  public static func visibleRows(_ nodes: [FileNode], expanded: Set<String>) -> [(node: FileNode, depth: Int)] {
    var out: [(FileNode, Int)] = []
    func walk(_ ns: [FileNode], _ d: Int) {
      for n in ns {
        out.append((n, d))
        if n.isDir, expanded.contains(n.path) { walk(n.children, d + 1) }
      }
    }
    walk(nodes, 0)
    return out
  }

  /// Fuzzy-filter paths with FileIndex.score, best first.
  public static func filter(_ paths: [String], query: String, limit: Int = 200) -> [String] {
    FileIndex.matches(paths, query: query, limit: limit).map(\.path)
  }

  /// Ancestor directories of `path` ("a/b/c.txt" -> ["a", "a/b"]).
  public static func ancestors(_ path: String) -> [String] {
    let parts = components(path).dropLast()
    var out: [String] = []
    var cur = ""
    for p in parts {
      cur += (cur.isEmpty ? "" : "/") + p
      out.append(cur)
    }
    return out
  }

  /// Git status letter per file path, plus "M" propagated to ancestor dirs.
  public static func badges(_ changes: [GitFileChange]) -> [String: Character] {
    var res: [String: Character] = [:]
    for c in changes {
      let letter: Character = c.status == "?" ? "?" : (c.status == "A" ? "A" : "M")
      if res[c.path] == nil || letter == "M" { res[c.path] = letter }
      for a in ancestors(c.path) where res[a] == nil { res[a] = "•" }
    }
    return res
  }
}
