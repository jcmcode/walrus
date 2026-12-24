import Foundation

/// Puts the scanned files together: works out which declaration each mentioned name is.
/// A class, because every closure here that asks something holds on to it, and a copy of all these
/// tables for each took a third of the time.
final class CodeMapBuilder {
  private let scanned: [(path: String, file: ScannedFile)]
  private let modules: ScriptModules
  /// Whether each file is Swift, which is asked all the time.
  private let swift: [Bool]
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
  /// The extensions of each type that isn't in the repository.
  private var foreign: [String: Int] = [:]
  /// What those extensions, and private ones of the repository's types, keep to their file, by name.
  private var hiddenHere: [String: [Int]] = [:]
  /// Members of anything, by name, for a receiver nobody can place.
  private var anywhere: [Bool: [String: [Int]]] = [:]
  private var fileByPath: [String: Int] = [:]
  /// The program a Swift file is part of, if nothing else can import it.
  private var program: [String?] = []
  /// A script file's own top-level names, and what it imports.
  private var own: [[String: Int]] = []
  private var imported: [[String: (file: Int, name: String)]] = []
  /// Most repositories have none, and most code is full of `[…]`.
  private var hasSubscripts = false
  /// The generic names of each type and function that has any, with those of the types around it.
  private var generic: [Int: [String]] = [:]
  /// The names of functions that return something generic, asked first of every call.
  private var makers: Set<String> = []
  /// The names of what is written with a `?`, asked first of every `map`.
  private var optionals: Set<String> = []
  /// Generic names that types of the repository's have too.
  private var shadowing: Set<String> = []
  /// Types that inherit from a class of the system's, which has names of its own.
  private var fromSystem: Set<Int> = []
  /// Where each file's locals start among everybody's.
  private var localBase: [Int] = []
  private var known = StepCache()

  init(_ scanned: [(path: String, file: ScannedFile)], modules: ScriptModules) {
    self.scanned = scanned
    swift = scanned.map { $0.path.hasSuffix(".swift") }
    self.modules = modules
  }

  /// What this one knows, to look up links in with caches of its own.
  private init(sharing other: CodeMapBuilder) {
    (scanned, swift, modules) = (other.scanned, other.swift, other.modules)
    (base, symbols, fileOf, localBase, hasSubscripts) = (other.base, other.symbols, other.fileOf, other.localBase, other.hasSubscripts)
    (types, globals, members, extended, parents) = (other.types, other.globals, other.members, other.extended, other.parents)
    (foreign, hiddenHere, anywhere) = (other.foreign, other.hiddenHere, other.anywhere)
    (generic, makers, shadowing, fromSystem, optionals) = (other.generic, other.makers, other.shadowing, other.fromSystem, other.optionals)
    (fileByPath, program, own, imported) = (other.fileByPath, other.program, other.own, other.imported)
    known = StepCache(symbols: other.known.symbols.count, locals: other.known.locals.count)
  }

  private func isSwift(_ file: Int) -> Bool { swift[file] }

  func build(into map: inout CodeMap) {
    for (f, entry) in scanned.enumerated() {
      base.append(symbols.count)
      localBase.append(known.locals.count)
      known.locals += Array(repeating: .new, count: entry.file.locals)
      fileByPath[entry.path] = f
      for var symbol in entry.file.symbols {
        symbol.parent = symbol.parent.map { $0 + base[f] }
        hasSubscripts = hasSubscripts || symbol.name == "subscript"
        if symbol.isOptional { optionals.insert(symbol.name) }
        symbols.append(symbol)
        fileOf.append(f)
      }
    }
    known.symbols = Array(repeating: .new, count: symbols.count)
    findPrograms()
    declareSwift()
    declareScripts()
    if let view = foreign["NSView"] { for name in Self.views { if let own = foreign[name] { parents[own] = [view] } } }
    for f in scanned.indices {
      for r in scanned[f].file.references where r.role == .inherits {
        if isSwift(f), Self.views.contains(r.name), foreign[r.name] == nil, types[r.name] == nil, let view = foreign["NSView"] {
          parents[owning(r.from + base[f]), default: []].append(view)
        }
        if let to = resolve(r, in: f)?.symbol, isType(to) { parents[owning(r.from + base[f]), default: []].append(owning(to)) }
      }
    }

    for n in symbols.indices where isType(n) && symbols[n].word == "class" {
      var next = parents[n] ?? [], seen: Set<Int> = []
      while let one = next.popLast(), seen.insert(one).inserted {
        if symbols[one].kind == .extension { fromSystem.insert(n) }
        next += parents[one] ?? []
      }
    }

    // Where the time goes, so it is shared out. How is fixed, not up to the machine: the order
    // things are first asked in can decide what is found, and the same code has to give one map.
    let parts = shares(12)
    let found = LinkParts(count: parts.count)
    DispatchQueue.concurrentPerform(iterations: parts.count) { n in
      found.set(n, CodeMapBuilder(sharing: self).links(of: parts[n]))
    }
    map.links = found.all.flatMap { $0 }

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
    map.index()
  }

  /// The files in runs with about as many mentions each.
  private func shares(_ count: Int) -> [Range<Int>] {
    let each = scanned.reduce(0) { $0 + $1.file.references.count } / count + 1
    var out: [Range<Int>] = []
    var start = 0, sum = 0
    for f in scanned.indices {
      sum += scanned[f].file.references.count
      guard sum >= each || f == scanned.count - 1 else { continue }
      out.append(start..<(f + 1))
      (start, sum) = (f + 1, 0)
    }
    return out
  }

  /// Every link from these files, in order. Nothing outside them links from them, so parts can
  /// be put one after the other.
  private func links(of files: Range<Int>) -> [CodeMap.Link] {
    struct Key: Hashable {
      var from: Int
      var to: Int
      var role: CodeLinkRole
    }
    var links: [Key: CodeMap.Link] = [:]
    func link(_ from: Int, _ to: Int, _ role: CodeLinkRole, _ line: Int, _ certain: Bool) {
      links[Key(from: from, to: to, role: role), default: CodeMap.Link(from: from, to: to, role: role, lines: [], certain: certain)]
        .add(line, certain)
    }
    for f in files {
      var reached: Set<Int> = []
      for r in scanned[f].file.references {
        let from = r.from + base[f]
        known.guessed = false
        guard var hit = resolve(r, in: f) else { continue }
        hit.certain = hit.certain && !known.guessed
        if r.isValue, symbols[hit.symbol].word == "func" {
          // `grid.numberOfRows == 3` is the superclass's property, not our `numberOfRows(in:)`.
          guard let type = symbols[hit.symbol].parent.map(owning), let value = members[type]?[r.name]?.first(where: { symbols[$0].word != "func" })
          else { continue }
          hit.symbol = value
        }
        guard hit.symbol != from, !encloses(hit.symbol, from) else { continue }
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
    // A plain mention adds nothing where the same line already says more.
    for (key, plain) in links where key.role == .uses && isType(key.to) {
      let said = CodeLinkRole.allCases.filter { $0 != .uses }
        .flatMap { links[Key(from: key.from, to: key.to, role: $0)]?.lines ?? [] }
      if !said.isEmpty, Set(plain.lines).isSubset(of: said) { links[key] = nil }
    }
    return links.values.map { link in
      var link = link
      link.lines.sort()
      return link
    }.sorted { ($0.from, $0.to, $0.role.rawValue) < ($1.from, $1.to, $1.role.rawValue) }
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
  private func findPrograms() {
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

  private func declareSwift() {
    for n in symbols.indices where symbols[n].kind == .type { types[symbols[n].name, default: []].append(n) }
    for n in symbols.indices where symbols[n].kind == .extension {
      let named = (types[symbols[n].name] ?? []).filter { isSwift(fileOf[$0]) }
      // A nested type has to be named with its outer one, or it is another's: `Files.Entry`,
      // and `NSAttributedString.Key` isn't somebody's own `Key`.
      if let outer = outer(of: symbols[n]) {
        extended[n] = named.first { symbols[$0].parent.map { symbols[$0].name } == outer }
        continue
      }
      if let type = named.first(where: { fileOf[$0] == fileOf[n] && isTopLevel($0) }) ?? named.first(where: isTopLevel) { extended[n] = type }
    }
    // One for all extensions of a type that isn't in the repository, so they see each other.
    for n in symbols.indices where symbols[n].kind == .extension && extended[n] == nil {
      if let first = foreign[symbols[n].name] { extended[n] = first } else {
        foreign[symbols[n].name] = n
        types[symbols[n].name, default: []].append(n)
      }
    }
    for one in scanned { makers.formUnion(one.file.generic) }
    for n in symbols.indices where symbols[n].kind != .file && symbols[n].kind != .value && isSwift(fileOf[n]) {
      let names = (symbols[n].parent.flatMap { generic[$0] } ?? []) + (symbols[n].kind == .extension ? extended[n].map(generics) ?? [] : generics(n))
      guard !names.isEmpty else { continue }
      generic[n] = names
      if let type = symbols[n].type, symbols[n].word == "func", mentions(type, names) { makers.insert(symbols[n].name) }
      for name in names where types[name] != nil { shadowing.insert(name) }
    }
    for n in symbols.indices {
      guard let parent = symbols[n].parent, symbols[n].kind != .extension else { continue }
      if isType(parent) {
        members[owning(parent), default: [:]][symbols[n].name, default: []].append(n)
        if symbols[n].hidden, foreign[symbols[parent].name] == owning(parent) || (symbols[parent].hidden && symbols[parent].kind == .extension) {
          hiddenHere[symbols[n].name, default: []].append(n)
        }
        if !symbols[n].hidden { anywhere[isSwift(fileOf[n]), default: [:]][symbols[n].name, default: []].append(n) }
      } else if isSwift(fileOf[n]), symbols[parent].kind == .file, symbols[n].kind != .type {
        globals[symbols[n].name, default: []].append(n)
      }
    }
  }

  /// `Files` of `extension Files.Entry`, or nil when it extends a type named on its own.
  private func outer(of symbol: ScannedSymbol) -> String? {
    guard let extends = symbol.signature.range(of: "extension ") else { return nil }
    var names: [String] = [""]
    var level = 0
    for c in symbol.signature[extends.upperBound...] {
      if c == "<" { level += 1 } else if c == ">" { level -= 1 } else if level == 0 {
        if c == "." { names.append("") } else if c.isLetter || c.isNumber || c == "_" { names[names.count - 1].append(c) } else { break }
      }
    }
    return names.count > 1 ? names[names.count - 2] : nil
  }

  private func isTopLevel(_ n: Int) -> Bool {
    guard let parent = symbols[n].parent else { return true }
    return symbols[parent].kind == .file
  }

  private func declareScripts() {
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
  private var exports = ExportCache()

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

  /// What a name is called with, which tells overloads apart.
  private struct Call {
    var labels: [String]
    /// The first argument, and the declaration it is in.
    var first: ScannedValue?
    /// The ones after it that have a label.
    var others: [(label: String, value: ScannedValue)] = []
    var from: Int
    /// Which token it is, to follow what it is given only once. Negative when it isn't one.
    var at = -1
    var depth = 0
    /// Not a call: a function given by its name to `map`, whose labels don't matter.
    var isName = false
  }

  /// Who asks for a member. Whether that is the type itself is worked out only where two have the
  /// same name.
  private struct Asking {
    var from: Int
    /// What is asked. Empty for a name on its own.
    var receiver: ArraySlice<ChainPart> = []
    /// Whether it is a type around the one the name is in, which has no `self` there.
    var around = false
  }

  private struct Hit {
    var symbol: Int
    var certain = true
  }

  /// Views of the system's that have what the repository adds to `NSView`.
  private static let views: Set<String> = [
    "NSButton", "NSClipView", "NSControl", "NSHostingView", "NSImageView", "NSRulerView", "NSScrollView", "NSStackView", "NSTableCellView",
    "NSTableView", "NSText", "NSTextField", "NSTextView", "NSVisualEffectView", "WKWebView",
  ]

  /// What a few system functions take, by name and label, where the repository adds to that type.
  private static let takes: [String: [String: TypeName]] = {
    let type = TypeName.named("UTType", outer: nil), key = TypeName.named("Key", outer: "NSAttributedString")
    return [
      "CodableRepresentation": ["contentType": type], "onDrop": ["of": .list(type)], "hasItemsConforming": ["to": .list(type)],
      "itemProviders": ["for": .list(type)], "addAttribute": ["_": key], "attribute": ["_": key], "enumerateAttribute": ["_": key],
      "removeAttribute": ["_": key], "NSAttributedString": ["attributes": .map(key, nil)],
      "NSMutableAttributedString": ["attributes": .map(key, nil)],
    ]
  }()

  /// What a few properties and functions of the system's own types are, which overloads can depend on.
  private static let gives: [String: [String: String]] = [
    "": ["readLine": "String"], "Decoder": ["container": "KeyedDecodingContainer"], "JSONEncoder": ["encode": "Data"],
    "URL": ["path": "String", "lastPathComponent": "String", "appendingPathComponent": "URL", "deletingLastPathComponent": "URL"],
  ]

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
    var call = r.labels.map { Call(labels: $0, first: r.first, others: r.others, from: from, at: r.at) }
    if call == nil, let first = r.first { call = Call(labels: ["_"], first: first, from: from, isName: true) }
    if r.receiver.isEmpty {
      return named(r.name, from: from, at: r.at, call: call).map { Hit(symbol: $0) }
    }
    let asking = Asking(from: from, receiver: r.receiver[...])
    let isSubscript = r.name == "subscript"
    if isSubscript, !hasSubscripts { return nil }
    let asked = value(ScannedValue(chain: r.receiver, at: r.at), from: from)
    if case .holder(let holder, let one) = asked, Self.held(r.name, by: holder, one) != nil { return nil }
    switch bare(asked) {
    case .type(let type, _):
      if r.sets {
        guard symbols[type].word == "struct", !symbols[type].hasInit else { return nil }
        return members[type]?[r.name]?.first { symbols[$0].kind == .value && !symbols[$0].isStatic }.map { Hit(symbol: $0) }
      }
      guard let hit = member(r.name, of: type, call: call, asking) ?? (call == nil ? backing(r.name, of: type) : optional(r.name, of: type, call: call, from: file))
      else { return nil }
      // What the repository adds to `String` can share a name with what `String` has.
      if symbols[type].kind == .extension, let call, !call.isName, spare(hit, call.labels) == nil || isRefused(hit, call) { return nil }
      // `.tool` is a case, not the property of the same name.
      if implicit(r.receiver[...]), !symbols[hit].isStatic { return nil }
      if isCase(r.name, not: hit, of: type, asking) { return nil }
      if isSwift(file) {
        // `Mark().frame(width: 9)` is the view's, not a constant `Mark` has for itself.
        if symbols[hit].isStatic, !isType(hit), symbols[hit].name != "init", let last = r.receiver.last, last.call, last.name != "type" { return nil }
        if symbols[hit].word != "func", let labels = r.labels, isNeverCalled(hit, with: labels) { return nil }
      }
      return Hit(symbol: hit)
    case .module(let to): return exported(r.name, from: to).map { Hit(symbol: $0) }
    case .result:
      return foreign["Result"].flatMap { member(r.name, of: $0, call: call) }.map { Hit(symbol: $0) }
    case .outside(let name):
      if let hit = onView(r.name, of: name, call: call) { return Hit(symbol: hit) }
      guard isSwift(file), !isSubscript, r.role == .calls, !implicit(r.receiver[...]) else { return nil }
      return added(r.name, to: name, call: call, asking).map { Hit(symbol: $0, certain: false) }
    case .map where isSwift(file):
      return Self.maps.lazy.compactMap { self.foreign[$0].flatMap { self.member(r.name, of: $0, call: call) } }.first.map { Hit(symbol: $0) }
    case .list where isSwift(file):
      return Self.lists.lazy.compactMap { self.foreign[$0].flatMap { self.member(r.name, of: $0, call: call) } }.first.map { Hit(symbol: $0) }
    case .unknown:
      guard !isSubscript, !r.sets, r.role == .calls, !implicit(r.receiver[...]), !Self.common.contains(r.name), !Self.elementNames.contains(r.name),
        !Self.sameNames.contains(r.name)
      else { return nil }
      let all = ((anywhere[isSwift(file)]?[r.name] ?? []) + hidden(r.name, in: file)).filter { reaches($0, from: file) }
      let candidates = all.filter { callable($0, call: call) && (!isSwift(file) || guessable($0, asking)) }
      guard let first = candidates.first else { return nil }
      // Overloads in one type are as good as one. Script has no labels to tell others apart by.
      guard isSwift(file) ? candidates.allSatisfy({ symbols[$0].parent.map(owning) == symbols[first].parent.map(owning) }) : all.count == 1
      else { return nil }
      return pick(candidates, call: call, near: file).map { Hit(symbol: $0, certain: false) }
    default: return nil
    }
  }

  /// `Text("a").card()`: what the repository adds to a type of the system's, by its name alone.
  private func added(_ name: String, to type: String?, call: Call?, _ asking: Asking) -> Int? {
    guard type.map({ !Self.plain.contains($0) }) ?? true, !Self.common.contains(name), anywhere[true]?[name] != nil || hiddenHere[name] != nil else { return nil }
    let file = fileOf[asking.from]
    let candidates = ((anywhere[true]?[name] ?? []) + hidden(name, in: file)).filter {
      reaches($0, from: file) && callable($0, call: call) && guessable($0, asking)
    }
    guard let parent = candidates.first.flatMap({ symbols[$0].parent }), symbols[parent].kind == .extension,
      symbols[owning(parent)].kind == .extension, candidates.allSatisfy({ symbols[$0].parent.map(owning) == owning(parent) })
    else { return nil }
    return pick(candidates, call: call, near: file)
  }

  /// Whether the first argument is known to be something it doesn't take.
  private func isRefused(_ n: Int, _ call: Call) -> Bool {
    call.first.map { takes(n, value($0, from: call.from), label: call.labels.first) == false } ?? false
  }

  /// Whether a call by name alone can be of this: not a property of the same name as somebody
  /// else's method, nor a function that takes other arguments.
  private func callable(_ n: Int, call: Call?) -> Bool {
    guard !isType(n) else { return false }
    if ["var", "let", "property"].contains(symbols[n].word) {
      if case .function = symbols[n].type { return true }
      return symbols[n].word == "property" && symbols[n].kind == .function
    }
    guard isSwift(fileOf[n]), let labels = call?.labels else { return true }
    return spare(n, labels) != nil && isWhole(n, labels)
  }

  /// What the extensions in this file keep to it.
  private func hidden(_ name: String, in file: Int) -> [Int] { hiddenHere[name]?.filter { fileOf[$0] == file } ?? [] }

  /// Whether it could be of this at all: nothing of a type itself is asked of a value, and what
  /// another file keeps to itself is nobody else's.
  private func guessable(_ n: Int, _ asking: Asking) -> Bool {
    if symbols[n].isStatic, symbols[n].name != "init", isType(asking) == false { return false }
    // Whatever has the superclass it overrides this of can be asked for it.
    if symbols[n].overrides { return false }
    guard let parent = symbols[n].parent, symbols[parent].hidden else { return true }
    return fileOf[n] == fileOf[asking.from]
  }

  /// `.name`, where only the code around it says of what.
  private func implicit(_ receiver: ArraySlice<ChainPart>) -> Bool {
    guard receiver.count == 1, let one = receiver.first, one.name.isEmpty else { return false }
    switch one.value {
    case .argument, .like, .returned: return true
    default: return false
    }
  }

  /// Whether it is the type itself that is asked: `Foo.make`, not `foo.make`. Nil when it can't be told.
  private func isType(_ asking: Asking) -> Bool? {
    guard let last = asking.receiver.last else { return asking.around ? true : isStatic(asking.from) }
    if last.name.isEmpty { return implicit(asking.receiver) ? true : nil }
    if last.call { return last.name == "type" ? nil : false }
    if last.name == "self" { return asking.receiver.count == 1 ? isStatic(asking.from) : nil }
    return last.name == "super" ? nil : last.name.isCapitalized
  }

  /// Whether `self` is the type itself there. Nil outside any member.
  private func isStatic(_ n: Int) -> Bool? {
    var next: Int? = n
    while let p = next, let parent = symbols[p].parent {
      if isType(parent) { return isType(p) ? nil : symbols[p].isStatic && symbols[p].word != "init" }
      next = parent
    }
    return nil
  }

  /// `JSON.string("a")` makes the case, though `JSON` has a property of that name too.
  private func isCase(_ name: String, not hit: Int, of type: Int, _ asking: Asking) -> Bool {
    if symbols[hit].isStatic { return false }
    guard symbols[type].cases[name] != nil else { return false }
    return isType(asking) == true
  }

  /// Types nothing is a view, or anything else a repository extends by its protocol.
  private static let plain: Set<String> = [
    "String", "Substring", "Character", "Int", "Double", "Float", "CGFloat", "Bool", "Data", "Date", "URL", "UUID", "TimeInterval",
  ]

  private static let numbers: Set<String> = [
    "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "Double", "Float", "CGFloat", "TimeInterval", "Decimal",
  ]

  /// What `name` is inside a function at that place, if it is one of the function's own.
  private func local(_ name: String, from: Int, at: Int) -> (local: ScannedLocal, owner: Int)? {
    var scope: Int? = from
    while let n = scope {
      if let list = symbols[n].locals[name] {
        // The last to start before it that hasn't ended is the innermost.
        var low = 0, high = list.count
        while low < high {
          let middle = (low + high) / 2
          if list[middle].visible.lowerBound <= at { low = middle + 1 } else { high = middle }
        }
        var next = low > 0 ? low - 1 : nil
        while let k = next {
          if list[k].visible.upperBound > at { return (list[k], n) }
          next = list[k].outer
        }
      }
      scope = symbols[n].parent
    }
    return nil
  }

  /// A name on its own.
  private func named(_ name: String, from: Int, at: Int, call: Call? = nil) -> Int? {
    let file = fileOf[from]
    guard isSwift(file) else {
      if let (local, _) = local(name, from: from, at: at) {
        if let symbol = local.symbol { return symbol + base[file] }
        if local.same { return self.named(name, from: from, at: local.visible.lowerBound - 1, call: call) }
        // `const { a } = await import("./b")`
        guard let chain = local.value?.chain, chain.count == 2, case .module(let path) = chain[0].value, let to = module(path, from: file) else { return nil }
        return exported(chain[1].name, from: to)
      }
      if let symbol = own[file][name] { return symbol }
      // `import * as db` on its own says nothing yet: `db.save` does.
      guard let (to, name) = imported[file][name], name != "*" else { return nil }
      return exported(name, from: to)
    }
    if name.isCapitalized, let type = swiftType(name, from: from) { return type }
    if let (local, _) = local(name, from: from, at: at) {
      return local.same && local.value != nil ? named(name, from: from, at: local.value!.at, call: call) : nil
    }
    // Outward through the types it is in, then the repository's own functions.
    var scope: Int? = from
    var asking = Asking(from: from), inSystem = false
    while let n = scope {
      if isType(n) {
        if let hit = member(name, of: owning(n), call: call, asking), !asking.around || symbols[hit].isStatic || isType(hit) {
          // `window` in a view inside a type with a `static var window` is the view's.
          return isType(hit) || !inSystem ? hit : nil
        }
        inSystem = inSystem || fromSystem.contains(owning(n))
        asking.around = true
      }
      scope = symbols[n].parent
    }
    let candidates = (globals[name] ?? []).filter { (!symbols[$0].hidden || fileOf[$0] == file) && reaches($0, from: file) }
    if let hit = pick(candidates, call: call, near: file) { return hit }
    return call == nil ? enclosingType(from).flatMap { backing(name, of: $0) } : nil
  }

  /// `_name`: the wrapper around the property `name`. Nothing else can be called that, or it
  /// would have been found.
  private func backing(_ name: String, of type: Int) -> Int? {
    guard name.hasPrefix("_"), isSwift(fileOf[type]) else { return nil }
    return members[type]?[String(name.dropFirst())]?.first { symbols[$0].word == "var" && symbols[$0].kind == .value && !symbols[$0].isStatic }
  }

  /// What the repository adds to `NSView`, of one of the system's own views.
  private func onView(_ name: String, of view: String?, call: Call?) -> Int? {
    guard let view, Self.views.contains(view), let hit = foreign["NSView"].flatMap({ member(name, of: $0, call: call) }) else { return nil }
    return call.map { spare(hit, $0.labels) != nil } ?? true ? hit : nil
  }

  /// What the repository adds to an optional of this type: `extension Optional where Wrapped == Foo`.
  /// Asked for after the type's own, because `Foo?` is read as `Foo`.
  private func optional(_ name: String, of type: Int, call: Call?, from file: Int) -> Int? {
    guard let added = foreign["Optional"], let all = members[added]?[name], isSwift(file) else { return nil }
    return pick(all.filter { n in
      guard !symbols[n].hidden || fileOf[n] == file, let parent = symbols[n].parent else { return false }
      return symbols[parent].signature.hasSuffix("where Wrapped == " + symbols[type].name)
    }, call: call, near: file)
  }

  private func swiftType(_ name: String, from: Int) -> Int? {
    guard let all = types[name] else { return nil }
    let file = fileOf[from]
    let shadows = shadowing.contains(name)
    // Nested in what it is mentioned in, or beside it.
    var scope: Int? = from
    while let n = scope {
      if shadows, generic[n]?.contains(name) == true { return nil }
      if isType(n), let inner = members[owning(n)]?[name]?.first(where: isType) { return inner }
      if symbols[n].kind == .function {
        for one in all where symbols[one].parent == n { return one }
      }
      scope = symbols[n].parent
    }
    var outer: Int?
    for n in all where isTopLevel(n) && isSwift(fileOf[n]) && reaches(n, from: file) {
      if fileOf[n] == file { return n }
      if outer == nil, !symbols[n].hidden, symbols[n].kind == .type { outer = n }
    }
    if let outer { return outer }
    // One nested in what a type around it inherits from.
    scope = from
    while let n = scope {
      if isType(n), !(parents[owning(n)] ?? []).isEmpty, let inner = member(name, of: owning(n)), isType(inner) { return inner }
      scope = symbols[n].parent
    }
    // A nested type is written with its outer one, which `type(of:)` handles.
    return all.first { symbols[$0].kind == .extension && isSwift(fileOf[$0]) && reaches($0, from: file) }
  }

  /// How many parameters a call with these labels leaves to their defaults, or nil if it can't be
  /// of this. Every label given has to be there, in order.
  private func spare(_ n: Int, _ given: [String]) -> Int? {
    guard let declared = symbols[n].parameters else { return 0 }
    var rest = declared[...]
    var repeats = false
    let given = given.filter { $0 != ScanState.trailing }
    for label in given {
      if repeats, label == "_" { continue }
      guard let at = rest.firstIndex(where: { $0.label == label }) else { return nil }
      repeats = rest[at].repeats
      rest = rest[(at + 1)...]
    }
    return max(0, declared.count - given.count)
  }

  private func pick(_ candidates: [Int], call: Call?, near file: Int, _ asking: Asking? = nil) -> Int? {
    guard candidates.count > 1 else { return candidates.first }
    var candidates = candidates
    if let asking, isSwift(file) {
      let ofType = isType(asking)
      // Those that can be seen from there, of them those that can be asked for that way, and of
      // them the values when nothing is called: the last that leaves any.
      var seen: [Int] = [], asked: [Int] = [], values: [Int] = []
      for n in candidates {
        if symbols[n].hidden, fileOf[n] != fileOf[asking.from] { continue }
        seen.append(n)
        if let ofType, symbols[n].isStatic != ofType, !isType(n) { continue }
        asked.append(n)
        if call == nil || call!.isName, symbols[n].word != "func", symbols[n].word != "init" { values.append(n) }
      }
      for left in [values, asked, seen] where !left.isEmpty {
        candidates = left
        break
      }
      guard candidates.count > 1 else { return candidates.first }
    }
    if let call, call.isName {
      let one = candidates.filter { symbols[$0].parameters?.count == 1 }
      let given = call.first.map { self.given(0, $0, to: call.at, from: call.from, depth: call.depth) } ?? .unknown
      let fitting = one.filter { takes($0, given, label: nil) == true }
      candidates = !fitting.isEmpty ? fitting : one.isEmpty ? candidates : one
      return candidates.first { fileOf[$0] == file } ?? candidates.first
    }
    var fitting = call.map { call in candidates.compactMap { n in spare(n, call.labels).map { (symbol: n, spare: $0) } } } ?? []
    if fitting.count > 1, let call, isSwift(file) {
      // What the labels and the number of arguments decide by themselves.
      if fitting.contains(where: { symbols[$0.symbol].parameters != nil }) { fitting = fitting.filter { !isNeverCalled($0.symbol, with: call.labels) } }
      let whole = fitting.filter { isWhole($0.symbol, call.labels) }
      if !whole.isEmpty { fitting = whole }
    }
    if fitting.count > 1, var call {
      if call.first == nil, call.others.isEmpty, let all = self.call(at: call.at, in: fileOf[call.from]) { (call.first, call.others) = (all.first, all.others) }
      for n in 0...call.others.count where fitting.count > 1 {
        guard let one = n == 0 ? call.first : call.others[n - 1].value, n == 0 || call.others[n - 1].label != "_" else { continue }
        if case .closure? = one.chain[0].value { continue }
        let label = n == 0 ? call.labels.first : call.others[n - 1].label
        let given = given(n, one, to: call.at, from: call.from, depth: call.depth)
        let same = fitting.filter { takes($0.symbol, given, label: label) == true }
        let rest = fitting.filter { takes($0.symbol, given, label: label) != false }
        if !same.isEmpty { fitting = same } else if !rest.isEmpty { fitting = rest }
      }
    }
    let fewest = fitting.map(\.spare).min()
    let from = fitting.isEmpty ? candidates : fitting.filter { $0.spare == fewest }.map(\.symbol)
    // What the file asking keeps to itself comes before what everybody has.
    if let asking, let own = from.first(where: { symbols[$0].hidden && fileOf[$0] == fileOf[asking.from] }) { return own }
    return from.first { fileOf[$0] == file } ?? from.first
  }

  /// Whether a call like this can't be of a property: one that holds a closure is called without
  /// labels, and most hold something else.
  private func isNeverCalled(_ n: Int, with labels: [String]) -> Bool {
    guard ["var", "let"].contains(symbols[n].word) else { return false }
    let labeled = labels.contains { $0 != "_" && $0 != ScanState.trailing }
    switch symbols[n].type.map({ step($0, from: n, at: 0, depth: 1) }) {
    case .type(let type, _): return member("callAsFunction", of: type) == nil
    case .list, .map, .parts, .result: return true
    case .outside(let name?) where Self.plain.contains(name): return true
    default: return labeled
    }
  }

  /// Whether a call gives a function everything it has to have, and nowhere more closures after
  /// its brackets than it can take. Only what is certain counts against it.
  private func isWhole(_ n: Int, _ given: [String]) -> Bool {
    guard let declared = symbols[n].parameters else { return true }
    var left = declared
    for label in given where label != ScanState.trailing {
      guard let at = left.firstIndex(where: { $0.label == label }) else { continue }
      left.remove(at: at)
    }
    let closures = given.filter { $0 == ScanState.trailing }.count
    guard left.filter({ !$0.hasDefault && !$0.repeats }).count <= closures else { return false }
    let able = left.filter { one in
      switch one.type.map({ step($0, from: n, at: 0, depth: 1) }) {
      case .list, .map, .parts, .result, .type: return false
      case .outside(let name?): return !Self.plain.contains(name)
      default: return true
      }
    }
    return able.count >= closures
  }

  /// Whether a function takes this as the argument with that label. Nil when it can't be told.
  private func takes(_ n: Int, _ given: Step, label: String?) -> Bool? {
    guard let parameters = symbols[n].parameters else { return nil }
    var wanted = Step.unknown
    func isOpen(_ type: TypeName) -> Bool { generic[n].map { mentions(type, $0) } ?? false }
    if label == ScanState.trailing {
      // What a closure returns, against what the function says it has to.
      for one in parameters {
        guard let type = one.type, case .function(_, let result, let from, let at) = step(type, from: n, at: 0, depth: 1) else { continue }
        wanted = result.map { step($0, from: from, at: at, depth: 1) } ?? .unknown
        break
      }
    } else {
      guard let first = parameters.first(where: { $0.label == label }) ?? parameters.first, let type = first.type, !isOpen(type) else { return nil }
      wanted = step(type, from: n, at: 0, depth: 1)
      if first.repeats, case .list(let one) = wanted { wanted = one }
    }
    func number(_ step: Step) -> String? {
      switch step {
      case .outside(let name?): return Self.numbers.contains(name) ? name : nil
      case .type(let type, _): return symbols[type].kind == .extension && Self.numbers.contains(symbols[type].name) ? symbols[type].name : nil
      default: return nil
      }
    }
    let given = bare(given)
    wanted = bare(wanted)
    // `5` is written as an `Int`, and can be any of them.
    if let a = number(given), let b = number(wanted) { return a == b || (a == "Int" && ["Double", "CGFloat", "TimeInterval"].contains(b)) ? true : nil }
    switch (given, wanted) {
    case (.unknown, _), (_, .unknown), (.outside(nil), _), (_, .outside(nil)): return nil
    case (_, .outside(let name?)) where name.count == 1: return nil  // `T`
    case (.object, .parts): return true
    case (.type(let a, _), .type(let b, _)):
      return a == b || inherits(a, b)
    case (.outside(let a), .outside(let b)): return a == b ? true : nil
    case (.list, .list), (.map, .map), (.function, .function), (.parts, .parts), (.result, .result): return true
    case (.type(let a, _), .outside(let b)): return symbols[a].name == b ? true : b.map { $0.count > 1 } == true ? false : nil
    default: return false
    }
  }

  private func inherits(_ a: Int, _ b: Int) -> Bool {
    var next = parents[a] ?? [], seen: Set<Int> = []
    while let one = next.popLast() {
      guard seen.insert(one).inserted else { continue }
      if one == b { return true }
      next += parents[one] ?? []
    }
    return false
  }

  private func member(_ name: String, of type: Int, call: Call? = nil, _ asking: Asking? = nil) -> Int? {
    var next = [type]
    var seen: Set<Int> = [type]
    while let type = next.popLast() {
      if let all = members[type]?[name], let hit = pick(all, call: call, near: fileOf[type], asking) { return hit }
      for parent in (parents[type] ?? []).reversed() where seen.insert(parent).inserted { next.append(parent) }
    }
    return nil
  }

  // MARK: Following values

  /// What an expression is, as far as the source says.
  private indirect enum Step {
    /// With what its generic names stand for, where that is said.
    case type(Int, Bound? = nil)
    case list(Step)
    case map(Step, Step)
    /// A tuple, or an object type written in place.
    case parts([(name: String, step: Step)])
    /// An object written out, in this declaration.
    case object([(name: String, value: ScannedValue)], from: Int)
    /// Its types are looked up in the declaration that writes them, at that place.
    case function([TypeName?], TypeName?, from: Int, at: Int)
    /// A script file, by `import * as`.
    case module(Int)
    case result(Step, Step)
    /// `Unmanaged<Foo>`: one of the system's that is known by what it holds.
    case holder(String, Step)
    /// Known, and not declared here: a string, a framework's view. With its name where it is written.
    case outside(String?)
    case unknown
  }

  /// What a holder gives. Only what is asked of one somewhere, by names nothing else has.
  private static func held(_ name: String, by holder: String, _ one: Step) -> Step? {
    switch (holder, name) {
    case ("Unmanaged", "fromOpaque"), ("NSHashTable", "weakObjects"): return .holder(holder, one)
    case ("Unmanaged", "takeUnretainedValue"), ("Unmanaged", "takeRetainedValue"): return one
    case ("NSHashTable", "allObjects"): return .list(one)
    default: return nil
    }
  }

  /// The step where what it holds doesn't matter.
  private func bare(_ step: Step) -> Step {
    if case .holder(let name, _) = step { return .outside(name) }
    return step
  }

  private final class Bound {
    let types: [String: Step]
    init(_ types: [String: Step]) { self.types = types }
  }

  /// Each value is followed once, however often it is mentioned.
  private final class StepCache {
    enum Entry {
      case new, busy
      /// And whether that took a function matched by its name.
      case done(Step, guessed: Bool)
    }
    /// Whether what is being followed took one so far.
    var guessed = false
    var symbols: [Entry] = []
    var locals: [Entry] = []
    var given: [Given: Entry] = [:]
    init(symbols: Int = 0, locals: Int = 0) {
      self.symbols = Array(repeating: .new, count: symbols)
      self.locals = Array(repeating: .new, count: locals)
    }
  }

  private static let elementNames: Set<String> = [
    "first", "last", "randomElement", "popLast", "removeLast", "removeFirst", "min", "max", "find", "findLast", "pop", "shift", "at", "remove",
  ]
  /// Those of them that a list can have none of.
  private static let maybe: Set<String> = ["first", "last", "randomElement", "popLast"]
  private static let sameNames: Set<String> = [
    "filter", "sorted", "sort", "reversed", "reverse", "prefix", "suffix", "dropFirst", "dropLast", "slice", "values", "shuffled", "lazy",
    "toSorted", "toReversed", "concat", "union", "intersection", "subtracting",
  ]
  /// The system's types whose extensions a list has.
  private static let lists = ["Array", "Collection", "Sequence"]
  private static let maps = ["Dictionary", "Collection", "Sequence"]
  private static let deepest = 40

  /// Follows `a.b.c` a step at a time.
  private func value(_ value: ScannedValue, from: Int, depth: Int = 0) -> Step {
    guard depth < Self.deepest, let head = value.chain.first else { return .unknown }
    var step: Step
    if head.name.isEmpty {
      step = start(head.value, at: value.at, from: from, depth: depth + 1)
    } else if head.name == "self" || (head.name == "Self" && isSwift(fileOf[from])) {
      step = enclosingType(from).map { .type($0) } ?? .unknown
    } else if head.name == "super" {
      guard let type = enclosingType(from) else { return .unknown }
      step = parents[type]?.first.map { .type($0) } ?? .outside(nil)
    } else {
      step = name(head.name, from: from, at: value.at, call: call(head, from: from, depth: depth), depth: depth + 1)
    }
    if head.call {
      let known = generic(head, .unknown, from: from, at: value.at, depth: depth)
      if let known { step = known }
      step = called(step, depth: depth)
      // `useState(() => new Store())`
      if case .returns(let one) = head.value {
        let made = self.value(one, from: from, depth: depth + 1)
        switch head.name {
        case "useState": step = .parts([("", made)])
        case "Task": step = .result(made, .unknown)
        case "Result":
          // A type of the repository's can have the name, and be made with a closure too.
          switch step {
          case .outside: step = .result(made, .outside(nil))
          case .type(let type, _) where symbols[type].kind == .extension: step = .result(made, .outside(nil))
          default: break
          }
        case _ where head.name.isCapitalized:
          if case .result(_, let failure) = step, isResult(head.name, from: from, at: value.at) { step = .result(made, failure) }
        default: step = made
        }
      } else if case .given(let given) = head.value {
        step = put(together: given, by: head, step, from: from, at: value.at, depth: depth + 1)
      }
      if known == nil, case .handed(let one) = head.value, let function = named(head.name, from: from, at: value.at), returnsHanded(function) {
        step = self.value(one, from: from, depth: depth + 1)
      }
    }
    var previous = Step.unknown, isKnown = false
    for n in value.chain.indices.dropFirst() {
      let part = value.chain[n], earlier = previous, before = step
      previous = before
      if part.name == "[for]", n > 1, value.chain[n - 1].name == "[]", case .list(let one) = earlier, isSlice(step) {
        // `for row in rows[page]`: only a list has more than one, so that was a part of it.
        step = one
      } else if isMap(part, of: step), isOptional(value.chain[..<n], of: earlier, from: from, at: value.at, depth: depth) {
        step = result(part, of: step, from: from, depth: depth + 1)
      } else if case .type = step {
        step = self.step(step, part, from: from, depth: depth + 1, after: value.chain[..<n])
      } else {
        step = self.step(step, part, from: from, depth: depth + 1)
      }
      if part.call {
        isKnown = false
        if let known = generic(part, before, from: from, at: value.at, depth: depth) { (step, isKnown) = (known, true) }
        step = called(step, depth: depth)
      }
      if !isKnown, case .handed(let one) = part.value, case .type(let type, _) = before, let function = member(part.name, of: type), returnsHanded(function) {
        step = self.value(one, from: from, depth: depth + 1)
      }
    }
    return step
  }

  /// `rows.map` of a list or dictionary, which is the optional's where `rows` is one.
  private func isMap(_ part: ChainPart, of step: Step) -> Bool {
    guard part.isDirect, part.call, part.name == "map" || part.name == "flatMap" else { return false }
    switch step {
    case .list, .map: return true
    default: return false
    }
  }

  /// What the closure, key path or function that a call is given makes of one of these.
  private func result(_ part: ChainPart, of element: Step, from: Int, depth: Int) -> Step {
    switch part.value {
    case .returns(let one): return value(one, from: from, depth: depth + 1)
    case .path(let path): return path.reduce(element) { step($0, $1, from: from, depth: depth + 1) }
    default: return .unknown
    }
  }

  /// Whether one of a list that is gone over like a list was several of them: it is nothing that
  /// can be gone over itself.
  private func isSlice(_ step: Step) -> Bool {
    guard case .type(let type, _) = step, symbols[type].kind == .type else { return false }
    return ["makeIterator", "startIndex", "next"].allSatisfy { member($0, of: type) == nil }
  }

  /// Whether this is another name of Swift's `Result`, for whatever it is made of:
  /// `typealias Loaded<T> = Swift.Result<T, Error>`.
  private func isResult(_ name: String, from: Int, at: Int) -> Bool {
    guard let alias = named(name, from: from, at: at), symbols[alias].word == "typealias", case .result(.named(let one, nil)?, _) = symbols[alias].type,
      generic[alias]?.contains(one) == true
    else { return false }
    // Without `Swift.` it can be one of the repository's own.
    return symbols[alias].signature.contains("= Swift.Result<") || named("Result", from: alias, at: 0).map { symbols[$0].kind == .extension } ?? true
  }

  /// `Loaded<Foo>`, where that is another name of a type and says where its `T` goes.
  private func alias(_ type: TypeName, _ given: [Step], _ whole: Step, from: Int, at: Int, depth: Int) -> Step? {
    // Most are a type by its own name.
    guard case .named(let name, nil) = type else { return nil }
    if case .type(let symbol, _) = whole, symbols[symbol].name == name { return nil }
    guard isSwift(fileOf[from]), let alias = named(name, from: from, at: at), symbols[alias].word == "typealias",
      let names = generic[alias], names.count == given.count, let written = symbols[alias].type
    else { return nil }
    return fill(written, Dictionary(zip(names, given), uniquingKeysWith: { a, _ in a }), names, from: alias, depth: depth + 1)
  }

  /// Whether the last of a chain is written as optional, or always is, so that `map` asked of it
  /// right there is the optional's and gets all of it. `before` is what that is asked of.
  private func isOptional(_ chain: ArraySlice<ChainPart>, of before: Step, from: Int, at: Int, depth: Int) -> Bool {
    guard let last = chain.last, !last.name.isEmpty else { return false }
    if chain.count == 1, let (local, _) = local(last.name, from: from, at: at) { return local.isOptional }
    switch before {
    case .map where chain.count > 1: return ["[]", "removeValue", "updateValue"].contains(last.name)
    case .list where chain.count > 1: return Self.maybe.contains(last.name)
    default: break
    }
    guard optionals.contains(last.name) else { return false }
    let call = call(last, from: from, depth: depth)
    if chain.count == 1 { return named(last.name, from: from, at: at, call: call).map { symbols[$0].isOptional } ?? false }
    guard case .type(let type, _) = before else { return false }
    return member(last.name, of: type, call: call, Asking(from: from, receiver: chain.dropLast())).map { symbols[$0].isOptional } ?? false
  }

  /// The same of a whole expression that turned out to be `step`.
  private func isOptional(_ value: ScannedValue, _ step: Step, from: Int, depth: Int) -> Bool {
    switch step {
    case .list, .map: break
    default: return false
    }
    let before = value.chain.count > 1
      ? self.value(ScannedValue(chain: Array(value.chain.dropLast()), at: value.at), from: from, depth: depth + 1) : .unknown
    return isOptional(value.chain[...], of: before, from: from, at: value.at, depth: depth)
  }

  /// What `zip` and `Dictionary` make of what they are given, when they are the system's.
  private func put(together given: [ScannedValue], by head: ChainPart, _ step: Step, from: Int, at: Int, depth: Int) -> Step {
    func one(_ n: Int) -> Step { self.step(value(given[n], from: from, depth: depth), .each, from: from, depth: depth) }
    func part(_ pair: Step, _ name: String) -> Step { self.step(pair, ChainPart(name: name), from: from, depth: depth) }
    guard isSwift(fileOf[from]) else { return step }
    if head.name == "zip" {
      guard given.count == 2, local("zip", from: from, at: at) == nil, named("zip", from: from, at: at) == nil else { return step }
      return .list(.parts([("", one(0)), ("", one(1))]))
    }
    guard case .outside = step, !given.isEmpty else { return step }
    switch head.labels?.first {
    case "uniqueKeysWithValues", "_":
      let pair = one(0)
      switch pair {
      case .parts(let parts) where parts.count == 2: return .map(parts[0].step, parts[1].step)
      case .object(let entries, _) where entries.count == 2: return .map(part(pair, "0"), part(pair, "1"))
      default: return step
      }
    case "grouping":
      let element = one(0)
      if case .unknown = element { return step }
      return .map(.outside(nil), .list(element))
    default: return step
    }
  }

  private func start(_ value: ChainValue?, at: Int, from: Int, depth: Int) -> Step {
    switch value {
    case .type(let type): return step(type, from: from, at: at, depth: depth)
    case .of(let one): return self.value(one, from: from, depth: depth)
    case .items(let one): return .list(self.value(one, from: from, depth: depth))
    case .pairs(let key, let one): return .map(self.value(key, from: from, depth: depth), self.value(one, from: from, depth: depth))
    case .object(let entries): return .object(entries, from: from)
    case .module(let path): return module(path, from: fileOf[from]).map { .module($0) } ?? .outside(nil)
    case .parameter(let one): return parameter(one, from: from, depth: depth)
    case .argument(let one): return argument(one, from: from, depth: depth)
    case .like(let one): return self.value(one, from: from, depth: depth)
    case .returned: return into(from, depth: depth)
    case .either(let one, let other):
      let first = self.value(one, from: from, depth: depth)
      return isVague(first) ? self.value(other, from: from, depth: depth) : first
    case .yields(let one):
      guard case .function(_, let result?, let owner, let at) = argument(one, from: from, depth: depth) else { return .unknown }
      return step(result, from: owner, at: at, depth: depth)
    case .mapped(let whole, let list, let flat, let direct):
      let wanted = self.value(whole, from: from, depth: depth), one = self.value(list, from: from, depth: depth)
      if direct, isOptional(list, one, from: from, depth: depth) { return wanted }
      switch bare(one) {
      case .unknown: return .unknown
      case .list, .map:
        guard case .list(let one) = wanted else { return .unknown }
        return flat ? wanted : one
      case .result:
        guard case .result(let one, _) = wanted else { return .unknown }
        return flat ? wanted : one
      case .type(let type, _) where member("map", of: type) != nil: return .unknown
      case .outside:
        if case .list = wanted { return .unknown }
        return wanted
      default: return wanted  // An optional's own.
      }
    case .thrown(let all): return thrown(all, from: from, depth: depth)
    case .sum(let one, let other):
      let first = self.value(one, from: from, depth: depth)
      if case .list(let each) = first {
        if case .unknown = each {} else { return first }
      }
      let second = self.value(other, from: from, depth: depth)
      if case .list = second { return second }
      return .unknown
    case .returns, .path, .given, .handed, .closure, nil: return .unknown
    }
  }

  private func isVague(_ step: Step) -> Bool {
    switch step {
    case .unknown, .outside(nil): return true
    case .list(let one): return isVague(one)
    default: return false
    }
  }

  /// What everything a `do` tries throws, when that is one type.
  private func thrown(_ all: [ScannedValue], from: Int, depth: Int) -> Step {
    var found: Step?
    for one in all {
      if case .of(let error)? = one.chain[0].value {
        guard case .type(let type, _) = value(error, from: from, depth: depth + 1) else { return .unknown }
        if case .type(let other, _)? = found, other != type { return .unknown }
        found = .type(type)
        continue
      }
      var throwing = false
      for n in one.chain.indices where one.chain[n].call {
        let part = one.chain[n], call = Call(labels: part.labels ?? [], from: from)
        let before = n == 0 ? Step.unknown : value(ScannedValue(chain: Array(one.chain[..<n]), at: one.at), from: from, depth: depth + 1)
        var error: Step
        if case .result(_, let failure) = before, part.name == "get" { error = failure } else {
          var function: Int?
          if n == 0 {
            guard local(part.name, from: from, at: one.at) == nil else { return .unknown }
            function = named(part.name, from: from, at: one.at, call: call)
          } else if case .type(let type, _) = before {
            function = member(part.name, of: type, call: call, Asking(from: from, receiver: one.chain[..<n]))
          }
          if let type = function, isType(type) {
            guard symbols[type].kind == .type else { return .unknown }
            function = member("init", of: type, call: call)
            if function == nil { continue }
          }
          guard let function, symbols[function].kind == .function else { return .unknown }
          guard symbols[function].canThrow else { continue }
          guard let type = symbols[function].error else { return .unknown }
          error = step(type, from: function, at: 0, depth: depth + 1)
        }
        guard case .type(let type, _) = error else { return .unknown }
        if case .type(let other, _)? = found, other != type { return .unknown }
        (found, throwing) = (error, true)
      }
      guard throwing else { return .unknown }
    }
    return found ?? .unknown
  }

  private func name(_ name: String, from: Int, at: Int, call: Call? = nil, depth: Int) -> Step {
    let file = fileOf[from]
    if !(isSwift(file) && name.isCapitalized), let (local, owner) = local(name, from: from, at: at) {
      if let symbol = local.symbol { return into(symbol + base[file], depth: depth) }
      let id = local.id + localBase[file]
      guard let value = local.value else { return .unknown }
      return once(\.locals, id) { self.value(value, from: owner, depth: depth) }
    }
    if !isSwift(file), own[file][name] == nil, let (to, name) = imported[file][name], name == "*" { return .module(to) }
    if let symbol = named(name, from: from, at: at, call: call) { return into(symbol, depth: depth) }
    if name == "allCases", isSwift(file), let type = enclosingType(from), symbols[type].word == "enum" { return .list(.type(type)) }
    if let type = Self.gives[""]?[name], call != nil { return step(.named(type, outer: nil), from: from, at: at, depth: depth + 1) }
    return name.isCapitalized ? .outside(name) : .unknown
  }

  private func once(_ cache: ReferenceWritableKeyPath<StepCache, [StepCache.Entry]>, _ n: Int, _ find: () -> Step) -> Step {
    switch known[keyPath: cache][n] {
    case .done(let step, let guessed):
      known.guessed = known.guessed || guessed
      return step
    case .busy: return .unknown  // Said in terms of itself.
    case .new:
      known[keyPath: cache][n] = .busy
      let before = known.guessed
      known.guessed = false
      let step = find()
      known[keyPath: cache][n] = .done(step, guessed: known.guessed)
      known.guessed = known.guessed || before
      return step
    }
  }

  /// What a declaration is, or what it returns.
  private func into(_ symbol: Int, depth: Int) -> Step {
    let s = symbols[symbol]
    if s.kind == .file { return .unknown }
    if isType(symbol), !(s.kind == .type && ["typealias", "type"].contains(s.word)) || s.type == nil { return .type(owning(symbol)) }
    if case .parts = s.type, isType(symbol), !isSwift(fileOf[symbol]) { return .type(symbol) }
    if s.name == "init", let type = enclosingType(symbol) { return .type(type) }
    return once(\.symbols, symbol) {
      if let type = s.type { return step(type, from: symbol, at: 0, depth: depth + 1) }
      return s.origin.map { value($0, from: symbol, depth: depth + 1) } ?? .unknown
    }
  }

  /// `func locked<T>(_ body: (State) -> T) -> T`: returns what its closure does.
  private func returnsHanded(_ function: Int) -> Bool {
    guard case .named(let name, nil) = symbols[function].type, generic[function]?.contains(name) == true,
      case .function(_, .named(name, nil)) = symbols[function].parameters?.last?.type
    else { return false }
    return true
  }

  /// The names in `<…>` after a declaration's own.
  private func generics(_ n: Int) -> [String] {
    let signature = symbols[n].signature
    guard let open = signature.firstIndex(where: { "<(:=".contains($0) }), signature[open] == "<" else { return [] }
    var out: [String] = []
    var level = 0, name = "", reading = true
    for c in signature[open...] {
      switch c {
      case "<", "(", "[": level += 1
      case ">", ")", "]": level -= 1
      case ",", ":", " ":
        if !name.isEmpty { reading = false }
        if c == ",", level == 1 {
          out.append(name)
          (name, reading) = ("", true)
        }
      default: if reading, level == 1 { name.append(c) }
      }
      if level == 0 { break }
    }
    if !name.isEmpty { out.append(name) }
    return out
  }

  /// What a call of a generic function returns, by what it is given. Nil when it isn't one.
  private func generic(_ part: ChainPart, _ receiver: Step, from: Int, at: Int, depth: Int) -> Step? {
    guard part.at >= 0, makers.contains(part.name), isSwift(fileOf[from]) else { return nil }
    let call = call(part, from: from, depth: depth)
    if case .type(let type, let known) = receiver {
      guard let function = member(part.name, of: type, call: call) else { return nil }
      return generic(function, part, known?.types ?? [:], from: from, depth: depth)
    }
    guard case .unknown = receiver, !part.name.isEmpty, !part.name.isCapitalized else { return nil }
    if let (local, owner) = local(part.name, from: from, at: at) {
      guard !local.generics.isEmpty, let parameters = local.parameters, case .type(let type)? = local.value?.chain.first?.value, mentions(type, local.generics) else { return nil }
      return fill(type, bound(parameters, local.generics, part, from: from, depth: depth), local.generics, from: owner, depth: depth + 1)
    }
    return named(part.name, from: from, at: at, call: call).flatMap { generic($0, part, from: from, depth: depth) }
  }

  private func generic(_ function: Int, _ part: ChainPart, _ known: [String: Step] = [:], from: Int, depth: Int) -> Step? {
    guard symbols[function].word == "func", let names = generic[function], let type = symbols[function].type, let parameters = symbols[function].parameters,
      mentions(type, names)
    else { return nil }
    let said = bound(parameters, names, part, from: from, depth: depth).merging(known) { $1 }
    return fill(type, said, names, from: function, depth: depth + 1)
  }

  private func mentions(_ type: TypeName, _ names: [String]) -> Bool {
    switch type {
    case .named(let name, let outer): return names.contains(outer ?? name)
    case .generic(let type, let given): return mentions(type, names) || given.contains { $0.map { mentions($0, names) } ?? false }
    case .list(let one): return one.map { mentions($0, names) } ?? false
    case .map(let one, let other), .result(let one, let other): return [one, other].contains { $0.map { mentions($0, names) } ?? false }
    case .parts(let parts): return parts.contains { $0.type.map { mentions($0, names) } ?? false }
    case .function, .value: return false
    }
  }

  /// A written type with its generic names replaced. One nobody says is known not to be a type of
  /// the repository's that has the same name.
  private func fill(_ type: TypeName, _ bound: [String: Step], _ names: [String], from: Int, depth: Int) -> Step {
    guard depth < Self.deepest else { return .unknown }
    func inner(_ type: TypeName?) -> Step { type.map { fill($0, bound, names, from: from, depth: depth + 1) } ?? .unknown }
    switch type {
    case .named(let name, nil) where names.contains(name): return bound[name] ?? .outside("T")
    case .list(let one): return .list(inner(one))
    case .map(let key, let value): return .map(inner(key), inner(value))
    case .parts(let parts): return .parts(parts.map { ($0.name, inner($0.type)) })
    case .result(let one, let failure): return .result(inner(one), inner(failure))
    case .generic(let type, let given):
      let whole = inner(type)
      guard case .type(let symbol, _) = whole, let own = generic[symbol], own.count == given.count else { return holding(whole, given.map(inner)) }
      return .type(symbol, Bound(Dictionary(zip(own, given.map(inner)), uniquingKeysWith: { a, _ in a })))
    default:
      let step = step(type, from: from, at: 0, depth: depth + 1)
      // A type inside a generic one shares its names.
      if case .type(let symbol, nil) = step, let own = generic[symbol], own.contains(where: { bound[$0] != nil }) { return .type(symbol, Bound(bound)) }
      return step
    }
  }

  /// What a call says its function's generic names are. `asking` is the closure that wants to know,
  /// which can't say it itself, nor can any after it.
  private func bound(
    _ parameters: [ScannedParameter], _ names: [String], _ part: ChainPart, asking: Int? = nil, from: Int, depth: Int
  ) -> [String: Step] {
    guard let call = call(at: Int(part.at), in: fileOf[from]) else { return [:] }
    var out: [String: Step] = [:]
    func bind(_ type: TypeName?, _ step: Step) {
      switch (type, step) {
      case (_, .unknown), (_, .outside(nil)): break
      case (.named(let name, nil), _):
        guard names.contains(name) else { break }
        // Of two that differ, what both are: `pick(cat, animal)` is an animal.
        if case .type(let one, _)? = out[name], case .type(let other, _) = step, one != other, !inherits(other, one) {
          out[name] = inherits(one, other) ? step : .unknown
        } else if out[name] == nil {
          out[name] = step
        }
      case (.list(let type), .list(let one)): bind(type, one)
      case (.map(let a, let b), .map(let one, let other)), (.result(let a, let b), .result(let one, let other)):
        bind(a, one)
        bind(b, other)
      case (.parts(let types), .parts(let steps)) where types.count == steps.count: for (a, b) in zip(types, steps) { bind(a.type, b.step) }
      case (.parts(let types), .object(let entries, let owner)) where types.count == entries.count:
        for (a, b) in zip(types, entries) { bind(a.type, value(b.value, from: owner, depth: depth + 1)) }
      default: break
      }
    }
    var n = 0
    for k in 0...call.others.count {
      guard let label = k == 0 ? call.labels?.first : call.others[k - 1].label else { continue }
      // A closure right after the name is among the others.
      if k == 0, call.first == nil, label != "_" { continue }
      let isTrailing = label == ScanState.trailing
      guard let at = parameters.indices.dropFirst(n).first(where: { n in
        guard isTrailing else { return parameters[n].label == label }
        if case .function = parameters[n].type { return true } else { return false }
      }) else { break }
      n = at + (parameters[at].repeats ? 0 : 1)
      if at == asking { break }
      guard let one = k == 0 ? call.first : call.others[k - 1].value, var type = parameters[at].type else { continue }
      var isClosure = isTrailing
      if case .closure? = one.chain[0].value { isClosure = true }
      if isClosure {
        guard case .function(_, let wanted?) = type else { continue }
        type = wanted
      } else if parameters[at].repeats, case .list(let each?) = type { type = each }
      guard mentions(type, names) else { continue }
      bind(type, given(k, one, to: Int(part.at), from: from, depth: depth + 1))
    }
    return out
  }

  private struct Given: Hashable {
    var file: Int
    var at: Int
    var number: Int
  }

  /// What a call is given, or for a closure what that returns. Followed once: calls inside calls
  /// ask for theirs, more than once each.
  private func given(_ n: Int, _ one: ScannedValue, to at: Int, from: Int, depth: Int) -> Step {
    var one = one
    if case .closure(let result)? = one.chain[0].value { one = result }
    guard at >= 0 else { return value(one, from: from, depth: depth + 1) }
    let key = Given(file: fileOf[from], at: at, number: n)
    switch known.given[key] {
    case .done(let step, let guessed)?:
      known.guessed = known.guessed || guessed
      return step
    case .busy?: return .unknown
    default:
      known.given[key] = .busy
      let before = known.guessed
      known.guessed = false
      let step = value(one, from: from, depth: depth + 1)
      known.given[key] = .done(step, guessed: known.guessed)
      known.guessed = known.guessed || before
      return step
    }
  }

  /// A step as a call, which looks up what it is given when that matters.
  private func call(_ part: ChainPart, from: Int, depth: Int) -> Call? {
    guard let labels = part.labels else { return nil }
    guard labels == ScanState.byName else { return Call(labels: labels, from: from, at: Int(part.at), depth: depth + 1) }
    let first = call(at: Int(part.at), in: fileOf[from])?.first
    return Call(labels: ["_"], first: first, from: from, at: Int(part.at), depth: depth + 1, isName: true)
  }

  /// The mention of the function a step calls, which has what it is given.
  private func call(at: Int, in file: Int) -> ScannedReference? {
    ScannedReference.index(at: at, in: scanned[file].file.references).map { scanned[file].file.references[$0] }
  }

  private func called(_ step: Step, depth: Int) -> Step {
    guard case .function(_, let result, let from, let at) = step else { return step }
    return result.map { self.step($0, from: from, at: at, depth: depth + 1) } ?? .unknown
  }

  /// What a written type is, where it is written.
  private func step(_ type: TypeName, from: Int, at: Int, depth: Int) -> Step {
    guard depth < Self.deepest else { return .unknown }
    func inner(_ type: TypeName?) -> Step { type.map { step($0, from: from, at: at, depth: depth + 1) } ?? .unknown }
    switch type {
    case .list(let one): return .list(inner(one))
    case .map(let key, let value): return .map(inner(key), inner(value))
    case .parts(let parts): return .parts(parts.map { ($0.name, inner($0.type)) })
    case .function(let given, let result): return .function(given, result, from: from, at: at)
    case .value(let name): return self.name(name, from: from, at: at, depth: depth + 1)
    case .result(let one, let failure): return .result(inner(one), inner(failure))
    case .generic(let type, let given):
      let whole = step(type, from: from, at: at, depth: depth + 1), given = given.map(inner)
      if let known = alias(type, given, whole, from: from, at: at, depth: depth) { return known }
      guard case .type(let symbol, _) = whole, let names = generic[symbol], names.count == given.count else { return holding(whole, given) }
      return .type(symbol, Bound(Dictionary(zip(names, given), uniquingKeysWith: { a, _ in a })))
    case .named("Self", _), .named("this", _): return enclosingType(from).map { .type($0) } ?? .unknown
    case .named(let name, let outer):
      var found: Int?
      if let outer {
        if !isSwift(fileOf[from]), let (to, all) = imported[fileOf[from]][outer], all == "*" {
          found = exported(name, from: to)
        } else if let type = self.type(outer, from: from, at: at, depth: depth) {
          found = members[type]?[name]?.first(where: isType)
        } else if let added = foreign[name], symbols[added].signature.contains(outer + "." + name), named(outer, from: from, at: at) == nil {
          // `NSAttributedString.Key`, which the repository only adds to.
          found = added
        }
      } else {
        found = named(name, from: from, at: at)
      }
      if found == nil, name == "Context", outer == nil, let context = context(in: from, depth: depth + 1) { return context }
      return found.flatMap { isType($0) ? into($0, depth: depth + 1) : nil } ?? .outside(name)
    }
  }

  /// A type of the system's with what it holds, when it is one that is asked for that.
  private func holding(_ whole: Step, _ given: [Step]) -> Step {
    guard case .outside(let name?) = whole, name == "Unmanaged" || name == "NSHashTable", given.count == 1 else { return whole }
    if case .unknown = given[0] { return whole }
    return .holder(name, given[0])
  }

  /// The type `Outer.Middle` is, through other names of either.
  private func type(_ path: String, from: Int, at: Int, depth: Int) -> Int? {
    var found: Int?
    for name in path.split(separator: ".") {
      let next = found.map { members[$0]?[String(name)]?.first(where: isType) } ?? named(String(name), from: from, at: at)
      guard let next, isType(next), case .type(let type, _) = into(next, depth: depth + 1) else { return nil }
      found = type
    }
    return found
  }

  /// What a view made of an AppKit one is updated with: its own coordinator, and the environment.
  private func context(in symbol: Int, depth: Int) -> Step? {
    guard isSwift(fileOf[symbol]), let type = enclosingType(symbol), let make = members[type]?["makeCoordinator"]?.first else { return nil }
    return .parts([("coordinator", into(make, depth: depth)), ("environment", foreign["EnvironmentValues"].map { .type($0) } ?? .outside(nil))])
  }

  /// One step on: a member, one of a list, what a call with a closure returns.
  private func step(_ step: Step, _ part: ChainPart, from: Int, depth: Int, after chain: ArraySlice<ChainPart> = []) -> Step {
    guard depth < Self.deepest else { return .unknown }
    let name = part.name
    func result(of element: Step) -> Step { self.result(part, of: element, from: from, depth: depth) }
    func flat(_ step: Step) -> Step {
      if name == "flatMap", case .list = step { return step }
      return .list(step)
    }
    let maps = ["map", "flatMap", "compactMap"].contains(name)

    if name == "init" { return step }
    if name == "wrappedValue", isSwift(fileOf[from]) {
      // `Binding<Foo>` is read as a `Foo`.
      if case .type(let type, _) = step, member(name, of: type) != nil {} else { return step }
    }
    if case .type(let type) = part.value, part.call {
      if name.hasPrefix("decode") { return self.step(type, from: from, at: 0, depth: depth + 1) }
      // A generic function given `Foo.self` returns one, or a list of them.
      var plain = part
      plain.value = nil
      let given = { self.step(type, from: from, at: 0, depth: depth + 1) }
      switch called(self.step(step, plain, from: from, depth: depth + 1), depth: depth) {
      case .outside(let name?) where name.count == 1: return given()
      case .list(.outside(let name?)) where name.count == 1: return .list(given())
      case .outside(nil), .unknown: return .unknown
      case let other: return other
      }
    }
    if name.hasPrefix("[") {
      switch step {
      case .list(let one): return one
      case .map(let key, let value): return name != "[for]" && name != "[map]" ? value : .parts([("key", key), ("value", value)])
      case .type(let type, _) where name == "[list]" || name == "[map]":
        // `JSON` written as a list or dictionary: by the `init` that is for.
        let taken = members[type]?["init"]?.lazy.compactMap { n in
          self.symbols[n].parameters?.first { $0.label == (name == "[map]" ? "dictionaryLiteral" : "arrayLiteral") }?.type.map { (type: $0, from: n) }
        }
        guard let all = taken.map(Array.init), all.count == 1, case .list(let one?) = all[0].type else { return .unknown }
        let step = self.step(one, from: all[0].from, at: 0, depth: depth + 1)
        if case .parts(let pair) = step, pair.count == 2 { return .parts([("key", pair[0].step), ("value", pair[1].step)]) }
        return step
      case .type(let type, _) where name == "[for]":
        // A sequence of the repository's own says what it is of, if anything does.
        return members[type]?["Element"]?.first(where: isType).map { into($0, depth: depth + 1) } ?? .unknown
      case .type(let type, _):
        let labels = name == "[]" ? ["_"] : name.dropFirst().dropLast().split(separator: ":").map(String.init)
        return member("subscript", of: type, call: Call(labels: labels, from: from)).map { into($0, depth: depth + 1) } ?? .unknown
      case .outside: return .outside(nil)
      default: return .unknown
      }
    }
    if name.hasPrefix("."), name.count > 1 {
      let choice = String(name.dropFirst())
      if choice == "some" { return .parts([("", step)]) }
      if case .result(let one, let failure) = step { return .parts([("", choice == "failure" ? failure : one)]) }
      guard case .type(let type, _) = step, let carried = symbols[type].cases[choice] else { return .unknown }
      return self.step(carried, from: type, at: 0, depth: depth + 1)
    }

    let call = call(part, from: from, depth: depth)
    switch step {
    case .type(let type, _):
      let asking = Asking(from: from, receiver: chain)
      if let symbol = member(name, of: type, call: call, asking) {
        if isCase(name, not: symbol, of: type, asking) { return step }
        if case .type(_, let bound) = step, let names = generic[type], !isType(symbol), let written = symbols[symbol].type, bound != nil || mentions(written, names) {
          return fill(written, bound?.types ?? [:], names, from: symbol, depth: depth + 1)
        }
        return into(symbol, depth: depth + 1)
      }
      if let field = field(name, of: type) { return self.step(field.type, from: field.owner, at: 0, depth: depth + 1) }
      if maps || name == "then" { return result(of: step) }
      if symbols[type].cases[name] != nil { return step }
      if name == "allCases", symbols[type].word == "enum", isSwift(fileOf[type]) { return .list(step) }
      if let symbol = call == nil ? backing(name, of: type) : optional(name, of: type, call: call, from: fileOf[from]) { return into(symbol, depth: depth + 1) }
      guard symbols[type].kind == .extension else { return .unknown }
      return Self.gives[symbols[type].name]?[name].map { self.step(.named($0, outer: nil), from: from, at: 0, depth: depth + 1) } ?? .outside(nil)
    case .parts(let parts):
      if let one = parts.first(where: { $0.name == name }) { return one.step }
      if let n = Int(name), parts.indices.contains(n) { return parts[n].step }
      return maps || name == "then" ? result(of: step) : .unknown
    case .result(let one, let failure):
      switch name {
      case "get", "value": return one
      case "map": return .result(result(of: one), failure)
      case "flatMap": return result(of: one)
      case "mapError": return .result(one, .unknown)
      default: return foreign["Result"].flatMap { member(name, of: $0) }.map { into($0, depth: depth + 1) } ?? .outside(nil)
      }
    case .object(let entries, let owner):
      let n = Int(name) ?? -1
      return (entries.first { $0.name == name } ?? (entries.indices.contains(n) ? entries[n] : nil)).map { value($0.value, from: owner, depth: depth + 1) } ?? .unknown
    case .module(let file):
      if name == "then" { return result(of: step) }
      return exported(name, from: file).map { into($0, depth: depth + 1) } ?? .unknown
    case .list(let one):
      if Self.elementNames.contains(name) || Int(name) != nil { return one }
      if Self.sameNames.contains(name) { return step }
      if name == "indices" { return .list(.outside("Int")) }
      if maps { return flat(result(of: one)) }
      if name == "joined", part.call, part.labels?.isEmpty != false, isSwift(fileOf[from]) {
        switch one {
        case .list: return one
        case .map: return .list(self.step(one, .each, from: from, depth: depth + 1))
        default: return .unknown
        }
      }
      if name == "enumerated" { return .list(.parts([("offset", .outside("Int")), ("element", one)])) }
      return .unknown
    case .map(let key, let value):
      let pair = Step.parts([("key", key), ("value", value)])
      switch name {
      case "keys": return .list(key)
      case "values": return .list(value)
      case "get", "removeValue", "updateValue", "object": return value
      case "filter", "merging", "set": return step
      case "mapValues": return .map(key, result(of: value))
      case "sorted", "entries": return .list(pair)
      default: return maps ? flat(result(of: pair)) : Self.elementNames.contains(name) ? pair : .unknown
      }
    case .holder(let holder, let one):
      return Self.held(name, by: holder, one) ?? self.step(bare(step), part, from: from, depth: depth + 1, after: chain)
    case .outside, .unknown, .function:
      // Only a list has `compactMap`, whatever the list is of.
      if name == "compactMap", case .returns = part.value { return .list(result(of: .unknown)) }
      // Only where nothing says what it is asked of: a type with a name can be told to be another.
      if case .outside(nil) = step, part.call, part.at >= 0, isSwift(fileOf[from]), let added = added(name, to: nil, call: call, Asking(from: from, receiver: chain)) {
        // What follows is matched by name too.
        self.known.guessed = true
        return generic(added, part, from: from, depth: depth) ?? into(added, depth: depth + 1)
      }
      // `lock.withLock { … }` is whatever the closure returns.
      if !maps, case .returns = part.value {
        return name == "detached" ? .result(result(of: .unknown), .unknown) : result(of: .unknown)
      }
      guard case .outside(let known) = step else { return .unknown }
      if let added = onView(name, of: known, call: call) { return into(added, depth: depth + 1) }
      if let known, let type = Self.gives[known]?[name] { return self.step(.named(type, outer: nil), from: from, at: 0, depth: depth + 1) }
      // An optional string's, say: not a list's.
      if known != nil, name == "map" || name == "flatMap" { return result(of: step) }
      return .outside(nil)
    }
  }

  /// A field of an interface or object type, which has no declaration of its own on the map.
  private func field(_ name: String, of type: Int) -> (type: TypeName, owner: Int)? {
    guard !isSwift(fileOf[type]) else { return nil }
    var next = [type]
    var seen: Set<Int> = [type]
    while let type = next.popLast() {
      if case .parts(let parts) = symbols[type].type, let found = parts.first(where: { $0.name == name })?.type { return (found, type) }
      for parent in (parents[type] ?? []).reversed() where seen.insert(parent).inserted { next.append(parent) }
    }
    return nil
  }

  /// What a closure is given, by the function it is handed to.
  private func parameter(_ p: ClosureParameter, from: Int, depth: Int) -> Step {
    guard depth < Self.deepest, let last = p.callee.chain.last else { return .unknown }
    if let (value, label) = p.passed, p.index == 0 || last.name == "onChange", isSystems(p.callee, label: label, from: from, depth: depth) {
      return self.value(value, from: from, depth: depth + 1)
    }
    if p.label == "[keyPath]" { return value(p.callee, from: from, depth: depth + 1) }
    if let first = p.first {
      let list = value(first, from: from, depth: depth + 1)
      if last.name != "Dictionary", case .type = list {
        return one(of: value(ScannedValue(chain: first.chain + [.each], at: first.at), from: from, depth: depth + 1), p, last.name, from: from, depth: depth)
      }
      if last.name == "Dictionary", p.count == 2 {
        // Two values of one key, not a key and its value.
        if p.label == "uniquingKeysWith" { return step(step(list, .each, from: from, depth: depth + 1), ChainPart(name: "1"), from: from, depth: depth + 1) }
        if p.label == nil, case .list = list { return .unknown }
      }
      return one(of: step(list, .each, from: from, depth: depth + 1), p, last.name, from: from, depth: depth)
    }
    if !p.assigned, last.name.lowercased() == "environment", let values = foreign["EnvironmentValues"] { return .type(values) }
    if !p.assigned, p.callee.chain.count > 1 {
      let receiver = value(ScannedValue(chain: Array(p.callee.chain.dropLast()), at: p.callee.at), from: from, depth: depth + 1)
      if last.isDirect, last.name == "map" || last.name == "flatMap",
        isOptional(ScannedValue(chain: Array(p.callee.chain.dropLast()), at: p.callee.at), receiver, from: from, depth: depth)
      { return p.index == 0 && p.count <= 1 ? receiver : .unknown }
      switch receiver {
      case .list(let element): return one(of: element, p, last.name, from: from, depth: depth)
      case .map(let key, let value):
        if ["mapValues", "compactMapValues", "merging", "merge"].contains(last.name) { return value }
        if last.name == "forEach", !isSwift(fileOf[from]) { return p.index == 0 ? value : p.index == 1 ? key : .unknown }
        return one(of: .parts([("key", key), ("value", value)]), p, last.name, from: from, depth: depth)
      case .result(let one, let failure): return last.name == "mapError" ? failure : one
      default: break
      }
      if ["map", "flatMap", "then"].contains(last.name), p.index == 0 {
        // An optional's own, or a promise's.
        if case .type(let type, _) = receiver, member(last.name, of: type) != nil {} else {
          return p.count > 1 ? step(receiver, ChainPart(name: "0"), from: from, depth: depth + 1) : receiver
        }
      }
    }
    guard case .function(let given, _, let owner, let at) = argument(p, from: from, depth: depth) else { return observing(p, from: from, depth: depth) }
    guard given.indices.contains(p.index), let type = given[p.index] else { return .unknown }
    if let known = generic(type, p, of: owner, from: from, depth: depth) { return known }
    if p.others.isEmpty, !p.assigned, let names = generic[owner], mentions(type, names), let parameters = symbols[owner].parameters, symbols[owner].name == last.name {
      return fill(type, bound(parameters, names, last, asking: place(parameters, p), from: from, depth: depth), names, from: owner, depth: depth + 1)
    }
    return step(type, from: owner, at: at, depth: depth + 1)
  }

  /// Whether a call with this label can't be of a function of the repository's.
  private func isSystems(_ callee: ScannedValue, label: String, from: Int, depth: Int) -> Bool {
    guard isSwift(fileOf[from]), let last = callee.chain.last, local(last.name, from: from, at: callee.at) == nil || callee.chain.count > 1 else { return false }
    func has(_ n: Int) -> Bool {
      if ["var", "let"].contains(symbols[n].word) { if case .function = symbols[n].type { return true } else { return false } }
      return symbols[n].parameters?.contains { $0.label == label } ?? true
    }
    let own = ((anywhere[true]?[last.name] ?? []) + (globals[last.name] ?? []) + (hiddenHere[last.name] ?? [])).contains(where: has)
    if own { return false }
    if callee.chain.count == 1 { return named(last.name, from: from, at: callee.at) == nil }
    // What it is asked of isn't what it hands on.
    let guessed = known.guessed
    defer { known.guessed = guessed }
    if case .type(let type, _) = value(ScannedValue(chain: Array(callee.chain.dropLast()), at: callee.at), from: from, depth: depth + 1) {
      return member(last.name, of: type) == nil
    }
    return true
  }

  /// `withMutation(keyPath: \.items)`, which `@Observable` writes, and the system's others whose
  /// key paths are always of what they are asked of.
  private func observing(_ p: ClosureParameter, from: Int, depth: Int) -> Step {
    guard !p.assigned, isSwift(fileOf[from]), let last = p.callee.chain.last else { return .unknown }
    let isObservable = p.label == "keyPath" && ["access", "withMutation"].contains(last.name)
    guard isObservable || (last.name == "observe" && p.argument == 0) || (last.name == "publisher" && p.label == "for") else { return .unknown }
    guard p.callee.chain.count > 1 else {
      guard named(last.name, from: from, at: p.callee.at) == nil, local(last.name, from: from, at: p.callee.at) == nil else { return .unknown }
      return enclosingType(from).map { .type($0) } ?? .unknown
    }
    let receiver = value(ScannedValue(chain: Array(p.callee.chain.dropLast()), at: p.callee.at), from: from, depth: depth + 1)
    switch receiver {
    case .type(let type, _): return member(last.name, of: type) == nil ? receiver : .unknown
    case .outside("ObservationRegistrar") where isObservable:
      return p.others.first.map { value($0.value, from: from, depth: depth + 1) } ?? .unknown
    default: return .unknown
    }
  }

  /// `T` in `trim<T>(_ list: [T], date: KeyPath<T, Date>)`: what the call's other arguments say.
  /// Nil when it isn't such a name.
  private func generic(_ type: TypeName, _ p: ClosureParameter, of function: Int, from: Int, depth: Int) -> Step? {
    guard !p.others.isEmpty, case .named(var name, let outer) = type, let last = p.callee.chain.last, let parameters = symbols[function].parameters,
      symbols[function].name == "init" || (symbols[function].name == last.name && (p.callee.chain.count > 1 || local(last.name, from: from, at: p.callee.at) == nil))
    else { return nil }
    if let outer {
      guard name == "Element" else { return nil }
      name = outer
    }
    guard generic[function]?.contains(name) == true else { return nil }
    func bound(_ type: TypeName?, _ step: Step) -> Step? {
      switch (type, step) {
      case (_, .unknown), (_, .outside): return nil
      case (.named(name, nil), _): return step
      case (.list(let type), .list(let one)): return bound(type, one)
      case (.map(let a, let b), .map(let key, let value)): return bound(a, key) ?? bound(b, value)
      default: return nil
      }
    }
    var n = 0
    for (label, value) in p.others {
      guard let at = parameters[n...].firstIndex(where: { $0.label == label }) else { return .unknown }
      n = at + (parameters[at].repeats ? 0 : 1)
      guard let found = bound(parameters[at].type, self.value(value, from: from, depth: depth + 1)) else { continue }
      guard outer != nil else { return found }
      if case .list(let one) = found { return one }
    }
    return .unknown
  }

  /// What a call takes where this is given to it.
  private func argument(_ p: ClosureParameter, from: Int, depth: Int) -> Step {
    guard depth < Self.deepest, let last = p.callee.chain.last else { return .unknown }
    if p.assigned { return value(p.callee, from: from, depth: depth + 1) }
    if p.argument == nil || p.argument == 0, let type = Self.takes[last.name]?[p.label ?? "_"], isSwift(fileOf[from]),
      isSystems(p.callee, label: p.label ?? "_", from: from, depth: depth)
    { return step(type, from: from, at: p.callee.at, depth: depth + 1) }
    var labels = p.labels ?? p.label.map { [$0] }
    if labels == nil, isSwift(fileOf[from]) { labels = last.labels ?? [ScanState.trailing] }
    let call = labels.map { Call(labels: $0, from: from) }
    var function: Int?
    var written: Step?
    if last.name == "init" || p.callee.chain.count == 1, last.name.isEmpty || last.name == "init" {
      if case .type(let type, _) = value(ScannedValue(chain: last.name == "init" ? Array(p.callee.chain.dropLast()) : p.callee.chain, at: p.callee.at), from: from, depth: depth + 1) { function = type }
    } else if p.callee.chain.count == 1 {
      if let (one, owner) = local(last.name, from: from, at: p.callee.at), let taken = one.parameters {
        // Overloads in one block can't be told apart here.
        let same = symbols[owner].locals[last.name]?.filter { $0.visible == one.visible && $0.parameters != nil }.count
        return same == 1 ? handing(taken, p).map { step($0, from: owner, at: p.callee.at, depth: depth + 1) } ?? .unknown : .unknown
      }
      function = named(last.name, from: from, at: p.callee.at, call: call)
      if function == nil { written = name(last.name, from: from, at: p.callee.at, depth: depth + 1) }
    } else {
      let receiver = value(ScannedValue(chain: Array(p.callee.chain.dropLast()), at: p.callee.at), from: from, depth: depth + 1)
      switch bare(receiver) {
      case .result(let one, let failure): return last.name == "success" ? one : last.name == "failure" ? failure : .unknown
      case .list(let element): return ["append", "insert", "contains", "firstIndex", "lastIndex", "push", "includes"].contains(last.name) ? element : .unknown
      case .type(let type, _):
        let asking = Asking(from: from, receiver: p.callee.chain.dropLast())
        function = member(last.name, of: type, call: call, asking)
        if function.map({ isCase(last.name, not: $0, of: type, asking) }) ?? true, case .parts(let carried) = symbols[type].cases[last.name] {
          // `.moved(to: .start)`: what the case carries.
          let one = p.label.map { label in carried.first { $0.name == label } } ?? p.argument.flatMap { carried.indices.contains($0) ? carried[$0] : nil }
          return one?.type.map { step($0, from: type, at: 0, depth: depth + 1) } ?? .unknown
        }
        if function == nil, let field = field(last.name, of: type) { written = step(field.type, from: field.owner, at: 0, depth: depth + 1) }
      case .module(let file): function = exported(last.name, from: file)
      case .outside, .unknown:
        // A view's type has a name of its own, and has what is added to `View`.
        guard isSwift(fileOf[from]), let added = added(last.name, to: nil, call: call, Asking(from: from, receiver: p.callee.chain.dropLast())),
          symbols[added].parent.map({ symbols[$0].name }) == "View" || isVague(receiver)
        else { return .unknown }
        self.known.guessed = true
        function = added
      default: return .unknown
      }
    }
    if let written {
      guard case .function(let given, _, let owner, let at) = written, let n = p.argument ?? given.indices.last, given.indices.contains(n), let type = given[n]
      else { return .unknown }
      return step(type, from: owner, at: at, depth: depth + 1)
    }
    guard var function else { return .unknown }
    if isType(function) {
      guard case .type(let type, _) = into(function, depth: depth + 1) else { return .unknown }
      guard let made = members[type]?["init"]?.first(where: { handing(symbols[$0].parameters, p) != nil }) else {
        // Made from its properties: the one with the label, or the last that is a closure.
        guard symbols[type].word == "struct", !symbols[type].hasInit, let own = members[type] else { return .unknown }
        if let label = p.label { return own[label]?.first { symbols[$0].kind == .value }.map { into($0, depth: depth + 1) } ?? .unknown }
        guard p.argument == nil else { return .unknown }
        let given = last.labels ?? []
        let closures = own.values.joined().filter { n in
          if case .function = symbols[n].type { return symbols[n].kind == .value && !given.contains(symbols[n].name) }
          return false
        }
        // As many closures as there are left to give: this is the first.
        let isFirst = given.filter { $0 == ScanState.trailing }.count == closures.count
        return (isFirst ? closures.min() : closures.max()).map { into($0, depth: depth + 1) } ?? .unknown
      }
      function = made
    }
    if symbols[function].kind == .value, case .function(let given, _, let owner, let at) = into(function, depth: depth + 1) {
      guard let n = p.argument ?? given.indices.last, given.indices.contains(n), let type = given[n] else { return .unknown }
      return step(type, from: owner, at: at, depth: depth + 1)
    }
    guard let parameters = symbols[function].parameters, let type = handing(parameters, p) else { return .unknown }
    if let names = generic[function], mentions(type, names) {
      // `t.eq(place, .root)`: by what is given before it.
      return fill(type, bound(parameters, names, last, asking: place(parameters, p), from: from, depth: depth), names, from: function, depth: depth + 1)
    }
    return step(type, from: function, at: 0, depth: depth + 1)
  }

  /// The type of the parameter of a function that the closure is given as.
  private func handing(_ parameters: [ScannedParameter]?, _ p: ClosureParameter) -> TypeName? {
    guard let all = parameters, let n = place(all, p) else { return nil }
    if p.label == nil, p.argument != nil, all[n].repeats, case .list(let one) = all[n].type { return one }
    return all[n].type
  }

  /// Which parameter that is.
  private func place(_ all: [ScannedParameter], _ p: ClosureParameter) -> Int? {
    if let label = p.label { return all.firstIndex { $0.label == label } }
    if let argument = p.argument, let labels = p.labels {
      // Counted by the labels before it, because the ones with a default can be left out.
      var at = 0
      for (n, label) in labels.enumerated() where n <= argument {
        if n > 0, label == "_", all.indices.contains(at - 1), all[at - 1].repeats { continue }
        guard let next = all[at...].firstIndex(where: { $0.label == label }) else { return nil }
        at = next + 1
      }
      return argument < labels.count && at > 0 ? at - 1 : nil
    }
    if let argument = p.argument { return all.indices.contains(argument) && all[argument].label == "_" ? argument : nil }
    // The first closure after the brackets goes to the first function left that has to be given.
    var left = Array(all.indices)
    for label in p.callee.chain.last?.labels ?? [] where label != ScanState.trailing {
      if let at = left.firstIndex(where: { all[$0].label == label }), !all[left[at]].repeats { left.remove(at: at) }
    }
    let closures = left.filter { if case .function = all[$0].type { return true } else { return false } }
    return closures.first { !all[$0].hasDefault } ?? closures.last ?? all.indices.last
  }

  /// What a function over a list gives its closure of `element`.
  private func one(of element: Step, _ p: ClosureParameter, _ name: String, from: Int, depth: Int) -> Step {
    if name == "reduce" { return p.index == 1 ? element : .unknown }
    if ["sorted", "sort", "min", "max", "toSorted"].contains(name) { return element }
    guard p.count > 1, isSwift(fileOf[from]) else { return p.index == 0 ? element : .unknown }
    switch element {
    case .parts, .object: return step(element, ChainPart(name: String(p.index)), from: from, depth: depth + 1)
    default: return .unknown
    }
  }
}

extension CodeMap.Link {
  fileprivate mutating func add(_ line: Int, _ certain: Bool) {
    if lines.last != line { lines.append(line) }
    self.certain = self.certain || certain
  }
}

/// One slot per part, each written by one iteration.
private final class LinkParts: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var all: [[CodeMap.Link]]
  init(count: Int) { all = Array(repeating: [], count: count) }
  func set(_ n: Int, _ links: [CodeMap.Link]) { lock.withLock { all[n] = links } }
}
