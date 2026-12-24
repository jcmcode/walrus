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
  package var incomplete: Bool { name.isEmpty || summary.isEmpty }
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

  package init(url: URL) throws {
    let parent = try SkillFolder(url.deletingLastPathComponent().path)
    let leaf = url.lastPathComponent
    var files = SkillFiles()
    if try parent.info(leaf).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true {
      files = try SkillFiles.scan(SkillFolder(leaf, in: parent.fd), importing: true)
      try self.init(files, folder: leaf)
    } else if url.pathExtension.lowercased() == "zip" {
      files = try SkillZIP(bytes: parent.read(leaf)).unpack()
      if files.entries["SKILL.md"] != nil { try self.init(files) }
      else {
        let roots = files.entries.keys.filter { !$0.contains("/") }
        guard roots.count == 1, let root = roots.first, files.entries[root]?.data == nil
        else { throw SkillProblem("Put SKILL.md at the ZIP root or in one enclosing folder.") }
        var nested = SkillFiles()
        for key in files.entries.keys.sorted() where key != root {
          guard let entry = files.entries[key] else { continue }
          try nested.add(String(key.dropFirst(root.count + 1)), data: entry.data, mode: entry.mode)
        }
        try self.init(nested, folder: root)
      }
    } else {
      guard ["md", "markdown"].contains(url.pathExtension.lowercased()) else {
        throw SkillProblem("A script needs a SKILL.md. Add the folder containing both files.")
      }
      try files.add("SKILL.md", data: parent.read(leaf), mode: Int(try parent.info(leaf)?.st_mode ?? 0) & 0o111)
      try self.init(files, single: true)
    }
  }

  init(_ files: SkillFiles, folder: String? = nil, single: Bool = false) throws {
    contents = files
    let (fields, _) = try frontmatter()
    name = fields["name"] ?? ""
    summary = fields["description"] ?? ""
    guard (single && name.isEmpty) || (Self.valid(name) && (folder == nil || folder == name)) else {
      throw SkillProblem("Match the folder name. Use 1–64 lowercase letters or digits with single hyphens between words.")
    }
    guard summary.unicodeScalars.count <= 1024, single || !summary.isEmpty else {
      throw SkillProblem("Provide a description of 1–1024 characters.")
    }
    if let compatibility = fields["compatibility"], !(1...500).contains(compatibility.unicodeScalars.count) {
      throw SkillProblem("Compatibility must be 1–500 characters.")
    }
  }

  private func frontmatter() throws -> ([String: String], String) {
    guard let bytes = contents.entries["SKILL.md"]?.data,
      let raw = String(data: bytes, encoding: .utf8), !raw.contains("\0")
    else { throw SkillProblem("A UTF-8 SKILL.md is required at the top of the folder.") }
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    guard text.hasPrefix("---\n") else { return ([:], text) }
    let lines = String(text.prefix(65544)).components(separatedBy: "\n")
    guard let end = lines.indices.dropFirst().first(where: { lines[$0] == "---" }) else {
      throw SkillProblem("Close the YAML header with ---.")
    }
    let yaml = lines[1..<end].joined(separator: "\n")
    let body = String(text.dropFirst(4 + yaml.count + (end > 1 ? 1 : 0) + 4))
    if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ([:], body) }
    guard yaml.utf8.count <= 65536, let map = try Yams.compose(yaml: yaml)?.mapping else {
      throw SkillProblem("Expected a YAML header of at most 64 KiB.")
    }
    var seen = Set<String>(), fields = [String: String]()
    for (key, value) in map {
      guard let key = key.string, seen.insert(key).inserted else { throw SkillProblem("Invalid or repeated YAML key.") }
      if ["name", "description", "compatibility"].contains(key) {
        guard case .scalar(let scalar) = value else { throw SkillProblem("Expected text for \(key).") }
        fields[key] = key == "name" ? scalar.string : scalar.string.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return (fields, body)
  }

  /// Only a standalone Markdown file may be completed interactively. Preserve
  /// the original body and any optional agent-specific keys.
  package func completed(name: String, summary: String) throws -> Self {
    guard incomplete, let entry = contents.entries["SKILL.md"], let bytes = entry.data else { return self }
    let (_, body) = try frontmatter()
    let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    var header = ""
    if text.hasPrefix("---\n") {
      let lines = String(text.prefix(65544)).components(separatedBy: "\n").dropFirst().prefix { $0 != "---" }
      header = lines.filter { line in
        !(self.name.isEmpty && line.hasPrefix("name:") || self.summary.isEmpty && line.hasPrefix("description:"))
      }.joined(separator: "\n") + "\n"
    }
    for (key, value) in [("name", self.name.isEmpty ? name : ""), ("description", self.summary.isEmpty ? summary : "")] where !value.isEmpty {
      header += key + ": " + String(decoding: try JSONEncoder().encode(value), as: UTF8.self) + "\n"
    }
    var files = SkillFiles()
    try files.add("SKILL.md", data: Data("---\n\(header)---\n\(body)".utf8), mode: entry.mode)
    return try Self(files)
  }
}
