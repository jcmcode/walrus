import Foundation

/// Splits a language server's stdout into messages: `Content-Length: n`, a blank line, then
/// n bytes. Anything else before a header (a log line printed to stdout) is skipped.
package struct HeaderBuffer: Sendable {
  private var buffer = Data()
  /// The body length once its header is complete.
  private var expected: Int?
  /// A length past this is a broken stream, not a message to hold in memory.
  static let maxBody = 256 * 1024 * 1024

  package init() {}

  package mutating func feed(_ data: Data) -> [Data] {
    buffer.append(data)
    var out: [Data] = []
    while true {
      if let n = expected {
        guard buffer.count >= n else { return out }
        out.append(Data(buffer.prefix(n)))
        buffer = Data(buffer.dropFirst(n))
        expected = nil
        continue
      }
      guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
        // Not a header: keep only what could still be the start of one.
        if buffer.count > 64 * 1024 { buffer = Data(buffer.suffix(4 * 1024)) }
        return out
      }
      let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
      buffer = Data(buffer[end.upperBound...])
      for line in head.split(whereSeparator: \.isNewline) {
        let parts = line.split(separator: ":", maxSplits: 1)
        if parts.count == 2, parts[0].lowercased() == "content-length",
          let n = Int(parts[1].trimmingCharacters(in: .whitespaces)), n >= 0, n <= Self.maxBody
        { expected = n }
      }
    }
  }
}

/// A language server Walrus knows how to start. It uses only what is installed, never
/// installs one itself, and never runs a copy found inside the repository.
package struct LanguageServerSpec: Equatable, Sendable {
  package var id: String
  package var name: String
  /// First found on PATH wins.
  package var commands: [[String]]
  /// A file or folder with one of these names marks the project the server works on.
  package var markers: [String]
  /// What to run to get it, shown when it is missing.
  package var install: String
  /// rustup picks the toolchain by folder. The others are told their root in the protocol and
  /// run from "/", so that a server never counts as something still working in a worktree that
  /// is being removed (`CheckoutProcesses`).
  package var runsInRoot = false

  package static func spec(for language: Language) -> LanguageServerSpec? {
    switch language {
    case .swift:
      LanguageServerSpec(
        id: "swift", name: "SourceKit-LSP", commands: [["sourcekit-lsp"]],
        markers: ["Package.swift", "buildServer.json", "compile_commands.json"], install: "xcode-select --install")
    case .c:
      LanguageServerSpec(
        id: "c", name: "clangd", commands: [["clangd"]],
        markers: ["compile_commands.json", "compile_flags.txt", ".clangd"], install: "xcode-select --install")
    case .typescript, .javascript:
      LanguageServerSpec(
        id: "ts", name: "TypeScript", commands: [["typescript-language-server", "--stdio"]],
        markers: ["tsconfig.json", "jsconfig.json", "package.json"],
        install: "npm install -g typescript-language-server typescript")
    case .python:
      LanguageServerSpec(
        id: "python", name: "Pyright", commands: [["basedpyright-langserver", "--stdio"], ["pyright-langserver", "--stdio"]],
        markers: ["pyproject.toml", "pyrightconfig.json", "setup.py", "requirements.txt"], install: "npm install -g pyright")
    case .rust:
      LanguageServerSpec(
        id: "rust", name: "rust-analyzer", commands: [["rust-analyzer"]], markers: ["Cargo.toml"],
        install: "rustup component add rust-analyzer", runsInRoot: true)
    case .go:
      LanguageServerSpec(
        id: "go", name: "gopls", commands: [["gopls"]], markers: ["go.work", "go.mod"],
        install: "go install golang.org/x/tools/gopls@latest")
    default: nil
    }
  }

  /// The project `file` belongs to: the nearest folder above it with a marker, else its
  /// repository. Nil for a file in neither, and for one inside a dependency or build folder:
  /// a server started there would index somebody else's package.
  package func root(for file: URL) -> URL? {
    let skipped: Set<String> = ["node_modules", ".build", "DerivedData", ".cargo", "site-packages", "Pods", "vendor"]
    guard skipped.isDisjoint(with: file.pathComponents) else { return nil }
    let fm = FileManager.default
    var folder = file.deletingLastPathComponent()
    while folder.path != "/", folder.path != Paths.home {
      if markers.contains(where: { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }) { return folder }
      if fm.fileExists(atPath: folder.appendingPathComponent(".git").path) { return folder }
      folder.deleteLastPathComponent()
    }
    return nil
  }

  /// The command to run, or nil when none is installed. Stats PATH: not for the main thread.
  package func launch() -> [String]? {
    for command in commands {
      if let path = Shell.which(command[0]) { return [path] + command.dropFirst() }
    }
    return nil
  }
}

extension Language {
  /// The protocol's name for a file's language.
  package func languageServerID(path: String) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    switch self {
    case .typescript: return ext == "tsx" ? "typescriptreact" : "typescript"
    case .javascript: return ext == "jsx" ? "javascriptreact" : "javascript"
    case .c:
      if ["m", "h"].contains(ext) { return ext == "m" ? "objective-c" : "c" }
      return ext == "mm" ? "objective-cpp" : ext == "c" ? "c" : "cpp"
    default: return rawValue
    }
  }
}

/// A place in a file as the protocol counts it: 0-based line, UTF-16 column.
package struct LSPPosition: Equatable, Sendable, Comparable {
  package var line: Int
  package var character: Int
  package init(line: Int, character: Int) {
    self.line = line
    self.character = character
  }
  init?(_ json: JSON?) {
    guard let line = json?["line"]?.int, let character = json?["character"]?.int, line >= 0, character >= 0 else { return nil }
    self.init(line: line, character: character)
  }
  var json: JSON { ["line": .int(line), "character": .int(character)] }
  package static func < (a: Self, b: Self) -> Bool { (a.line, a.character) < (b.line, b.character) }
}

package struct LSPRange: Equatable, Sendable {
  package var start: LSPPosition
  package var end: LSPPosition
  package init(start: LSPPosition, end: LSPPosition) {
    self.start = start
    self.end = end
  }
  init?(_ json: JSON?) {
    guard let start = LSPPosition(json?["start"]), let end = LSPPosition(json?["end"]), start <= end else { return nil }
    self.init(start: start, end: end)
  }
}

extension LineIndex {
  package func position(at offset: Int) -> LSPPosition {
    let clamped = min(max(0, offset), length)
    let line = line(at: clamped)
    return LSPPosition(line: line - 1, character: clamped - starts[line - 1])
  }

  /// Clamped to the text: a server can answer about a version that has since shrunk. A column
  /// past the line means its end, before the line ending: formatters name a whole line that
  /// way, and taking the ending too would join it to the next.
  package func offset(of p: LSPPosition) -> Int {
    guard p.line < count else { return length }
    return starts[p.line] + min(p.character, ends[p.line] - starts[p.line])
  }

  package func range(of r: LSPRange) -> NSRange {
    let start = offset(of: r.start)
    return NSRange(location: start, length: max(0, offset(of: r.end) - start))
  }
}

package struct LSPDiagnostic: Equatable, Sendable {
  package enum Severity: Int, Sendable, Comparable {
    case error = 1, warning, information, hint
    package static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
  }
  package var range: LSPRange
  package var severity: Severity
  package var message: String

  package init(range: LSPRange, severity: Severity, message: String) {
    self.range = range
    self.severity = severity
    self.message = message
  }

  init?(_ json: JSON) {
    guard let range = LSPRange(json["range"]), let message = json["message"]?.string else { return nil }
    self.init(range: range, severity: json["severity"]?.int.flatMap(Severity.init) ?? .error, message: message)
  }
}

package struct LSPLocation: Equatable, Sendable {
  package var file: URL
  package var position: LSPPosition

  package init(file: URL, position: LSPPosition) {
    self.file = file
    self.position = position
  }

  /// `Location`, `Location[]` or `LocationLink[]`, whichever the server sends.
  static func parse(_ json: JSON) -> [LSPLocation] {
    (json.array ?? [json]).compactMap { one in
      guard let uri = one["uri"]?.string ?? one["targetUri"]?.string, let url = URL(string: uri), url.isFileURL,
        let range = LSPRange(one["range"] ?? one["targetSelectionRange"] ?? one["targetRange"])
      else { return nil }
      return LSPLocation(file: url, position: range.start)
    }
  }
}

package struct LSPTextEdit: Equatable, Sendable {
  package var range: LSPRange
  package var newText: String

  package init(range: LSPRange, newText: String) {
    self.range = range
    self.newText = newText
  }

  init?(_ json: JSON) {
    guard let range = LSPRange(json["range"]), let text = json["newText"]?.string else { return nil }
    self.init(range: range, newText: text)
  }

  /// `text` with all `edits` made. They all refer to the original text. Nil when two overlap,
  /// which the protocol forbids: a guess would scramble the file.
  package static func apply(_ edits: [LSPTextEdit], to text: String) -> String? {
    let index = LineIndex(text), ns = NSMutableString(string: text)
    // Two inserts at one place go in the order given, so equal starts keep their order.
    let placed = edits.enumerated().map { (order: $0.offset, range: index.range(of: $0.element.range), text: $0.element.newText) }
      .sorted { ($0.range.location, $0.order) < ($1.range.location, $1.order) }
    for (a, b) in zip(placed, placed.dropFirst()) where NSMaxRange(a.range) > b.range.location { return nil }
    for edit in placed.reversed() { ns.replaceCharacters(in: edit.range, with: edit.text) }
    return ns as String
  }
}

package struct LSPCompletion: Equatable, Sendable, Identifiable {
  package var id: Int
  package var label: String
  package var detail: String
  /// What is typed to find it.
  package var filter: String
  package var sort: String
  package var insert: String
  /// Where `insert` goes. Nil replaces the word being typed.
  package var range: LSPRange?
  package var kind: Int?

  package init(
    id: Int, label: String, detail: String = "", filter: String? = nil, sort: String? = nil, insert: String? = nil,
    range: LSPRange? = nil, kind: Int? = nil
  ) {
    self.id = id
    self.label = label
    self.detail = detail
    self.filter = filter ?? label
    self.sort = sort ?? label
    self.insert = insert ?? label
    self.range = range
    self.kind = kind
  }

  static func parse(_ json: JSON) -> (items: [LSPCompletion], incomplete: Bool) {
    let list = json["items"]?.array ?? json.array ?? []
    let items = list.enumerated().compactMap { i, item -> LSPCompletion? in
      // Snippet placeholders weren't asked for (`snippetSupport: false`); one sent anyway
      // would be typed out as `${1:name}`.
      guard let label = item["label"]?.string, item["insertTextFormat"]?.int != 2 else { return nil }
      let edit = item["textEdit"]
      return LSPCompletion(
        id: i, label: label, detail: item["detail"]?.string ?? "", filter: item["filterText"]?.string,
        sort: item["sortText"]?.string, insert: edit?["newText"]?.string ?? item["insertText"]?.string,
        range: LSPRange(edit?["range"] ?? edit?["replace"]), kind: item["kind"]?.int)
    }
    return (items, json["isIncomplete"]?.bool ?? false)
  }

  /// The best matches for `word`, the start of a name being typed. Prefix matches only: a
  /// looser match would put something unrelated under Return.
  /// `items` are in the server's order (`ordered`): this runs on every key.
  package static func matching(_ word: String, in items: [LSPCompletion], limit: Int = 60) -> [LSPCompletion] {
    guard !word.isEmpty else { return Array(items.prefix(limit)) }
    let lower = word.lowercased()
    // Same capitals first.
    var exact: [LSPCompletion] = [], other: [LSPCompletion] = []
    for item in items {
      if item.filter.hasPrefix(word) {
        exact.append(item)
        if exact.count == limit { break }
      } else if other.count < limit, item.filter.lowercased().hasPrefix(lower) {
        other.append(item)
      }
    }
    return Array((exact + other).prefix(limit))
  }

  /// The order the server asked for. Thousands of items: not for the main thread.
  package static func ordered(_ items: [LSPCompletion]) -> [LSPCompletion] {
    items.sorted { ($0.sort, $0.id) < ($1.sort, $1.id) }
  }
}

package enum LSPHover {
  /// The hover's markdown. Servers send a string, `{kind, value}`, `{language, value}`, or a
  /// list of those.
  static func parse(_ json: JSON) -> String? {
    func text(_ c: JSON) -> String {
      if let s = c.string { return s }
      guard let value = c["value"]?.string else { return "" }
      guard let language = c["language"]?.string else { return value }
      return "```\(language)\n\(value)\n```"
    }
    guard let contents = json["contents"] else { return nil }
    let all = (contents.array ?? [contents]).map(text).filter { !$0.isEmpty }.joined(separator: "\n\n")
    let trimmed = all.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
