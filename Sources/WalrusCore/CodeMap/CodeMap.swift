import Foundation

/// A repository's files, the functions and types in them, and which uses which.
/// Read from the source as it is on disk, without a compiler, a language server or running
/// anything in it, so it opens in any checkout. A link it can't be sure of is marked so.
package struct CodeMap: Sendable {
  package struct File: Sendable {
    package var path: String
    package var lines: Int
    /// Its symbols, the file's own first.
    package var symbols: Range<Int>
    package var isTest: Bool
    package var name: String { (path as NSString).lastPathComponent }
    package var folder: String { (path as NSString).deletingLastPathComponent }
  }

  package struct Symbol: Sendable {
    package var name: String
    package var kind: CodeSymbolKind
    package var word: String
    package var file: Int
    /// The type it is a member of, or the file's own symbol.
    package var parent: Int?
    package var line: Int
    package var endLine: Int
    package var signature: String
  }

  package struct Link: Sendable, Hashable {
    package var from: Int
    package var to: Int
    package var role: CodeLinkRole
    /// Where in the user's file, in order.
    package var lines: [Int]
    /// False when only the name matched: what it was asked of isn't written in the source.
    package var certain: Bool
  }

  package var files: [File] = []
  package var symbols: [Symbol] = []
  package var links: [Link] = []
  /// Files of code in languages it can't read, by language, most first.
  package var unread: [(language: Language, files: Int)] = []
  /// Files of code left out: too big, generated, or not text.
  package var skipped = 0
  /// Set when the files couldn't be listed.
  package var error: String?
  /// Links by symbol.
  package private(set) var outgoing: [[Int]] = []
  package private(set) var incoming: [[Int]] = []
  /// The first screen's boxes, without and with the tests: every level asks for them.
  private(set) var plainAreas: [Area] = []
  private(set) var testAreas: [Area] = []

  package init() {}

  mutating func index() {
    outgoing = Array(repeating: [], count: symbols.count)
    incoming = outgoing
    for (n, link) in links.enumerated() {
      outgoing[link.from].append(n)
      incoming[link.to].append(n)
    }
    plainAreas = findAreas(tests: false)
    testAreas = findAreas(tests: true)
  }

  /// `ThreadSession.send`: a member with its type.
  package func title(_ symbol: Int) -> String {
    let s = symbols[symbol]
    guard let parent = s.parent, symbols[parent].kind != .file else { return s.name }
    return symbols[parent].name + "." + s.name
  }

  package func members(of symbol: Int) -> [Int] {
    files[symbols[symbol].file].symbols.filter { symbols[$0].parent == symbol }
  }

  /// Files a map shouldn't read: bundles and generated code say nothing about how it is built.
  static let largestFile = 1_500_000
  static let largestMap = 12_000

  private static let testFolders: Set<Substring> = ["test", "tests", "__tests__", "spec", "specs", "e2e", "__mocks__", "fixtures"]
  private static let readableExtensions: Set<String> = ["swift", "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "svelte", "vue"]
  private static let unreadLanguages: Set<Language> = [.python, .rust, .go, .c, .java, .kotlin, .csharp, .php, .ruby]
  private static let foreignFolders: Set<Substring> = ["node_modules", "Pods", "vendor", ".build", ".next"]

  /// Whether a file belongs to the tests, which use everything and would hide the shape of the rest.
  package static func isTest(_ path: String) -> Bool {
    let lower = path.lowercased()
    if lower.split(separator: "/").dropLast().contains(where: { testFolders.contains($0) || $0.hasSuffix("tests") }) { return true }
    let name = (lower as NSString).lastPathComponent
    return name.contains(".test.") || name.contains(".spec.") || name.hasSuffix("tests.swift")
  }

  static func reads(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return readableExtensions.contains(ext) && !path.hasSuffix(".d.ts") && !path.hasSuffix(".min.js")
  }

  /// A file of the checkout, unless it is too big, not a plain file, or a link to somewhere
  /// outside: the map shows a project, not what a link in it happens to point at.
  package static func contents(_ path: String, in cwd: String) -> Data? {
    let root = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
    return contents(path, cwd: cwd, rootPrefix: root == "/" ? root : root + "/")
  }

  private static func contents(_ path: String, cwd: String, rootPrefix: String) -> Data? {
    let file = URL(fileURLWithPath: cwd).appendingPathComponent(path).resolvingSymlinksInPath()
    guard file.path.hasPrefix(rootPrefix),
      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
      (values.fileSize ?? .max) <= largestFile
    else { return nil }
    return FileManager.default.contents(atPath: file.path)
  }

  /// Reads the checkout at `cwd`. Synchronous and uses every core: call off the main thread.
  /// Nil when `cancelled` said so before it was done.
  package static func read(cwd: String, cancelled: @Sendable () -> Bool = { false }) -> CodeMap? {
    let listing = FileIndex.listing(cwd: cwd, limit: 100_000)
    var map = CodeMap()
    map.error = listing.error
    // Ignored files aren't listed. These are somebody else's code even when they are committed.
    let own = listing.files.filter { !$0.split(separator: "/").dropLast().contains(where: foreignFolders.contains) }
    var other: [Language: Int] = [:]
    var code: [String] = []
    for path in own {
      if reads(path) {
        code.append(path)
        continue
      }
      let language = Language.detect(path: path)
      if unreadLanguages.contains(language) { other[language, default: 0] += 1 }
    }
    map.unread = other.map { (language: $0.key, files: $0.value) }.sorted { ($0.files, $1.language.rawValue) > ($1.files, $0.language.rawValue) }

    code.sort()
    let paths = code.prefix(largestMap)
    let root = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
    let rootPrefix = root == "/" ? root : root + "/"
    let results = LockedSlots<ScannedFile?>(repeating: nil, count: paths.count)
    DispatchQueue.concurrentPerform(iterations: paths.count) { n in
      guard !cancelled(), let data = contents(paths[n], cwd: cwd, rootPrefix: rootPrefix), let text = String(data: data, encoding: .utf8) else { return }
      // Minified: a few enormous lines.
      if data.count > 20_000, data.count / max(1, text.utf8.lazy.filter { $0 == 10 }.count) > 400 { return }
      let name = (paths[n] as NSString).lastPathComponent
      results.set(n, name.hasSuffix(".swift") ? SwiftCodeScanner.scan(text, name: name) : ScriptCodeScanner.scan(text, name: name))
    }
    if cancelled() { return nil }
    let scanned = zip(paths, results.all).compactMap { path, file in file.map { (path: path, file: $0) } }
    // Git lists a file until its deletion is committed: gone isn't left out.
    let gone = zip(paths, results.all).filter { path, file in
      file == nil && (try? FileManager.default.attributesOfItem(atPath: (cwd as NSString).appendingPathComponent(path))) == nil
    }.count
    map.skipped = code.count - scanned.count - gone
    let modules = ScriptModules(paths: Set(own)) { contents($0, cwd: cwd, rootPrefix: rootPrefix) }
    let builder = CodeMapBuilder(scanned, modules: modules)
    builder.build(into: &map)
    return map
  }

  /// From sources in memory, for tests and samples.
  package static func read(sources: [String: String]) -> CodeMap {
    var map = CodeMap()
    let scanned = sources.keys.filter(reads).sorted().map { path in
      let name = (path as NSString).lastPathComponent
      let text = sources[path]!
      return (path: path, file: path.hasSuffix(".swift") ? SwiftCodeScanner.scan(text, name: name) : ScriptCodeScanner.scan(text, name: name))
    }
    let modules = ScriptModules(paths: Set(sources.keys)) { sources[$0].map { Data($0.utf8) } }
    let builder = CodeMapBuilder(scanned, modules: modules)
    builder.build(into: &map)
    return map
  }
}
