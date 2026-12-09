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
  /// Allows spaces in explicitly delimited image names, such as a screenshot in backticks.
  public static func isCandidate(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty, s.count <= 300 else { return false }
    if s.hasPrefix("file://") { return true }
    if s.contains("://") || s.hasPrefix("#") || s.hasPrefix("mailto:") { return false }
    if s.hasPrefix("-") || s.hasSuffix("/") { return false }
    if PromptBuilder.isImage(path: s) { return s.rangeOfCharacter(from: .controlCharacters) == nil }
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

  /// Resolve a filesystem path or file URL. Percent signs in filesystem paths are literal.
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

  /// Markdown URL destinations encode spaces and literal percent signs. Decode once at
  /// the markdown boundary; file URLs stay intact until `resolve` reads their path.
  package static func markdownPath(_ destination: String) -> String {
    destination.hasPrefix("file://") ? destination : (destination.removingPercentEncoding ?? destination)
  }

  /// An explicit local link can name any file, including one with spaces or punctuation.
  /// Bare `name:line` destinations can acquire a URL scheme in the markdown parser.
  package static func localMarkdownPath(_ url: URL) -> String? {
    let path = markdownPath(url.relativeString)
    guard (url.scheme == nil && url.host == nil) || url.isFileURL || MarkdownLinkDestination.isLocalLineReference(path)
    else { return nil }
    return path
  }

  /// Resolve and verify the file exists (regular file, not a directory).
  public static func existing(_ raw: String, cwd: String) -> FileReferenceTarget? {
    guard isCandidate(raw) else { return nil }
    return existingPath(raw, cwd: cwd)
  }

  /// The markdown scanner has already distinguished actual link destinations from prose.
  package static func existingPath(_ raw: String, cwd: String) -> FileReferenceTarget? {
    guard let t = resolve(raw, cwd: cwd) else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: t.absolutePath, isDirectory: &isDir), !isDir.boolValue
    else { return nil }
    return t
  }

  /// An unformatted image name in prose ends at punctuation or whitespace. Match the
  /// whole path so a web URL or a longer filename can't turn into a partial local link.
  private static let imageName = try! NSRegularExpression(pattern:
    #"(?i)(?<![^\s(\[<"'`])(?:file://)?[\p{L}\p{M}\p{N}_./~%+@\-]{1,300}\.(?:"# +
    PromptBuilder.imageExtensions.sorted().joined(separator: "|") +
    #")(?=$|[\s,;:!?)}\]>"'`]|\.(?=$|\s))"#)

  package static func imageReferences(in text: String) -> [Range<String.Index>] {
    guard text.contains(".") else { return [] }
    return imageName.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text)
    }
  }

  /// Raw strings in markdown that might be files: inline code, links and image names.
  /// Fenced code blocks are skipped.
  public static func candidates(inMarkdown text: String) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    func add(_ s: String, explicit: Bool = false) {
      if (explicit || isCandidate(s)), seen.insert(s).inserted { out.append(s) }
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
      // Use the renderer's markdown grammar for escaped characters, angle brackets,
      // balanced parentheses and titles. A filename's first ')' needn't end the link.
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

  /// The 1-based line a reference names (`Foo.swift:120`, `Foo.swift#L120`), if any.
  /// For callers that already resolved the path and kept only the raw text.
  package static func line(of raw: String) -> Int? {
    splitLineSuffix(raw.trimmingCharacters(in: .whitespaces)).1
  }

  // MARK: Helpers

  static func splitLineSuffix(_ s: String) -> (String, Int?) {
    var s = s
    // A hash in the name of a screenshot (e.g. "Issue #12.png") belongs to the file.
    if s.contains("#"), PromptBuilder.isImage(path: s) { return (s, nil) }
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
