import Foundation

/// Puts the scanned files together: works out which declaration each mentioned name is.
struct CodeMapBuilder {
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
  /// Where each file's locals start among everybody's.
  private var localBase: [Int] = []
  private var known = StepCache()

  init(_ scanned: [(path: String, file: ScannedFile)], modules: ScriptModules) {
    self.scanned = scanned
    swift = scanned.map { $0.path.hasSuffix(".swift") }
    self.modules = modules
  }

  private func isSwift(_ file: Int) -> Bool { swift[file] }

  mutating func build(into map: inout CodeMap) {
    for (f, entry) in scanned.enumerated() {
      base.append(symbols.count)
      localBase.append(known.locals.count)
      known.locals += Array(repeating: .new, count: entry.file.locals)
      fileByPath[entry.path] = f
      for var symbol in entry.file.symbols {
        symbol.parent = symbol.parent.map { $0 + base[f] }
        hasSubscripts = hasSubscripts || symbol.name == "subscript"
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

    // Where the time goes, so it is shared out. How is fixed, not up to the machine: the order
    // things are first asked in can decide what is found, and the same code has to give one map.
    let parts = shares(12)
    let found = LinkParts(count: parts.count)
    DispatchQueue.concurrentPerform(iterations: parts.count) { n in
      var one = self
      one.known = StepCache(symbols: known.symbols.count, locals: known.locals.count)
      one.exports = ExportCache()
      found.set(n, one.links(of: parts[n]))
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
        guard var hit = resolve(r, in: f) else { continue }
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
    let call = r.labels.map { Call(labels: $0, first: r.first, others: r.others, from: from) }
    if r.receiver.isEmpty {
      return named(r.name, from: from, at: r.at, call: call).map { Hit(symbol: $0) }
    }
    let asking = Asking(from: from, receiver: r.receiver[...])
    let isSubscript = r.name == "subscript"
    if isSubscript, !hasSubscripts { return nil }
    switch value(ScannedValue(chain: r.receiver, at: r.at), from: from) {
    case .type(let type):
      if r.sets {
        guard symbols[type].word == "struct", !symbols[type].hasInit else { return nil }
        return members[type]?[r.name]?.first { symbols[$0].kind == .value && !symbols[$0].isStatic }.map { Hit(symbol: $0) }
      }
      guard let hit = member(r.name, of: type, call: call, asking) ?? (call == nil ? backing(r.name, of: type) : optional(r.name, of: type, call: call, from: file))
      else { return nil }
      // What the repository adds to `String` can share a name with what `String` has.
      if symbols[type].kind == .extension, let labels = r.labels, spare(hit, labels) == nil { return nil }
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
      // `Text("a").card()`: what the repository adds to a type of the system's.
      guard isSwift(file), !isSubscript, r.role == .calls, !implicit(r.receiver[...]), name.map({ !Self.plain.contains($0) }) ?? true,
        !Self.common.contains(r.name)
      else { return nil }
      let candidates = ((anywhere[true]?[r.name] ?? []) + hidden(r.name, in: file)).filter {
        reaches($0, from: file) && callable($0, call: call) && guessable($0, asking)
      }
      guard let parent = candidates.first.flatMap({ symbols[$0].parent }), symbols[parent].kind == .extension,
        symbols[owning(parent)].kind == .extension, candidates.allSatisfy({ symbols[$0].parent.map(owning) == owning(parent) })
      else { return nil }
      return pick(candidates, call: call, near: file).map { Hit(symbol: $0, certain: false) }
    case .list where isSwift(file):
      return Self.lists.lazy.compactMap { foreign[$0].flatMap { member(r.name, of: $0, call: call) } }.first.map { Hit(symbol: $0) }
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
    var asking = Asking(from: from)
    while let n = scope {
      if isType(n) {
        if let hit = member(name, of: owning(n), call: call, asking), !asking.around || symbols[hit].isStatic || isType(hit) { return hit }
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
    // Nested in what it is mentioned in, or beside it.
    var scope: Int? = from
    while let n = scope {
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
        if call == nil, symbols[n].word != "func" { values.append(n) }
      }
      for left in [values, asked, seen] where !left.isEmpty {
        candidates = left
        break
      }
      guard candidates.count > 1 else { return candidates.first }
    }
    var fitting = call.map { call in candidates.compactMap { n in spare(n, call.labels).map { (symbol: n, spare: $0) } } } ?? []
    if fitting.count > 1, let call, isSwift(file) {
      // What the labels and the number of arguments decide by themselves.
      if fitting.contains(where: { symbols[$0.symbol].parameters != nil }) { fitting = fitting.filter { !isNeverCalled($0.symbol, with: call.labels) } }
      let whole = fitting.filter { isWhole($0.symbol, call.labels) }
      if !whole.isEmpty { fitting = whole }
    }
    if fitting.count > 1, let call {
      var given = call.others.map { (label: Optional($0.label), value: $0.value) }
      if let first = call.first { given.insert((call.labels.first, first), at: 0) }
      for (label, one) in given where fitting.count > 1 {
        let given = value(one, from: call.from)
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
    case .type(let type): return member("callAsFunction", of: type) == nil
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
    if label == ScanState.trailing {
      // What a closure returns, against what the function says it has to.
      for one in parameters {
        guard let type = one.type, case .function(_, let result, let from, let at) = step(type, from: n, at: 0, depth: 1) else { continue }
        wanted = result.map { step($0, from: from, at: at, depth: 1) } ?? .unknown
        break
      }
    } else {
      guard let first = parameters.first(where: { $0.label == label }) ?? parameters.first, let type = first.type else { return nil }
      wanted = step(type, from: n, at: 0, depth: 1)
      if first.repeats, case .list(let one) = wanted { wanted = one }
    }
    switch (given, wanted) {
    case (.unknown, _), (_, .unknown), (.outside(nil), _), (_, .outside(nil)): return nil
    case (_, .outside(let name?)) where name.count == 1: return nil  // `T`
    case (.object, .parts): return true
    case (.type(let a), .type(let b)):
      if a == b { return true }
      var next = parents[a] ?? [], seen: Set<Int> = []
      while let one = next.popLast() {
        guard seen.insert(one).inserted else { continue }
        if one == b { return true }
        next += parents[one] ?? []
      }
      return false
    case (.outside(let a), .outside(let b)): return a == b || (a == "Int" && ["Double", "CGFloat", "TimeInterval"].contains(b)) ? true : nil
    case (.list, .list), (.map, .map), (.function, .function), (.parts, .parts), (.result, .result): return true
    case (.type(let a), .outside(let b)): return symbols[a].name == b ? true : b.map { $0.count > 1 } == true ? false : nil
    default: return false
    }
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
    case type(Int)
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
    /// Known, and not declared here: a string, a framework's view. With its name where it is written.
    case outside(String?)
    case unknown
  }

  /// Each value is followed once, however often it is mentioned.
  private final class StepCache {
    enum Entry {
      case new, busy
      case done(Step)
    }
    var symbols: [Entry] = []
    var locals: [Entry] = []
    init(symbols: Int = 0, locals: Int = 0) {
      self.symbols = Array(repeating: .new, count: symbols)
      self.locals = Array(repeating: .new, count: locals)
    }
  }

  private static let elementNames: Set<String> = [
    "first", "last", "randomElement", "popLast", "removeLast", "removeFirst", "min", "max", "find", "findLast", "pop", "shift", "at", "remove",
  ]
  private static let sameNames: Set<String> = [
    "filter", "sorted", "sort", "reversed", "reverse", "prefix", "suffix", "dropFirst", "dropLast", "slice", "values", "shuffled", "lazy",
    "toSorted", "toReversed", "concat", "union", "intersection", "subtracting",
  ]
  /// The system's types whose extensions a list has.
  private static let lists = ["Array", "Collection", "Sequence"]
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
      step = name(head.name, from: from, at: value.at, call: head.labels.map { Call(labels: $0, from: from) }, depth: depth + 1)
    }
    if head.call {
      step = called(step, depth: depth)
      // `useState(() => new Store())`
      if case .returns(let one) = head.value {
        let made = self.value(one, from: from, depth: depth + 1)
        switch head.name {
        case "useState": step = .parts([("", made)])
        case "Task": step = .result(made, .unknown)
        case "Result":
          // A type of the repository's can have the name, and be made with a closure too.
          if case .outside = step { step = .result(made, .outside(nil)) }
        default: step = made
        }
      } else if case .given(let given) = head.value {
        step = put(together: given, by: head, step, from: from, at: value.at, depth: depth + 1)
      }
      if case .handed(let one) = head.value, let function = named(head.name, from: from, at: value.at), returnsHanded(function) {
        step = self.value(one, from: from, depth: depth + 1)
      }
    }
    for n in value.chain.indices.dropFirst() {
      let part = value.chain[n], before = step
      if case .type = step {
        step = self.step(step, part, from: from, depth: depth + 1, after: value.chain[..<n])
      } else {
        step = self.step(step, part, from: from, depth: depth + 1)
      }
      if part.call { step = called(step, depth: depth) }
      if case .handed(let one) = part.value, case .type(let type) = before, let function = member(part.name, of: type), returnsHanded(function) {
        step = self.value(one, from: from, depth: depth + 1)
      }
    }
    return step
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
    case .object(let entries): return .object(entries, from: from)
    case .module(let path): return module(path, from: fileOf[from]).map { .module($0) } ?? .outside(nil)
    case .parameter(let one): return parameter(one, from: from, depth: depth)
    case .argument(let one): return argument(one, from: from, depth: depth)
    case .like(let one): return self.value(one, from: from, depth: depth)
    case .returned: return into(from, depth: depth)
    case .sum(let one, let other):
      let first = self.value(one, from: from, depth: depth)
      if case .list(let each) = first {
        if case .unknown = each {} else { return first }
      }
      let second = self.value(other, from: from, depth: depth)
      if case .list = second { return second }
      return .unknown
    case .returns, .path, .given, .handed, nil: return .unknown
    }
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
    return name.isCapitalized ? .outside(name) : .unknown
  }

  private func once(_ cache: ReferenceWritableKeyPath<StepCache, [StepCache.Entry]>, _ n: Int, _ find: () -> Step) -> Step {
    switch known[keyPath: cache][n] {
    case .done(let step): return step
    case .busy: return .unknown  // Said in terms of itself.
    case .new:
      known[keyPath: cache][n] = .busy
      let step = find()
      known[keyPath: cache][n] = .done(step)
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
    guard case .named(let name, nil) = symbols[function].type, generics(function).contains(name),
      case .function(_, .named(name, nil)) = symbols[function].parameters?.last?.type
    else { return false }
    return true
  }

  /// The names in `<…>` after a declaration's own.
  private func generics(_ n: Int) -> Set<String> {
    let signature = symbols[n].signature
    guard let open = signature.firstIndex(where: { "<(:".contains($0) }), signature[open] == "<" else { return [] }
    var out: Set<String> = []
    var level = 0, name = "", reading = true
    for c in signature[open...] {
      switch c {
      case "<", "(", "[": level += 1
      case ">", ")", "]": level -= 1
      case ",", ":", " ":
        if !name.isEmpty { reading = false }
        if c == ",", level == 1 {
          out.insert(name)
          (name, reading) = ("", true)
        }
      default: if reading, level == 1 { name.append(c) }
      }
      if level == 0 { break }
    }
    if !name.isEmpty { out.insert(name) }
    return out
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

  /// The type `Outer.Middle` is, through other names of either.
  private func type(_ path: String, from: Int, at: Int, depth: Int) -> Int? {
    var found: Int?
    for name in path.split(separator: ".") {
      let next = found.map { members[$0]?[String(name)]?.first(where: isType) } ?? named(String(name), from: from, at: at)
      guard let next, isType(next), case .type(let type) = into(next, depth: depth + 1) else { return nil }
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
    func result(of element: Step) -> Step {
      switch part.value {
      case .returns(let one): return value(one, from: from, depth: depth + 1)
      case .path(let path): return path.reduce(element) { self.step($0, $1, from: from, depth: depth + 1) }
      default: return .unknown
      }
    }
    func flat(_ step: Step) -> Step {
      if name == "flatMap", case .list = step { return step }
      return .list(step)
    }
    let maps = ["map", "flatMap", "compactMap"].contains(name)

    if name == "init" { return step }
    if name == "wrappedValue", isSwift(fileOf[from]) {
      // `Binding<Foo>` is read as a `Foo`.
      if case .type(let type) = step, member(name, of: type) != nil {} else { return step }
    }
    if case .type(let type) = part.value, part.call {
      // A generic function given `Foo.self` returns one, or a list of them.
      var plain = part
      plain.value = nil
      let given = { self.step(type, from: from, at: 0, depth: depth + 1) }
      switch called(self.step(step, plain, from: from, depth: depth + 1), depth: depth) {
      case .outside(let name?) where name.count == 1: return given()
      case .list(.outside(let name?)) where name.count == 1: return .list(given())
      case .outside(nil), .unknown: return name.hasPrefix("decode") ? given() : .unknown
      case let other: return other
      }
    }
    if name.hasPrefix("[") {
      switch step {
      case .list(let one): return one
      case .map(let key, let value): return name != "[for]" ? value : .parts([("key", key), ("value", value)])
      case .type(let type) where name != "[for]":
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
      guard case .type(let type) = step, let carried = symbols[type].cases[choice] else { return .unknown }
      return self.step(carried, from: type, at: 0, depth: depth + 1)
    }

    let call = part.labels.map { Call(labels: $0, from: from) }
    switch step {
    case .type(let type):
      let asking = Asking(from: from, receiver: chain)
      if let symbol = member(name, of: type, call: call, asking) {
        return isCase(name, not: symbol, of: type, asking) ? step : into(symbol, depth: depth + 1)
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
    case .outside, .unknown, .function:
      // Only a list has `compactMap`, whatever the list is of.
      if name == "compactMap", case .returns = part.value { return .list(result(of: .unknown)) }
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
        if case .type(let type) = receiver, member(last.name, of: type) != nil {} else {
          return p.count > 1 ? step(receiver, ChainPart(name: "0"), from: from, depth: depth + 1) : receiver
        }
      }
    }
    guard case .function(let given, _, let owner, let at) = argument(p, from: from, depth: depth) else { return observing(p, from: from, depth: depth) }
    guard given.indices.contains(p.index), let type = given[p.index] else { return .unknown }
    if let known = generic(type, p, of: owner, from: from, depth: depth) { return known }
    return step(type, from: owner, at: at, depth: depth + 1)
  }

  /// Whether a call with this label can't be of a function of the repository's.
  private func isSystems(_ callee: ScannedValue, label: String, from: Int, depth: Int) -> Bool {
    guard isSwift(fileOf[from]), let last = callee.chain.last, local(last.name, from: from, at: callee.at) == nil || callee.chain.count > 1 else { return false }
    func has(_ n: Int) -> Bool { symbols[n].parameters?.contains { $0.label == label } ?? true }
    let own = ((anywhere[true]?[last.name] ?? []) + (globals[last.name] ?? []) + (hiddenHere[last.name] ?? [])).contains(where: has)
    if own { return false }
    if callee.chain.count == 1 { return named(last.name, from: from, at: callee.at) == nil }
    if case .type(let type) = value(ScannedValue(chain: Array(callee.chain.dropLast()), at: callee.at), from: from, depth: depth + 1) {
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
    case .type(let type): return member(last.name, of: type) == nil ? receiver : .unknown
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
    let around = symbols[function].name == "init" ? enclosingType(function).map(generics) ?? [] : []
    guard generics(function).union(around).contains(name) else { return nil }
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
      if case .type(let type) = value(ScannedValue(chain: last.name == "init" ? Array(p.callee.chain.dropLast()) : p.callee.chain, at: p.callee.at), from: from, depth: depth + 1) { function = type }
    } else if p.callee.chain.count == 1 {
      if let (one, owner) = local(last.name, from: from, at: p.callee.at), let taken = one.parameters {
        // Overloads in one block can't be told apart here.
        let same = symbols[owner].locals[last.name]?.filter { $0.visible == one.visible && $0.parameters != nil }.count
        return same == 1 ? handing(taken, p).map { step($0, from: owner, at: p.callee.at, depth: depth + 1) } ?? .unknown : .unknown
      }
      function = named(last.name, from: from, at: p.callee.at, call: call)
      if function == nil { written = name(last.name, from: from, at: p.callee.at, depth: depth + 1) }
    } else {
      switch value(ScannedValue(chain: Array(p.callee.chain.dropLast()), at: p.callee.at), from: from, depth: depth + 1) {
      case .list(let element): return ["append", "insert", "contains", "firstIndex", "lastIndex", "push", "includes"].contains(last.name) ? element : .unknown
      case .type(let type):
        let asking = Asking(from: from, receiver: p.callee.chain.dropLast())
        function = member(last.name, of: type, call: call, asking)
        if function.map({ isCase(last.name, not: $0, of: type, asking) }) ?? true, case .parts(let carried) = symbols[type].cases[last.name] {
          // `.moved(to: .start)`: what the case carries.
          let one = p.label.map { label in carried.first { $0.name == label } } ?? p.argument.flatMap { carried.indices.contains($0) ? carried[$0] : nil }
          return one?.type.map { step($0, from: type, at: 0, depth: depth + 1) } ?? .unknown
        }
        if function == nil, let field = field(last.name, of: type) { written = step(field.type, from: field.owner, at: 0, depth: depth + 1) }
      case .module(let file): function = exported(last.name, from: file)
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
      guard case .type(let type) = into(function, depth: depth + 1) else { return .unknown }
      guard let made = members[type]?["init"]?.first(where: { handing(symbols[$0].parameters, p) != nil }) else {
        // Made from its properties: the one with the label, or the last that is a closure.
        guard symbols[type].word == "struct", !symbols[type].hasInit, let own = members[type] else { return .unknown }
        if let label = p.label { return own[label]?.first { symbols[$0].kind == .value }.map { into($0, depth: depth + 1) } ?? .unknown }
        guard p.argument == nil else { return .unknown }
        let closures = own.values.joined().filter { n in
          if case .function = symbols[n].type { return symbols[n].kind == .value }
          return false
        }
        return closures.max().map { into($0, depth: depth + 1) } ?? .unknown
      }
      function = made
    }
    if symbols[function].kind == .value, case .function(let given, _, let owner, let at) = into(function, depth: depth + 1) {
      guard let n = p.argument ?? given.indices.last, given.indices.contains(n), let type = given[n] else { return .unknown }
      return step(type, from: owner, at: at, depth: depth + 1)
    }
    return handing(symbols[function].parameters, p).map { step($0, from: function, at: 0, depth: depth + 1) } ?? .unknown
  }

  /// The parameter of a function that the closure is given as.
  private func handing(_ parameters: [ScannedParameter]?, _ p: ClosureParameter) -> TypeName? {
    guard let all = parameters else { return nil }
    if let label = p.label { return all.first { $0.label == label }?.type }
    if let argument = p.argument, let labels = p.labels {
      // Counted by the labels before it, because the ones with a default can be left out.
      var at = 0
      for (n, label) in labels.enumerated() where n <= argument {
        if n > 0, label == "_", all.indices.contains(at - 1), all[at - 1].repeats { continue }
        guard let next = all[at...].firstIndex(where: { $0.label == label }) else { return nil }
        at = next + 1
      }
      guard argument < labels.count, at > 0 else { return nil }
      if all[at - 1].repeats, case .list(let one) = all[at - 1].type { return one }
      return all[at - 1].type
    }
    if let argument = p.argument { return all.indices.contains(argument) && all[argument].label == "_" ? all[argument].type : nil }
    // The first closure after the brackets goes to the first function left that has to be given.
    var left = all
    for label in p.callee.chain.last?.labels ?? [] where label != ScanState.trailing {
      if let at = left.firstIndex(where: { $0.label == label }), !left[at].repeats { left.remove(at: at) }
    }
    let closures = left.filter { if case .function = $0.type { return true } else { return false } }
    return (closures.first { !$0.hasDefault } ?? closures.last ?? all.last)?.type
  }

  /// What a function over a list gives its closure of `element`.
  private func one(of element: Step, _ p: ClosureParameter, _ name: String, from: Int, depth: Int) -> Step {
    if name == "reduce" { return p.index == 1 ? element : .unknown }
    if ["sorted", "sort", "min", "max", "toSorted"].contains(name) { return element }
    guard p.count > 1, isSwift(fileOf[from]) else { return p.index == 0 ? element : .unknown }
    guard case .parts = element else { return .unknown }
    return step(element, ChainPart(name: String(p.index)), from: from, depth: depth + 1)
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
