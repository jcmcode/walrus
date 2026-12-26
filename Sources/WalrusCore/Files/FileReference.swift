import Foundation

/// A file mentioned in chat (tool-call target, markdown link, inline code), resolved to disk.
public struct FileReferenceTarget: Equatable, Sendable {
  /// Standardized.
  public var absolutePath: String
  /// To the working directory; nil if the file lives outside it.
  public var relativePath: String?
  /// 1-based line from a `:12`, `:12:3` or `#L12` suffix.
  public var line: Int?
}

public enum FileReference {
  /// Cheap lexical filter before a `stat`. Allows spaces in explicitly delimited picture and PDF
  /// names, such as a screenshot in backticks.
  public static func isCandidate(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty, s.count <= 300 else { return false }
    if s.hasPrefix("file://") { return true }
    if s.contains("://") || s.hasPrefix("#") || s.hasPrefix("mailto:") { return false }
    if s.hasPrefix("-") || s.hasSuffix("/") { return false }
    if FileViewer.of(s) != nil { return s.rangeOfCharacter(from: .controlCharacters) == nil }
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

  /// A path or file URL. Percent signs in paths are literal.
  public static func resolve(_ raw: String, cwd: String) -> FileReferenceTarget? {
    var s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty else { return nil }
    if s.hasPrefix("file://") {
      guard let u = URL(string: s), u.isFileURL else { return nil }
      s = u.path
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

  /// Markdown destinations encode spaces and percent signs. Decode once here; file URLs stay intact
  /// until `resolve`.
  package static func markdownPath(_ destination: String) -> String {
    destination.hasPrefix("file://") ? destination : (destination.removingPercentEncoding ?? destination)
  }

  /// An explicit local link can name any file. The markdown parser can give a bare `name:line`
  /// destination a URL scheme.
  package static func localMarkdownPath(_ url: URL) -> String? {
    let path = markdownPath(url.relativeString)
    guard (url.scheme == nil && url.host == nil) || url.isFileURL || MarkdownLinkDestination.isLocalLineReference(path)
    else { return nil }
    return path
  }

  /// A regular file, not a directory.
  public static func existing(_ raw: String, cwd: String) -> FileReferenceTarget? {
    guard isCandidate(raw) else { return nil }
    return existingPath(raw, cwd: cwd)
  }

  /// The markdown scanner has already told actual link destinations from prose.
  package static func existingPath(_ raw: String, cwd: String) -> FileReferenceTarget? {
    guard let t = resolve(raw, cwd: cwd) else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: t.absolutePath, isDirectory: &isDir), !isDir.boolValue
    else { return nil }
    return t
  }

  /// In prose, a name ends at punctuation or whitespace. Matches the whole path, so a web URL or
  /// longer filename can't become a partial local link.
  private static let imageName = try! NSRegularExpression(pattern:
    #"(?i)(?<![^\s(\[<"'`])(?:file://)?[\p{L}\p{M}\p{N}_./~%+@\-]{1,300}\.(?:"# +
    FileViewer.extensions.joined(separator: "|") +
    #")(?=$|[\s,;:!?)}\]>"'`]|\.(?=$|\s))"#)

  package static func imageReferences(in text: String) -> [Range<String.Index>] {
    guard text.contains(".") else { return [] }
    return imageName.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text)
    }
  }

  /// Inline code, links and image names that might be files. Fenced code blocks are skipped.
  public static func candidates(inMarkdown text: String) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    func add(_ s: String, explicit: Bool = false) {
      if (explicit || isCandidate(s)), seen.insert(s).inserted { out.append(s) }
    }
    var fence: MarkdownFence?
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
      let t = line.trimmingCharacters(in: .whitespaces)
      if let open = fence {
        if open.isClosed(by: t) { fence = nil }
        continue
      }
      fence = MarkdownFence(opening: t)
      if fence != nil { continue }
      var cur = line.startIndex
      while let a = line[cur...].firstIndex(of: "`") {
        let after = line.index(after: a)
        guard after < line.endIndex, let b = line[after...].firstIndex(of: "`") else { break }
        add(String(line[after..<b]))
        cur = line.index(after: b)
      }
      // The renderer's grammar handles escapes, angle brackets, balanced parentheses and titles: a
      // filename's first ')' needn't end the link.
      if t.contains("]("), let parsed = try? AttributedString(
        markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
      {
        for run in parsed.runs {
          if let path = run.link.flatMap(localMarkdownPath) { add(path, explicit: true) }
          if let path = run.imageURL.flatMap(localMarkdownPath) { add(path, explicit: true) }
        }
      }
      for range in imageReferences(in: t) { add(String(t[range])) }
    }
    return out
  }

  public static func isMarkdown(_ path: String) -> Bool {
    ["md", "markdown", "mdown", "mkd"].contains((path as NSString).pathExtension.lowercased())
  }

  /// `Foo.swift:120` or `Foo.swift#L120`. For callers that kept only the raw text.
  package static func line(of raw: String) -> Int? {
    splitLineSuffix(raw.trimmingCharacters(in: .whitespaces)).1
  }

  // MARK: Helpers

  static func splitLineSuffix(_ s: String) -> (String, Int?) {
    var s = s
    // A hash in a screenshot's name ("Issue #12.png") belongs to the file.
    if s.contains("#"), FileViewer.of(s) != nil { return (s, nil) }
    if let h = s.range(of: "#L", options: .backwards),
      let n = Int(s[h.upperBound...].prefix { $0.isNumber })
    {
      return (String(s[..<h.lowerBound]), n)
    }
    if let h = s.firstIndex(of: "#") { s = String(s[..<h]) }
    // `:line` or `:line:col`.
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

  /// Compares components so a filename beginning with a combining mark stays intact. Callers that
  /// require symlink containment must resolve both URLs first.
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

/// Separates standalone `![alt](src)` lines (outside code fences), so a viewer can render local
/// images the inline parser doesn't handle.
public enum MarkdownSegments {
  public enum Segment: Equatable, Sendable {
    case markdown(String)
    case image(alt: String, src: String)
  }

  public static func split(_ text: String) -> [Segment] {
    var out: [Segment] = []
    var buf: [String] = []
    var fence: MarkdownFence?
    func flush() {
      if !buf.isEmpty {
        out.append(.markdown(buf.joined(separator: "\n")))
        buf = []
      }
    }
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let t = line.trimmingCharacters(in: .whitespaces)
      let inFence = fence != nil
      if let open = fence { if open.isClosed(by: t) { fence = nil } } else { fence = MarkdownFence(opening: t) }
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
