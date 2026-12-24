import Foundation

/// Puts the scanned files together: works out which declaration each mentioned name is.
struct CodeMapBuilder {
  private let scanned: [(path: String, file: ScannedFile)]
  private let modules: ScriptModules
  /// Where each file's symbols start in the map.
  private var base: [Int] = []
  private var symbols: [ScannedSymbol] = []
  private var fileOf: [Int] = []
  /// Swift's types by name, visible in the whole repository.
  private var types: [String: [Int]] = [:]
  /// Swift's functions and constants outside any type.
  private var globals: [String: [Int]] = [:]
  /// Members by the type they are declared in, with extensions counted as the type.
  private var members: [Int: [String: [Int]]] = [:]
  /// An extension's type.
  private var extended: [Int: Int] = [:]
  private var parents: [Int: [Int]] = [:]
  /// Members of anything, by name, for a receiver nobody can place.
  private var anywhere: [Bool: [String: [Int]]] = [:]
  private var fileByPath: [String: Int] = [:]
  /// The program a Swift file is part of, if nothing else can import it.
  private var program: [String?] = []
  /// A script file's own top-level names, and what it imports.
  private var own: [[String: Int]] = []
  private var imported: [[String: (file: Int, name: String)]] = []

  init(_ scanned: [(path: String, file: ScannedFile)], modules: ScriptModules) {
    self.scanned = scanned
    self.modules = modules
  }

  private func isSwift(_ file: Int) -> Bool { scanned[file].path.hasSuffix(".swift") }

  mutating func build(into map: inout CodeMap) {
    for (f, entry) in scanned.enumerated() {
      base.append(symbols.count)
      fileByPath[entry.path] = f
      for var symbol in entry.file.symbols {
        symbol.parent = symbol.parent.map { $0 + base[f] }
        symbols.append(symbol)
        fileOf.append(f)
      }
    }
    findPrograms()
    declareSwift()
    declareScripts()
    for f in scanned.indices {
      for r in scanned[f].file.references where r.role == .inherits {
        if let to = resolve(r, in: f)?.symbol, isType(to) { parents[owning(r.from + base[f]), default: []].append(owning(to)) }
      }
    }

    struct Key: Hashable {
      var from: Int
      var to: Int
      var role: CodeLinkRole
    }
    var links: [Key: CodeMap.Link] = [:]
    func link(_ from: Int, _ to: Int, _ role: CodeLinkRole, _ line: Int, _ certain: Bool) {
      let key = Key(from: from, to: to, role: role)
      if links[key] == nil { links[key] = CodeMap.Link(from: from, to: to, role: role, lines: [], certain: certain) }
      if links[key]!.lines.last != line { links[key]!.lines.append(line) }
      links[key]!.certain = links[key]!.certain || certain
    }
    for f in scanned.indices {
      var reached: Set<Int> = []
      for r in scanned[f].file.references {
        let from = r.from + base[f]
        guard let hit = resolve(r, in: f), hit.symbol != from, !encloses(hit.symbol, from) else { continue }
        // `String` is the system's, whatever the repository adds to it. What it adds has its own links.
        if symbols[hit.symbol].kind == .extension { continue }
        reached.insert(fileOf[hit.symbol])
        link(from, hit.symbol, role(r.role, to: hit.symbol), r.line, hit.certain)
      }
      // An import of a file nothing in it could be placed for: still a link between the files.
      for i in scanned[f].file.imports {
        guard let to = module(i.module, from: f), to != f, !reached.contains(to) else { continue }
        link(base[f], base[to], .uses, i.line, true)
      }
    }

    map.files = scanned.indices.map { f in
      let end = f + 1 < base.count ? base[f + 1] : symbols.count
      return CodeMap.File(
        path: scanned[f].path, lines: scanned[f].file.lines, symbols: base[f]..<end, isTest: CodeMap.isTest(scanned[f].path))
    }
    map.symbols = symbols.indices.map { n in
      let s = symbols[n]
      return CodeMap.Symbol(
        name: s.name == "default" ? (scanned[fileOf[n]].path as NSString).lastPathComponent : s.name, kind: s.kind, word: s.word,
        file: fileOf[n], parent: s.parent, line: max(1, s.line), endLine: max(1, s.line, s.endLine), signature: s.signature)
    }
    // A plain mention adds nothing where the same line already says more.
    for (key, plain) in links where key.role == .uses && isType(key.to) {
      let said = CodeLinkRole.allCases.filter { $0 != .uses }
        .flatMap { links[Key(from: key.from, to: key.to, role: $0)]?.lines ?? [] }
      if !said.isEmpty, Set(plain.lines).isSubset(of: said) { links[key] = nil }
    }
    map.links = links.values.map { link in
      var link = link
      link.lines.sort()
      return link
    }.sorted { ($0.from, $0.to, $0.role.rawValue) < ($1.from, $1.to, $1.role.rawValue) }
    map.index()
  }

  private func role(_ role: CodeLinkRole, to symbol: Int) -> CodeLinkRole {
    if isType(symbol) { return role == .calls ? (isSwift(fileOf[symbol]) ? .makes : .uses) : role }
    // A component's file, used as `<Sidebar />`.
    if symbols[symbol].kind == .file { return role == .calls ? .calls : .uses }
    // `new` on a function, a type annotation that names a value: `typeof config`.
    return symbols[symbol].kind == .function && (role == .calls || role == .makes) ? .calls : .uses
  }

  private func isType(_ n: Int) -> Bool { symbols[n].kind == .type || symbols[n].kind == .extension }

  private func encloses(_ outer: Int, _ inner: Int) -> Bool {
    guard isType(outer) else { return false }
    var n = symbols[inner].parent
    while let p = n {
      if p == outer || extended[p] == outer { return true }
      n = symbols[p].parent
    }
    return extended[inner] == outer
  }

  /// The type a declaration's members are filed under.
  private func owning(_ n: Int) -> Int { extended[n] ?? n }

  private func enclosingType(_ n: Int) -> Int? {
    var next: Int? = n
    while let p = next {
      if isType(p) { return owning(p) }
      next = symbols[p].parent
    }
    return nil
  }

  // MARK: Declarations

  /// `main.swift` and what is beside it, or a script on its own: files that run code outside any
  /// declaration. Their names can't be meant anywhere else.
  private mutating func findPrograms() {
    let folders = scanned.map(\.path).filter { ($0 as NSString).lastPathComponent == "main.swift" }.map { ($0 as NSString).deletingLastPathComponent }
    program = scanned.map { path, file in
      guard path.hasSuffix(".swift") else { return nil }
      if let folder = folders.first(where: { path.hasPrefix($0.isEmpty ? "" : $0 + "/") }) { return folder }
      return !file.previews && file.references.contains { $0.from == 0 && $0.role == .calls } ? path : nil
    }
  }

  private func reaches(_ symbol: Int, from file: Int) -> Bool {
    guard let own = program[fileOf[symbol]] else { return true }
    return own == program[file]
  }

  private mutating func declareSwift() {
    for n in symbols.indices where symbols[n].kind == .type { types[symbols[n].name, default: []].append(n) }
    for n in symbols.indices where symbols[n].kind == .extension {
      let named = (types[symbols[n].name] ?? []).filter { isSwift(fileOf[$0]) }
      if let type = named.first(where: { fileOf[$0] == fileOf[n] }) ?? named.first(where: { isTopLevel($0) }) ?? named.first {
        extended[n] = type
      }
    }
    // One for all extensions of a type that isn't in the repository, so they see each other.
    var foreign: [String: Int] = [:]
    for n in symbols.indices where symbols[n].kind == .extension && extended[n] == nil {
      if let first = foreign[symbols[n].name] { extended[n] = first } else {
        foreign[symbols[n].name] = n
        types[symbols[n].name, default: []].append(n)
      }
    }
    for n in symbols.indices {
      guard let parent = symbols[n].parent, symbols[n].kind != .extension else { continue }
      if isType(parent) {
        members[owning(parent), default: [:]][symbols[n].name, default: []].append(n)
        if !symbols[n].hidden { anywhere[isSwift(fileOf[n]), default: [:]][symbols[n].name, default: []].append(n) }
      } else if isSwift(fileOf[n]), symbols[parent].kind == .file, symbols[n].kind != .type {
        globals[symbols[n].name, default: []].append(n)
      }
    }
  }

  private func isTopLevel(_ n: Int) -> Bool { symbols[n].parent.map { symbols[$0].kind == .file } ?? true }

  private mutating func declareScripts() {
    own = scanned.indices.map { f in
      guard !isSwift(f) else { return [:] }
      var names: [String: Int] = [:]
      for (n, symbol) in scanned[f].file.symbols.enumerated() where symbol.parent == 0 {
        // A type and a value can share a name, and the value is what runs.
        if let old = names[symbol.name], symbols[old].kind != .type, symbol.kind == .type { continue }
        names[symbol.name] = n + base[f]
      }
      return names
    }
    imported = scanned.indices.map { f in
      var names: [String: (file: Int, name: String)] = [:]
      for i in scanned[f].file.imports {
        guard let local = i.local, let name = i.name, let to = module(i.module, from: f) else { continue }
        names[local] = (to, name)
      }
      return names
    }
  }

  private func module(_ name: String, from file: Int) -> Int? {
    let key = Export(file: file, name: name)
    if let known = exports.modules[key] { return known }
    let hit = modules.resolve(name, from: scanned[file].path).flatMap { fileByPath[$0] }
    exports.modules[key] = .some(hit)
    return hit
  }

  private struct Export: Hashable {
    var file: Int
    var name: String
  }
  /// What each export leads to, misses too: files that pass on each other's exports would
  /// otherwise be searched along every path between them, for every mention.
  private final class ExportCache { 
    var found: [Export: Int?] = [:]
    var modules: [Export: Int?] = [:]
  }
  private let exports = ExportCache()

  /// The declaration a script file exports as `name`, through files that only pass it on.
  private func exported(_ name: String, from file: Int) -> Int? {
    let key = Export(file: file, name: name)
    if let known = exports.found[key] { return known }
    var seen: Set<Export> = []
    let hit = search(key, &seen)
    exports.found[key] = .some(hit)
    return hit
  }

  private func search(_ wanted: Export, _ seen: inout Set<Export>) -> Int? {
    let file = wanted.file
    if wanted.name == "*" { return base[file] }
    guard seen.count < 2000, seen.insert(wanted).inserted else { return nil }
    for export in scanned[file].file.exports where export.name == wanted.name {
      if let from = export.module {
        guard let to = module(from, from: file) else { return nil }
        return export.local == "*" ? base[to] : search(Export(file: to, name: export.local), &seen)
      }
      if let symbol = own[file][export.local] { return symbol }
      if let (to, name) = imported[file][export.local] { return search(Export(file: to, name: name), &seen) }
      if export.local.isEmpty { return base[file] }
    }
    for export in scanned[file].file.exports where export.name == "*" {
      if let from = export.module, let to = module(from, from: file), let hit = search(Export(file: to, name: wanted.name), &seen) { return hit }
    }
    return nil
  }

  // MARK: Resolving

  private struct Hit {
    var symbol: Int
    var certain = true
  }

  /// Names every language's own types have. A match by name alone would nearly always be wrong.
  private static let common: Set<String> = [
    "append", "map", "filter", "first", "last", "count", "contains", "insert", "remove", "get", "set", "add", "delete", "has",
    "push", "pop", "forEach", "find", "reduce", "sort", "sorted", "join", "split", "then", "catch", "finally", "toString",
    "init", "update", "clear", "close", "open", "start", "stop", "cancel", "send", "write", "read", "run", "load", "save",
    "text", "name", "id", "value", "key", "title", "path", "url", "data", "size", "width", "height", "frame", "color", "font",
    "index", "range", "length", "body", "state", "status", "kind", "type", "message", "error", "description", "keys", "values",
    "isEmpty", "reset", "apply", "call", "bind", "on", "off", "emit", "slice", "replace", "match", "test", "exec", "trim",
    "resume", "suspend", "refresh", "select", "show", "hide", "parse", "encode", "decode", "render", "log", "constructor", "connect", "disconnect", "subscribe", "toggle",
    "setItem", "getItem", "removeItem", "addEventListener", "dispatch", "draw", "copy", "clone", "dispose", "focus", "blur",
  ]

  private func resolve(_ r: ScannedReference, in file: Int) -> Hit? {
    let from = r.from + base[file]
    if r.receiver.isEmpty {
      return named(r.name, from: from, calls: r.role == .calls, labels: r.labels).map { Hit(symbol: $0) }
    }
    if let namespace = namespace(r.receiver, in: file, from: from) { return exported(r.name, from: namespace).map { Hit(symbol: $0) } }
    switch type(of: r.receiver, from: from) {
    case .type(let type): return member(r.name, of: type, labels: r.labels).map { Hit(symbol: $0) }
    case .outside: return nil
    case .unknown:
      guard r.role == .calls, !Self.common.contains(r.name), !Self.elementNames.contains(r.name), !Self.sameNames.contains(r.name) else { return nil }
      let candidates = (anywhere[isSwift(file)]?[r.name] ?? []).filter { reaches($0, from: file) }
      guard candidates.count == 1, !isType(candidates[0]) else { return nil }
      return Hit(symbol: candidates[0], certain: false)
    }
  }

  /// `import * as db`: what `db.x` asks for is an export.
  private func namespace(_ receiver: [ChainPart], in file: Int, from: Int) -> Int? {
    guard receiver.count == 1, !isSwift(file), symbols[from].locals[receiver[0].name] == nil,
      let (to, name) = imported[file][receiver[0].name], name == "*"
    else { return nil }
    return to
  }

  /// A name on its own.
  private func named(_ name: String, from: Int, calls: Bool, labels: [String]?) -> Int? {
    let file = fileOf[from]
    guard isSwift(file) else {
      if isLocal(name, from) { return nil }
      if let symbol = own[file][name] { return symbol }
      // `import * as db` on its own says nothing yet: `db.save` does.
      guard let (to, name) = imported[file][name], name != "*" else { return nil }
      return exported(name, from: to)
    }
    if name.first?.isUppercase == true, let type = swiftType(name, from: from) { return type }
    if !calls, isLocal(name, from) { return nil }
    // Outward through the types it is in, then the repository's own functions.
    var scope: Int? = from
    while let n = scope {
      if isType(n), let hit = member(name, of: owning(n), labels: labels) { return hit }
      scope = symbols[n].parent
    }
    if isLocal(name, from) { return nil }
    let candidates = (globals[name] ?? []).filter { (!symbols[$0].hidden || fileOf[$0] == file) && reaches($0, from: file) }
    return pick(candidates, labels: labels, near: file)
  }

  private func isLocal(_ name: String, _ from: Int) -> Bool { symbols[from].locals[name] != nil }

  private func swiftType(_ name: String, from: Int) -> Int? {
    guard let all = types[name]?.filter({ isSwift(fileOf[$0]) && reaches($0, from: fileOf[from]) }), !all.isEmpty else { return nil }
    let file = fileOf[from]
    // Nested in what it is mentioned in, or beside it.
    var scope: Int? = from
    while let n = scope {
      if isType(n), let inner = members[owning(n)]?[name]?.first(where: isType) { return inner }
      scope = symbols[n].parent
    }
    if let here = all.first(where: { fileOf[$0] == file && isTopLevel($0) }) { return here }
    if let outer = all.first(where: { isTopLevel($0) && !symbols[$0].hidden && symbols[$0].kind == .type }) { return outer }
    if let here = all.first(where: { fileOf[$0] == file }) { return here }
    // A nested type is written with its outer one, which `type(of:)` handles.
    return all.first { symbols[$0].kind == .extension }
  }

  private func pick(_ candidates: [Int], labels: [String]?, near file: Int) -> Int? {
    guard candidates.count > 1 else { return candidates.first }
    // Every label given has to be there, in order; defaults account for the rest.
    let fitting = labels.map { given in
      candidates.compactMap { n -> (symbol: Int, spare: Int)? in
        guard let declared = symbols[n].labels else { return (n, 0) }
        var rest = declared[...]
        for label in given {
          guard let at = rest.firstIndex(of: label) else { return nil }
          rest = rest[(at + 1)...]
        }
        return (n, declared.count - given.count)
      }
    } ?? []
    let fewest = fitting.map(\.spare).min()
    let from = fitting.isEmpty ? candidates : fitting.filter { $0.spare == fewest }.map(\.symbol)
    return from.first { fileOf[$0] == file } ?? from.first
  }

  private func member(_ name: String, of type: Int, labels: [String]? = nil) -> Int? {
    var next = [type]
    var seen: Set<Int> = [type]
    while let type = next.popLast() {
      if let all = members[type]?[name], let hit = pick(all, labels: labels, near: fileOf[type]) { return hit }
      for parent in (parents[type] ?? []).reversed() where seen.insert(parent).inserted { next.append(parent) }
    }
    return nil
  }

  private enum Receiver {
    case type(Int)
    /// Known, and not declared here: a string, a framework's view.
    case outside
    case unknown
  }

  private static let elementNames: Set<String> = [
    "first", "last", "randomElement", "popLast", "removeLast", "removeFirst", "min", "max", "find", "pop", "shift", "at", "remove",
  ]
  private static let sameNames: Set<String> = [
    "filter", "sorted", "sort", "reversed", "reverse", "prefix", "suffix", "dropFirst", "dropLast", "slice", "values", "shuffled", "lazy",
  ]

  /// Follows `a.b.c` a step at a time through declared types.
  private func type(of chain: [ChainPart], from: Int, depth: Int = 0) -> Receiver {
    guard depth < 6, let head = chain.first else { return .unknown }
    if head.name.isEmpty { return .unknown }
    var step: Step
    if head.name == "self" {
      guard let type = enclosingType(from) else { return .unknown }
      step = .is(type)
    } else if head.name == "super" {
      guard let type = enclosingType(from) else { return .unknown }
      guard let parent = parents[type]?.first else { return .outside }
      step = .is(parent)
    } else if let local = symbols[from].locals[head.name], !(head.call && isSwift(fileOf[from])) {
      step = self.step(local.type, local.origin, from: from, depth: depth)
    } else if let symbol = named(head.name, from: from, calls: head.call, labels: nil) {
      step = self.step(into: symbol, depth: depth)
    } else if head.name.first?.isUppercase == true {
      step = .outside
    } else {
      step = .unknown
    }
    if head.element { step = step.element }
    for part in chain.dropFirst() {
      switch step {
      case .unknown, .outside: break
      case .holds:
        if Self.elementNames.contains(part.name) { step = step.element } else if !Self.sameNames.contains(part.name) { step = .unknown }
      case .is(let type):
        if let symbol = member(part.name, of: type) { step = self.step(into: symbol, depth: depth) } else { step = .unknown }
      }
      if part.element { step = step.element }
    }
    switch step {
    case .is(let type): return .type(type)
    case .outside, .holds: return .outside
    case .unknown: return .unknown
    }
  }

  private enum Step {
    case `is`(Int)
    /// A list of them.
    case holds(Int)
    case outside, unknown
    var element: Step {
      switch self {
      case .holds(let type): .is(type)
      case .is: .unknown
      default: self
      }
    }
  }

  private func step(into symbol: Int, depth: Int) -> Step {
    if isType(symbol) { return .is(owning(symbol)) }
    if symbols[symbol].name == "init", let type = enclosingType(symbol) { return .is(type) }
    return step(symbols[symbol].type, symbols[symbol].origin, from: symbol, depth: depth)
  }

  private func step(_ type: TypeName?, _ origin: [ChainPart]?, from: Int, depth: Int) -> Step {
    if let type {
      let name = type.name ?? type.element
      guard let name else { return .outside }
      if name == "Self", let own = enclosingType(from) { return type.name == nil ? .holds(own) : .is(own) }
      guard let symbol = named(name, from: from, calls: false, labels: nil), isType(symbol) else { return .outside }
      return type.name == nil ? .holds(owning(symbol)) : .is(owning(symbol))
    }
    guard var origin else { return .unknown }
    let last = origin.count - 1
    let element = origin[last].element
    origin[last].element = false
    let step = chainStep(origin, from: from, depth: depth + 1)
    return element ? step.element : step
  }

  private func chainStep(_ chain: [ChainPart], from: Int, depth: Int) -> Step {
    // The last part's list, if it is one, is worth keeping for `for x in list`.
    guard depth < 6 else { return .unknown }
    if chain.count == 1, let local = symbols[from].locals[chain[0].name], local.origin.map({ $0 != chain }) ?? true {
      return step(local.type, local.origin, from: from, depth: depth)
    }
    if chain.count == 1 {
      guard chain[0].name != "self" else { return enclosingType(from).map { .is($0) } ?? .unknown }
      guard let symbol = named(chain[0].name, from: from, calls: true, labels: nil), symbol != from else {
        return chain[0].name.first?.isUppercase == true ? .outside : .unknown
      }
      return step(into: symbol, depth: depth)
    }
    switch type(of: Array(chain.dropLast()), from: from, depth: depth) {
    case .type(let type):
      guard let symbol = member(chain[chain.count - 1].name, of: type) else { return .unknown }
      return step(into: symbol, depth: depth)
    case .outside: return .unknown
    case .unknown: return .unknown
    }
  }
}
