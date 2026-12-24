import Foundation
import Yams

package struct SkillImport: Sendable {
  package struct File: Sendable {
    package let path: String
    package let executable: Bool
    package let script: Bool
  }

  var contents: SkillFiles
  package private(set) var name = ""
  package private(set) var summary = ""
  package var incomplete: Bool { needsName || needsSummary }
  package var files: [File] {
    contents.entries.keys.sorted().compactMap { path in
      guard let entry = contents.entries[path], let data = entry.data else { return nil }
      let ext = (path as NSString).pathExtension.lowercased()
      let script = path.hasPrefix("scripts/") || data.starts(with: [35, 33])
        || ["sh", "bash", "zsh", "fish", "py", "js", "cjs", "mjs", "ts", "rb", "pl", "swift",
          "php", "ps1", "bat", "cmd", "command", "applescript", "lua", "r"].contains(ext)
      return File(path: path, executable: entry.mode != 0, script: script)
    }
  }

  static func valid(_ name: String) -> Bool {
    (1...64).contains(name.utf8.count) && !name.hasPrefix("-") && !name.hasSuffix("-")
      && !name.contains("--") && name.utf8.allSatisfy { $0 == 45 || (48...57).contains($0) || (97...122).contains($0) }
  }

  package private(set) var sourceFolder: String?
  package private(set) var skipped: [String] = []
  package var choice: String { sourceFolder.map { name + " — " + $0 } ?? name }
  package private(set) var suggestion: String?
  private var fixName = false
  private var fixSummary = false
  package var needsName: Bool { name.isEmpty || fixName }
  package var needsSummary: Bool { summary.isEmpty || fixSummary }

  package init(url: URL) throws {
    let options = try Self.options(url)
    guard options.count == 1, let option = options.first else {
      throw SkillProblem("This download contains several skills. Choose a single skill folder.")
    }
    self = option
  }

  package static func options(_ url: URL) throws -> [Self] {
    let selected = URL(fileURLWithPath: Git.canonicalPath(url.path))
    let parent = try SkillFolder(selected.deletingLastPathComponent().path)
    let leaf = selected.lastPathComponent
    var files = SkillFiles()
    if try parent.info(leaf).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true {
      files = try SkillFiles.scan(SkillFolder(leaf, in: parent.fd), importing: true, expand: false)
    } else if ["zip", "skill"].contains(selected.pathExtension.lowercased()) {
      files = try SkillZIP(bytes: parent.read(leaf)).unpack()
    } else {
      guard ["md", "markdown"].contains(selected.pathExtension.lowercased()) else {
        throw SkillProblem("A script needs a SKILL.md file with instructions. Add the folder containing both files.")
      }
      try files.add("SKILL.md", data: parent.read(leaf), mode: Int(try parent.info(leaf)?.st_mode ?? 0) & 0o111)
      return [try Self(files, single: true, suggest: true)]
    }
    if files.entries["SKILL.md"] != nil { return [try Self(files.expanded(), suggest: true)] }
    let paths = files.entries.keys.filter { $0.hasSuffix("/SKILL.md") }.sorted()
    guard !paths.isEmpty else { throw SkillProblem("Choose a folder with instructions in a file named SKILL.md.") }
    guard paths.count <= 32 else { throw SkillProblem("This download has more than 32 skills. Choose a single skill folder.") }
    if paths.count == 1, files.entries.keys.filter({ !$0.contains("/") }).count != 1 {
      throw SkillProblem("Choose the folder containing SKILL.md, without unrelated files beside the folder.")
    }
    var total = 0, count = 0
    var skipped = [String]()
    var results = [Self]()
    for path in paths {
      let prefix = String(path.dropLast(8))
      let folder = String(prefix.dropLast())
      let expanded: SkillFiles
      do {
        var nested = SkillFiles()
        for key in files.entries.keys.sorted() where key.hasPrefix(prefix) {
          guard let entry = files.entries[key] else { continue }
          let relative = String(key.dropFirst(prefix.count))
          if files.links[key] != nil, let data = entry.data { try nested.addLink(relative, data: data) }
          else { try nested.add(relative, data: entry.data, mode: entry.mode) }
        }
        expanded = try nested.expanded()
      } catch {
        skipped.append(folder + " — " + error.localizedDescription)
        continue
      }
      count += expanded.entries.count
      total += expanded.entries.values.reduce(0) { $0 + ($1.data?.count ?? 0) }
      guard count <= SkillFiles.maxCount, total <= SkillFiles.maxSize else {
        throw SkillProblem("These skills are too large to review together. Choose one folder at a time.")
      }
      do {
        var candidate = try Self(expanded, suggest: true)
        candidate.sourceFolder = folder
        results.append(candidate)
      } catch { skipped.append(folder + " — " + error.localizedDescription) }
    }
    guard !results.isEmpty else { throw SkillProblem(skipped.joined(separator: "\n")) }
    for index in results.indices { results[index].skipped = skipped }
    return results
  }

  init(_ files: SkillFiles, folder: String? = nil, single: Bool = false, suggest: Bool = false) throws {
    contents = files
    let (fields, _, _) = try frontmatter()
    name = fields["name"] ?? ""
    summary = fields["description"] ?? ""
    if suggest && !name.isEmpty && !Self.valid(name) {
      let clean = name.lowercased().split { !$0.isASCII || !($0.isLetter || $0.isNumber) }.joined(separator: "-")
      name = String(clean.prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
      fixName = true
    }
    if suggest && summary.unicodeScalars.count > 1024 {
      summary = String(summary.unicodeScalars.prefix(1024))
      fixSummary = true
    }
    if fixName || fixSummary {
      suggestion = "Review the suggested changes before adding. Names use lowercase letters, numbers and hyphens. Descriptions can have up to 1,024 characters."
    }
    if !single && name.isEmpty && !fixName { throw SkillProblem("The instructions need a name and description at the top.") }
    guard (single && name.isEmpty || fixName) || (Self.valid(name) && (folder == nil || folder == name)) else {
      throw SkillProblem("Use a name with 1–64 lowercase letters or digits and single hyphens. The library folder must have the same name.")
    }
    guard summary.unicodeScalars.count <= 1024, single || !summary.isEmpty else {
      throw SkillProblem("Provide a description of 1–1,024 characters.")
    }
    if let compatibility = fields["compatibility"], !(1...500).contains(compatibility.unicodeScalars.count) {
      throw SkillProblem("Compatibility must be 1–500 characters.")
    }
  }

  private func frontmatter() throws -> ([String: String], String, [(Node, Node)]) {
    guard let bytes = contents.entries["SKILL.md"]?.data,
      let raw = String(data: bytes, encoding: .utf8), !raw.contains("\0")
    else { throw SkillProblem("Save the skill instructions as a UTF-8 text file named SKILL.md.") }
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    let lines = String(text.prefix(65544)).components(separatedBy: "\n")
    func separator(_ line: String) -> Bool { line.hasPrefix("---") && line.dropFirst(3).allSatisfy(\.isWhitespace) }
    guard let first = lines.first, separator(first) else { return ([:], text, []) }
    guard let end = lines.indices.dropFirst().first(where: { separator(lines[$0]) }) else {
      throw SkillProblem("After the name and description, put --- on a line of its own.")
    }
    let yaml = lines[1..<end].joined(separator: "\n")
    let body = String(text.dropFirst(lines[...end].reduce(0) { $0 + $1.count + 1 }))
    if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ([:], body, []) }
    let map: Node.Mapping
    do {
      guard yaml.utf8.count <= 65536, let parsed = try Yams.compose(yaml: yaml)?.mapping else {
        throw SkillProblem("Keep the skill details under 64 KiB and write each field on its own line.")
      }
      map = parsed
    } catch let error as YamlError {
      var whereToLook = "the first lines"
      switch error {
      case .scanner(_, _, let mark, _), .parser(_, _, let mark, _), .composer(_, _, let mark, _):
        whereToLook = "line \(mark.line + 1)"
      default: break
      }
      throw SkillProblem("Check \(whereToLook) of the instructions. Put quotes around text that includes a colon.")
    }
    var seen = Set<String>(), fields = [String: String]()
    for (key, value) in map {
      guard let key = key.string, seen.insert(key).inserted else { throw SkillProblem("Give each field a unique name.") }
      if ["name", "description", "compatibility"].contains(key) {
        guard case .scalar(let scalar) = value else { throw SkillProblem("Expected text for \(key).") }
        let text = scalar.style == .plain && ["null", "~"].contains(scalar.string.lowercased()) ? "" : scalar.string
        fields[key] = key == "name" ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return (fields, body, Array(map))
  }

  /// Rewrite complete fields, including folded lines, without dropping any
  /// optional settings, scripts or references from the reviewed download.
  package func completed(name: String, summary: String) throws -> Self {
    guard incomplete, let entry = contents.entries["SKILL.md"] else { return self }
    let (_, body, pairs) = try frontmatter()
    var fields = pairs.filter { $0.0.string != "name" && $0.0.string != "description" }
    fields.insert((Node("description"), Node(needsSummary ? summary : self.summary, .implicit, .doubleQuoted)), at: 0)
    fields.insert((Node("name"), Node(needsName ? name : self.name, .implicit, .doubleQuoted)), at: 0)
    let header = try Yams.serialize(node: Node(fields), allowUnicode: true)
    var files = SkillFiles()
    for (path, file) in contents.entries where path != "SKILL.md" {
      try files.add(path, data: file.data, mode: file.mode)
    }
    try files.add("SKILL.md", data: Data("---\n\(header)---\n\(body)".utf8), mode: entry.mode)
    return try Self(files)
  }
}
