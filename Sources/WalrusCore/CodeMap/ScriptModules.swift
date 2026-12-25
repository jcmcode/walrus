import Foundation

/// Which file `import … from "@/lib/db"` means: relative paths, `tsconfig.json` paths, and the
/// packages of a monorepo by name. Anything else is a dependency, and not on the map.
struct ScriptModules {
  private struct Config {
    var folder: String
    /// `@/*` to `src/*`, both split at the star.
    var paths: [(prefix: String, suffix: String, exact: Bool, targets: [String])]
    var base: String?
  }

  private let paths: Set<String>
  private var configs: [Config] = []
  private var packages: [String: (folder: String, entries: [String: String])] = [:]

  init(paths: Set<String>, read: (String) -> Data?) {
    self.paths = paths
    for path in paths.sorted() {
      let name = (path as NSString).lastPathComponent
      let folder = (path as NSString).deletingLastPathComponent
      if name == "package.json", let json = read(path).flatMap(Self.json), let package = json["name"] as? String {
        var entries: [String: String] = [:]
        if let main = (json["source"] ?? json["module"] ?? json["main"]) as? String { entries["."] = main }
        if let exports = json["exports"] as? String { entries["."] = exports }
        for (key, value) in json["exports"] as? [String: Any] ?? [:] {
          if let target = Self.target(value) { entries[key] = target }
        }
        packages[package] = (folder, entries)
      } else if name.hasPrefix("tsconfig") || name == "jsconfig.json", name.hasSuffix(".json"), let json = read(path).flatMap(Self.json),
        let options = json["compilerOptions"] as? [String: Any]
      {
        let base = options["baseUrl"] as? String
        let aliases = (options["paths"] as? [String: Any] ?? [:]).compactMap { key, value -> (String, String, Bool, [String])? in
          guard let targets = value as? [String] else { return nil }
          let parts = key.components(separatedBy: "*")
          return (parts[0], parts.count > 1 ? parts[1] : "", parts.count == 1, targets.map { Self.join(Self.join(folder, base ?? ""), $0) })
        }
        if !aliases.isEmpty || base != nil {
          configs.append(
            Config(folder: folder, paths: aliases.sorted { $0.0.count > $1.0.count }.map { (prefix: $0.0, suffix: $0.1, exact: $0.2, targets: $0.3) },
              base: base.map { Self.join(folder, $0) }))
        }
      }
    }
    // The nearest configuration first.
    configs.sort { $0.folder.count > $1.folder.count }
  }

  private static let exportConditions = ["source", "svelte", "types", "import", "default", "require"]
  private static let extensions = ["ts", "tsx", "js", "jsx", "mjs", "mts", "svelte", "vue"]
  private static let jsExtensions: Set<String> = ["js", "jsx", "mjs", "cjs"]

  /// `exports` nests conditions; prefer the source over what is built from it.
  private static func target(_ value: Any) -> String? {
    if let path = value as? String { return path }
    guard let conditions = value as? [String: Any] else { return nil }
    for key in exportConditions {
      if let found = conditions[key].flatMap(target) { return found }
    }
    return nil
  }

  /// `tsconfig.json` allows comments and trailing commas.
  private static func json(_ data: Data) -> [String: Any]? {
    if let plain = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return plain }
    var out: [UInt8] = []
    let b = Array(data)
    var i = 0
    var quoted = false
    while i < b.count {
      if quoted {
        if b[i] == 92, i + 1 < b.count {
          out += [b[i], b[i + 1]]
          i += 2
          continue
        }
        if b[i] == 34 { quoted = false }
      } else if b[i] == 34 {
        quoted = true
      } else if b[i] == 47, i + 1 < b.count, b[i + 1] == 47 {
        while i < b.count, b[i] != 10 { i += 1 }
        continue
      } else if b[i] == 47, i + 1 < b.count, b[i + 1] == 42 {
        i += 2
        while i + 1 < b.count, !(b[i] == 42 && b[i + 1] == 47) { i += 1 }
        i += 2
        continue
      } else if b[i] == 93 || b[i] == 125 {
        while let last = out.last, [32, 10, 13, 9].contains(last) { out.removeLast() }
        if out.last == 44 { out.removeLast() }
      }
      out.append(b[i])
      i += 1
    }
    return try? JSONSerialization.jsonObject(with: Data(out)) as? [String: Any]
  }

  static func join(_ folder: String, _ path: String) -> String {
    var parts = path.hasPrefix("/") ? [] : folder.split(separator: "/").map(String.init)
    for part in path.split(separator: "/") {
      if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(String(part)) }
    }
    return parts.joined(separator: "/")
  }

  func resolve(_ module: String, from file: String) -> String? {
    let folder = (file as NSString).deletingLastPathComponent
    if module.hasPrefix(".") { return found(Self.join(folder, module)) }
    // SvelteKit writes `$lib` into a generated configuration.
    if module == "$lib" || module.hasPrefix("$lib/"), let src = file.range(of: "src/") {
      if let hit = found(Self.join(String(file[..<src.upperBound]), "lib" + module.dropFirst(4))) { return hit }
    }
    for config in configs where config.folder.isEmpty || file.hasPrefix(config.folder + "/") {
      for alias in config.paths {
        if alias.exact {
          if module == alias.prefix, let hit = alias.targets.lazy.compactMap(found).first { return hit }
        } else if module.hasPrefix(alias.prefix), module.hasSuffix(alias.suffix) {
          let rest = String(module.dropFirst(alias.prefix.count).dropLast(alias.suffix.count))
          if let hit = alias.targets.lazy.compactMap({ found($0.replacingOccurrences(of: "*", with: rest)) }).first { return hit }
        }
      }
      if let base = config.base, let hit = found(Self.join(base, module)) { return hit }
    }
    let parts = module.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    let count = module.hasPrefix("@") ? 2 : 1
    guard parts.count >= count, let package = packages[parts.prefix(count).joined(separator: "/")] else { return nil }
    let rest = parts.dropFirst(count).joined(separator: "/")
    if let entry = package.entries[rest.isEmpty ? "." : "./" + rest] {
      if let hit = found(Self.join(package.folder, entry)) { return hit }
      // Built files aren't in the repository; their source usually has the same name.
      let source = Self.join(package.folder, entry).replacingOccurrences(of: "/dist/", with: "/src/")
      if let hit = found(source.replacingOccurrences(of: ".d.ts", with: ".ts")) { return hit }
    }
    for wild in package.entries where wild.key.hasSuffix("/*") && ("./" + rest).hasPrefix(wild.key.dropLast()) {
      let tail = ("./" + rest).dropFirst(wild.key.count - 1)
      if let hit = found(Self.join(package.folder, wild.value.replacingOccurrences(of: "*", with: tail))) { return hit }
    }
    for place in rest.isEmpty ? ["src/index", "index", "src/main"] : ["src/" + rest, rest] {
      if let hit = found(Self.join(package.folder, place)) { return hit }
    }
    return nil
  }

  private func found(_ path: String) -> String? {
    if paths.contains(path), CodeMap.reads(path) { return path }
    // `./x.js` in TypeScript means the `x.ts` it will be built from.
    let bare = Self.jsExtensions.contains((path as NSString).pathExtension) ? (path as NSString).deletingPathExtension : path
    for base in bare == path ? [path] : [bare, path] {
      for ext in Self.extensions where paths.contains(base + "." + ext) { return base + "." + ext }
    }
    for ext in Self.extensions where paths.contains(path + "/index." + ext) { return path + "/index." + ext }
    return nil
  }
}
