import Foundation

/// A command line Walrus can put in a terminal: one line, shown exactly as it will run.
public struct ProjectCommand: Hashable, Identifiable, Sendable {
  public let line: String
  /// The file it was found in, for a tooltip.
  public let source: String
  public var id: String { line }

  public init(line: String, source: String) {
    self.line = line
    self.source = source
  }
}

/// What the user keeps for a project's terminal: the commands they saved and the last ones they
/// ran from a menu. Only ever written by the user's own choices, never read from the repository.
public struct TerminalCommands: Codable, Hashable, Sendable {
  public struct Saved: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// What the user calls it; nil shows the line.
    public var name: String?
    public var line: String

    public init(id: UUID = UUID(), name: String? = nil, line: String) {
      self.id = id
      self.name = name
      self.line = line
    }
  }

  public static let recentLimit = 6

  public private(set) var saved: [Saved] = []
  public private(set) var recent: [String] = []

  public init() {}

  /// Lines come back from a file anything could have written, so they are checked again.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    save(c.lossyArray(Saved.self, forKey: .saved, in: "terminalCommands", decoder: decoder) ?? [])
    recent = Array((c.lossyArray(String.self, forKey: .recent, in: "terminalCommands", decoder: decoder) ?? [])
      .compactMap(ProjectCommands.singleLine).prefix(Self.recentLimit))
  }

  public var isEmpty: Bool { saved.isEmpty && recent.isEmpty }

  /// Replace the saved list, leaving out what can't be run as one line.
  public mutating func save(_ list: [Saved]) {
    saved = list.compactMap { item in
      guard let line = ProjectCommands.singleLine(item.line) else { return nil }
      return Saved(id: item.id, name: item.name.flatMap(ProjectCommands.singleLine), line: line)
    }
  }

  public mutating func note(_ line: String) {
    recent.removeAll { $0 == line }
    recent.insert(line, at: 0)
    recent = Array(recent.prefix(Self.recentLimit))
  }
}

/// Finds what a checkout can run by reading its files. Nothing is executed, and reads are
/// bounded: the files belong to whoever wrote the repository.
///
/// So do the names in them. A name becomes one quoted word of the command, and one that could
/// hide what will run (control or invisible characters, an option in disguise) is left out.
public enum ProjectCommands {
  static let maximumBytes = 512 * 1024
  static let maximumName = 80
  static let maximumCommands = 60

  /// `text` as one line a terminal can be given, or nil: a line break would run what comes
  /// before it, and an escape or a direction mark could make it look like something else.
  public static func singleLine(_ text: String) -> String? {
    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !line.isEmpty, line.utf8.count <= 4_000, !line.unicodeScalars.contains(where: hides) else { return nil }
    return line
  }

  private static func hides(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .control, .lineSeparator, .paragraphSeparator, .surrogate: return true
    // Joiners are part of ordinary text and emoji; the rest of the invisible ones are not.
    case .format: return scalar.value != 0x200C && scalar.value != 0x200D
    default: return false
    }
  }

  /// A name from the repository that can stand as an argument.
  static func usable(_ name: String) -> Bool {
    guard let first = name.first, first != "-", name.count <= maximumName, !name.contains("=") else { return false }
    return !name.unicodeScalars.contains {
      hides($0) || $0.properties.generalCategory == .format || ($0.properties.isWhitespace && $0 != " ")
    }
  }

  /// Everyday Git, none of it able to lose work: `pull` only fast-forwards.
  public static let git = [
    "git status", "git --no-pager log --oneline -20", "git --no-pager diff --stat", "git fetch",
    "git pull --ff-only", "git --no-pager stash list",
  ].map { ProjectCommand(line: $0, source: "Git") }

  /// What `directory` itself can run, the everyday ones first.
  public static func find(in directory: String) -> [ProjectCommand] {
    let folder = Folder(path: directory)
    var found: [(command: ProjectCommand, rank: (Int, Int))] = []
    func add(_ words: [String], name: String, source: String) {
      guard words.allSatisfy(usable) else { return }
      let line = words.map(Shell.quote).joined(separator: " ")
      guard !found.contains(where: { $0.command.line == line }) else { return }
      found.append((ProjectCommand(line: line, source: source), rank(name)))
    }
    for read in [node, deno, swift, cargo, go, python, make, just, compose, jvm] { read(folder, add) }
    return found.enumerated()
      .sorted { ($0.element.rank.0, $0.element.rank.1, $0.offset) < ($1.element.rank.0, $1.element.rank.1, $1.offset) }
      .prefix(maximumCommands).map(\.element.command)
  }

  /// dev/start, build, test, lint, format, then the rest; `test` before `test:unit`.
  static func rank(_ name: String) -> (Int, Int) {
    let lower = name.lowercased()
    let first = lower.split(whereSeparator: { ":-_. ".contains($0) }).first.map(String.init) ?? lower
    let order: [[String]] = [
      ["dev", "develop", "start", "serve", "run", "up"], ["build", "compile"], ["test", "tests", "pytest"],
      ["lint", "typecheck", "check"], ["format", "fmt"],
    ]
    let place = order.firstIndex { $0.contains(first) } ?? order.count
    return (place, lower == first ? 0 : 1)
  }

  private typealias Add = (_ words: [String], _ name: String, _ source: String) -> Void

  // MARK: Reading

  /// The files of one folder, read a bounded amount at a time.
  struct Folder {
    let path: String

    /// A regular file, or a link to one. Opening a named pipe would wait forever.
    func has(_ name: String) -> Bool {
      var info = stat()
      return stat(path + "/" + name, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    func hasFolder(_ name: String) -> Bool {
      var directory: ObjCBool = false
      return FileManager.default.fileExists(atPath: path + "/" + name, isDirectory: &directory) && directory.boolValue
    }

    /// The first of `names` that is there, with its text; nil when it is too big to be written
    /// by hand.
    func text(_ names: String...) -> (name: String, text: String)? {
      guard let name = names.first(where: has), let file = FileHandle(forReadingAtPath: path + "/" + name) else { return nil }
      defer { try? file.close() }
      guard let data = try? file.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
      return (name, String(decoding: data, as: UTF8.self))
    }
  }

  // MARK: Kinds of project

  private static func node(_ folder: Folder, _ add: Add) {
    guard let file = folder.text("package.json"),
      let json = (try? JSONSerialization.jsonObject(with: Data(file.text.utf8))) as? [String: Any],
      let scripts = json["scripts"] as? [String: Any]
    else { return }
    let named = (json["packageManager"] as? String)?.split(separator: "@").first.map(String.init)
    let manager: String =
      if folder.has("pnpm-lock.yaml") { "pnpm" }
      else if folder.has("yarn.lock") { "yarn" }
      else if folder.has("bun.lock") || folder.has("bun.lockb") { "bun" }
      else if folder.has("package-lock.json") { "npm" }
      else if let named, ["npm", "pnpm", "yarn", "bun"].contains(named) { named }
      else { "npm" }
    for name in scripts.keys.sorted() where scripts[name] is String {
      // `prebuild` and `postbuild` run by themselves around `build`.
      let hook = ["pre", "post"].contains { name.hasPrefix($0) && scripts[String(name.dropFirst($0.count))] != nil }
      if !hook { add([manager, "run", name], name, file.name) }
    }
  }

  private static func deno(_ folder: Folder, _ add: Add) {
    guard let file = folder.text("deno.json", "deno.jsonc"),
      let json = (try? JSONSerialization.jsonObject(with: Data(withoutComments(file.text).utf8), options: .json5Allowed))
        as? [String: Any],
      let tasks = json["tasks"] as? [String: Any]
    else { return }
    for name in tasks.keys.sorted() { add(["deno", "task", name], name, file.name) }
  }

  /// JSON with `//` and `/* */` comments blanked, strings untouched.
  static func withoutComments(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    var rest = text.unicodeScalars[...]
    var quoted = false
    while let c = rest.popFirst() {
      if quoted {
        out.append(c)
        if c == "\\", let next = rest.popFirst() { out.append(next) } else if c == "\"" { quoted = false }
      } else if c == "/", rest.first == "/" {
        rest = rest.drop { $0 != "\n" }
      } else if c == "/", rest.first == "*" {
        rest.removeFirst()
        while let d = rest.popFirst(), !(d == "*" && rest.first == "/") {}
        _ = rest.popFirst()
        out.append(" ")
      } else {
        quoted = c == "\""
        out.append(c)
      }
    }
    return String(out)
  }

  private static func swift(_ folder: Folder, _ add: Add) {
    guard let file = folder.text("Package.swift") else { return }
    add(["swift", "build"], "build", file.name)
    if file.text.contains(".executableTarget(") || file.text.contains(".executable(") {
      add(["swift", "run"], "run", file.name)
    }
    if file.text.contains(".testTarget(") { add(["swift", "test"], "test", file.name) }
  }

  private static func cargo(_ folder: Folder, _ add: Add) {
    guard let file = folder.text("Cargo.toml") else { return }
    if folder.has("src/main.rs") || tables(file.text).contains("bin") { add(["cargo", "run"], "run", file.name) }
    add(["cargo", "build"], "build", file.name)
    add(["cargo", "test"], "test", file.name)
  }

  private static func go(_ folder: Folder, _ add: Add) {
    guard folder.has("go.mod") else { return }
    if folder.has("main.go") { add(["go", "run", "."], "run", "go.mod") }
    add(["go", "build", "./..."], "build", "go.mod")
    add(["go", "test", "./..."], "test", "go.mod")
  }

  private static func python(_ folder: Folder, _ add: Add) {
    let file = folder.text("pyproject.toml")
    let tables = file.map { Self.tables($0.text) } ?? []
    let uv = folder.has("uv.lock") || tables.contains { $0 == "tool.uv" || $0.hasPrefix("tool.uv.") }
    let poetry = !uv && (folder.has("poetry.lock") || tables.contains { $0 == "tool.poetry" || $0.hasPrefix("tool.poetry.") })
    if uv { add(["uv", "sync"], "sync", "pyproject.toml") }
    if poetry { add(["poetry", "install"], "install", "pyproject.toml") }
    // Only where the project says it uses pytest: guessing would offer a command that fails.
    let configured = folder.has("pytest.ini") || tables.contains { $0.hasPrefix("tool.pytest") }
    let required = file?.text.range(of: #"(["']pytest["'\[<>=~! ;]|(?m:^pytest\s*=))"#, options: .regularExpression) != nil
    if configured || required {
      add((uv ? ["uv", "run"] : poetry ? ["poetry", "run"] : []) + ["pytest"], "pytest", file?.name ?? "pytest.ini")
    }
  }

  /// The table names of a TOML file (`[tool.uv]`, `[[bin]]`): all that is asked of one here.
  static func tables(_ toml: String) -> [String] {
    toml.split(whereSeparator: \.isNewline).compactMap { raw in
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else { return nil }
      return line[..<end].drop { $0 == "[" }.trimmingCharacters(in: .whitespaces)
    }
  }

  private static func make(_ folder: Folder, _ add: Add) {
    // In the order make looks for them.
    guard let file = folder.text("GNUmakefile", "makefile", "Makefile") else { return }
    for name in makeTargets(file.text) { add(["make", name], name, file.name) }
  }

  /// Targets that read as names. Files (`main.o`, `build/app`), patterns and variables are how
  /// the work is done, not what someone asks for.
  static func makeTargets(_ text: String) -> [String] {
    var targets: [String] = []
    for line in text.split(whereSeparator: \.isNewline) {
      guard let first = line.first, first.isLetter || first.isNumber || first == "_", let colon = line.firstIndex(of: ":")
      else { continue }
      let after = line[line.index(after: colon)...]
      guard !after.hasPrefix("="), !after.hasPrefix(":=") else { continue }  // a variable
      for name in line[..<colon].split(whereSeparator: \.isWhitespace) {
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { break }
        if !targets.contains(String(name)) { targets.append(String(name)) }
      }
    }
    return targets
  }

  private static func just(_ folder: Folder, _ add: Add) {
    guard let file = folder.text("justfile", "Justfile", ".justfile") else { return }
    for name in justRecipes(file.text) { add(["just", name], name, file.name) }
  }

  /// Recipes that can run as they are: not private, and with no argument left to give.
  static func justRecipes(_ text: String) -> [String] {
    var recipes: [String] = []
    var hidden = false
    for line in text.split(whereSeparator: \.isNewline) {
      if line.hasPrefix("[") {
        hidden = hidden || line.contains("private")
        continue
      }
      let header = line.hasPrefix("@") ? line.dropFirst() : line
      guard let first = header.first, first.isLetter, let colon = header.firstIndex(of: ":") else { continue }
      defer { hidden = false }
      guard !header[colon...].hasPrefix(":=") else { continue }
      let words = header[..<colon].split(whereSeparator: \.isWhitespace)
      guard !hidden, let name = words.first, !["set", "alias", "export", "import", "mod"].contains(name) || words.count == 1,
        name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
        words.dropFirst().allSatisfy({ $0.contains("=") || $0.hasPrefix("*") })
      else { continue }
      recipes.append(String(name))
    }
    return recipes
  }

  private static func compose(_ folder: Folder, _ add: Add) {
    guard let name = ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"].first(where: folder.has)
    else { return }
    add(["docker", "compose", "up"], "up", name)
    add(["docker", "compose", "ps"], "ps", name)
  }

  private static func jvm(_ folder: Folder, _ add: Add) {
    if folder.has("gradlew") {
      add(["./gradlew", "build"], "build", "gradlew")
      add(["./gradlew", "test"], "test", "gradlew")
    }
    if folder.has("mvnw") {
      add(["./mvnw", "package"], "build", "mvnw")
      add(["./mvnw", "test"], "test", "mvnw")
    }
  }
}
