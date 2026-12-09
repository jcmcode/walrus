import Foundation

/// A file mentioned in chat (tool-call target, markdown link, inline-code span) resolved to disk.
public struct FileReferenceTarget: Equatable, Sendable {
  /// Absolute, standardized path.
  public var absolutePath: String
  /// Path relative to the working directory, or nil if the file lives outside it.
  public var relativePath: String?
  /// 1-based line from a `:12`, `:12:3` or `#L12` suffix.
  public var line: Int?
}

public enum FileReference {
  /// Cheap lexical filter: could this string be a file path worth a `stat`?
  /// Rejects URLs, commands, flags, numbers and anything with whitespace.
  public static func isCandidate(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty, s.count <= 300 else { return false }
    if s.hasPrefix("file://") { return true }
    if s.contains("://") || s.hasPrefix("#") || s.hasPrefix("mailto:") { return false }
    if s.hasPrefix("-") || s.hasSuffix("/") { return false }
    let banned = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>|*?\"'`;(){}$=,"))
    if s.rangeOfCharacter(from: banned) != nil { return false }
    let (path, _) = splitLineSuffix(s)
    guard !path.isEmpty else { return false }
    if path.contains("/") { return path.contains(where: { $0.isLetter || $0.isNumber }) }
    // Bare name needs a real extension ("beach.html"), not "1.5" or "e.g."
    let name = path as NSString
    let ext = name.pathExtension
    return !ext.isEmpty && ext.count <= 8 && ext.allSatisfy({ $0.isLetter || $0.isNumber })
      && ext.contains(where: { $0.isLetter }) && !name.deletingPathExtension.isEmpty
  }

  /// Pure path resolution (no filesystem access): handles `file://`, `~`, relative paths,
  /// `..` and `:line` / `#L12` suffixes.
  public static func resolve(_ raw: String, cwd: String) -> FileReferenceTarget? {
    var s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty else { return nil }
    if s.hasPrefix("file://") {
      guard let u = URL(string: s), u.isFileURL else { return nil }
      s = u.path
    } else if s.contains("%"), let decoded = s.removingPercentEncoding {
      s = decoded
    }
    let (p, line) = splitLineSuffix(s)
    guard !p.isEmpty else { return nil }
    let path: String
    if p.hasPrefix("~") {
      path = (p as NSString).expandingTildeInPath
    } else if p.hasPrefix("/") {
      path = p
    } else {
      path = (cwd as NSString).appendingPathComponent(p)
    }
    let abs = URL(fileURLWithPath: path).standardizedFileURL.path
    let base = URL(fileURLWithPath: cwd).standardizedFileURL.path
    return FileReferenceTarget(absolutePath: abs, relativePath: relative(abs, to: base), line: line)
  }

  /// Resolve and verify the file exists (regular file, not a directory).
  public static func existing(_ raw: String, cwd: String) -> FileReferenceTarget? {
    guard isCandidate(raw), let t = resolve(raw, cwd: cwd) else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: t.absolutePath, isDirectory: &isDir), !isDir.boolValue
    else { return nil }
    return t
  }

  /// Raw strings in markdown that might be files: inline-code spans and link destinations.
  /// Fenced code blocks are skipped.
  public static func candidates(inMarkdown text: String) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    func add(_ s: String) {
      if isCandidate(s), seen.insert(s).inserted { out.append(s) }
    }
    var inFence = false
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
      let t = line.trimmingCharacters(in: .whitespaces)
      if t.hasPrefix("```") || t.hasPrefix("~~~") {
        inFence.toggle()
        continue
      }
      if inFence { continue }
      // inline code spans (single backticks)
      var cur = line.startIndex
      while let a = line[cur...].firstIndex(of: "`") {
        let after = line.index(after: a)
        guard after < line.endIndex, let b = line[after...].firstIndex(of: "`") else { break }
        add(String(line[after..<b]))
        cur = line.index(after: b)
      }
      // link destinations: ](dest)
      var rest = line[...]
      while let r = rest.range(of: "](") {
        let after = r.upperBound
        guard let close = rest[after...].firstIndex(of: ")") else { break }
        var dest = String(rest[after..<close])
        if let sp = dest.firstIndex(of: " ") { dest = String(dest[..<sp]) }  // `path "title"`
        add(dest.trimmingCharacters(in: CharacterSet(charactersIn: "<>")))
        rest = rest[close...]
      }
    }
    return out
  }

  public static func isMarkdown(_ path: String) -> Bool {
    ["md", "markdown", "mdown", "mkd"].contains((path as NSString).pathExtension.lowercased())
  }

  /// The 1-based line a reference names (`Foo.swift:120`, `Foo.swift#L120`), if any.
  /// For callers that already resolved the path and kept only the raw text.
  package static func line(of raw: String) -> Int? {
    splitLineSuffix(raw.trimmingCharacters(in: .whitespaces)).1
  }

  // MARK: Helpers

  static func splitLineSuffix(_ s: String) -> (String, Int?) {
    var s = s
    if let h = s.range(of: "#L", options: .backwards),
      let n = Int(s[h.upperBound...].prefix { $0.isNumber })
    {
      return (String(s[..<h.lowerBound]), n)
    }
    if let h = s.firstIndex(of: "#") { s = String(s[..<h]) }
    // trailing :line or :line:col
    var parts = s.components(separatedBy: ":")
    var nums: [Int] = []
    while parts.count > 1, let last = parts.last, !last.isEmpty, last.allSatisfy(\.isNumber),
      nums.count < 2, let n = Int(last)
    {
      nums.insert(n, at: 0)
      parts.removeLast()
    }
    return (parts.joined(separator: ":"), nums.first)
  }

  /// Compare filesystem components so a filename beginning with a combining mark stays intact.
  /// Callers that require symlink containment must resolve both URLs first.
  public static func relativePath(of file: URL, inside directory: URL) -> String? {
    let path = file.pathComponents, base = directory.pathComponents
    guard path.count > base.count, path.starts(with: base) else { return nil }
    return path.dropFirst(base.count).joined(separator: "/")
  }

  static func relative(_ abs: String, to base: String) -> String? {
    let file = URL(fileURLWithPath: abs), directory = URL(fileURLWithPath: base)
    return relativePath(of: file, inside: directory)
      ?? relativePath(of: file.resolvingSymlinksInPath(), inside: directory.resolvingSymlinksInPath())
  }
}

/// Splits markdown into text chunks and standalone `![alt](src)` image lines (outside code fences),
/// so a viewer can render local images the inline parser doesn't handle.
public enum MarkdownSegments {
  public enum Segment: Equatable, Sendable {
    case markdown(String)
    case image(alt: String, src: String)
  }

  public static func split(_ text: String) -> [Segment] {
    var out: [Segment] = []
    var buf: [String] = []
    var inFence = false
    func flush() {
      if !buf.isEmpty {
        out.append(.markdown(buf.joined(separator: "\n")))
        buf = []
      }
    }
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let t = line.trimmingCharacters(in: .whitespaces)
      if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle() }
      if !inFence, t.hasPrefix("!["), t.hasSuffix(")"), let mid = t.range(of: "]("),
        !t[mid.upperBound...].dropLast().contains(")")
      {
        let alt = String(t[t.index(t.startIndex, offsetBy: 2)..<mid.lowerBound])
        var src = String(t[mid.upperBound...].dropLast())
        if let sp = src.firstIndex(of: " ") { src = String(src[..<sp]) }
        flush()
        out.append(.image(alt: alt, src: src))
        continue
      }
      buf.append(line)
    }
    flush()
    return out
  }
}
