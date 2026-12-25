import Foundation

/// Git would add a skill's files on this branch.
struct SkillShown: LocalizedError {
  let name: String
  var errorDescription: String? {
    "Git doesn’t ignore all files in \(name). Check the repository’s ignore rules."
  }
}

/// Git's exclude file belongs to the repository, including all its linked trees.
/// Change only complete, recognized lines in our block and preserve the user's
/// bytes on either side (even non-UTF8 text and a missing final newline).
final class SkillGit {
  let path: String
  let common: String
  let prefix: String
  let metadata: SkillFolder

  private var trackedFiles: [String]?
  /// Untracked files Git doesn't ignore, read along with the tracked ones. Nil when unknown.
  private var visibleFiles: [String]?
  required init(path: String, common: String, prefix: String, metadata: SkillFolder) {
    self.path = path
    self.common = common
    self.prefix = prefix
    self.metadata = metadata
  }

  private static func run(_ path: String, _ args: [String]) -> Shell.Result {
    Shell.run(["git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"] + args,
      cwd: path, timeout: 6, path: nil, base: Shell.gitEnvironment())
  }

  static func inspect(_ path: String) throws -> Self? {
    let path = SkillFolder.absolute(path)
    let result = run(path, ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir",
      "--git-path", "info/exclude"])
    let unsafe = SkillProblem("Couldn’t verify this folder’s Git exclude file.")
    if !result.ok {
      // A broken repository must not silently fall back to an unignored copy.
      var url = URL(fileURLWithPath: path)
      while true {
        if try SkillFolder(url.path).info(".git") != nil { throw unsafe }
        if url.path == "/" { break }
        url.deleteLastPathComponent()
      }
      guard result.status == 128 else { throw unsafe }
      return nil
    }
    let lines = result.stdout.components(separatedBy: "\n")
    guard lines.count == 4, lines[3].isEmpty else { throw unsafe }
    let top = lines[0], common = lines[1]
    guard path == top || path.hasPrefix(top + "/"), common.hasPrefix("/"), common != "/",
      lines[2] == common + "/info/exclude",
      let kind = try SkillFolder(top).info(".git")?.st_mode,
      kind & S_IFMT == S_IFDIR ? common == top + "/.git" :
        kind & S_IFMT == S_IFREG
    else { throw unsafe }
    let prefix = path == top ? "" : String(path.dropFirst(top.count + 1)) + "/"
    guard !prefix.contains(where: { "*?[]\\\n\r".contains($0) }) else { throw unsafe }
    return Self(path: path, common: common, prefix: prefix, metadata: try SkillFolder(common))
  }

  /// Include skills in nested projects and retired copies under .agents.
  static let pathspecs = ["--", ":(top,icase,glob)**/.agents/**", ":(top,icase,glob)**/.claude/skills/**"]

  /// In `ls-files -t -z` only "? " marks a file Git would newly add.
  static func listing(_ output: String) -> (tracked: [String], visible: [String]) {
    var tracked = [String](), visible = [String]()
    for entry in output.split(separator: "\0") {
      let path = String(entry.dropFirst(2))
      if entry.hasPrefix("? ") { visible.append(path) } else { tracked.append(path) }
    }
    return (tracked, visible)
  }

  func projectPath(in tree: GitWorktree) -> String {
    prefix.isEmpty ? tree.path : tree.path + "/" + prefix.dropLast()
  }

  /// Check the index (including sparse entries) and HEAD once per checkout.
  /// An unborn branch has no tree to overlay on the index. The same command lists what Git
  /// would add, so an installed copy's ignore rules are checked without another process.
  func tracked(_ name: String, shared: Bool = false, refresh: Bool = false, removing: Bool = false) throws -> Bool {
    if trackedFiles == nil || refresh {
      let args = ["ls-files", "-z", "-t", "--cached"], others = ["--others", "--exclude-standard"]
      let paths = ["--", ":(icase).agents", ":(icase).claude"]
      var tree = ["--with-tree=HEAD"]
      var result = Self.run(path, args + others + tree + paths)
      if !result.ok && Self.run(path, ["rev-parse", "--verify", "--quiet", "HEAD"]).status == 1 {
        tree = []
        result = Self.run(path, args + others + paths)
      }
      // An unreadable folder of the user's only matters to the untracked half.
      let complete = result.ok && result.stderr.isEmpty
      if !complete { result = Self.run(path, args + tree + paths) }
      guard result.ok, result.stderr.isEmpty else { throw SkillProblem("Couldn’t check tracked skills.") }
      let files = Self.listing(result.stdout)
      trackedFiles = files.tracked.map { $0.lowercased() }
      visibleFiles = complete ? files.visible.map { $0.lowercased() } : nil
    }
    let targets = Self.targets(name)
    for file in trackedFiles ?? [] {
      if shared && file == ".claude/skills" { continue }
      if targets.contains(where: { $0.hasPrefix(file + "/") }) {
        if removing { continue }
        throw SkillProblem("Git tracks a file or link at \(file) where a folder is needed.")
      }
      if targets.contains(where: { $0 == file || file.hasPrefix($0 + "/") }) { return true }
    }
    return false
  }

  /// Whether Git would add anything at these paths. A branch's own .gitignore beats the shared
  /// exclude file, so a copy that was hidden can show up after a switch. Nil when unknown.
  func shows(_ paths: [String]) -> Bool? {
    guard let visibleFiles else { return nil }
    return paths.contains { path in
      let path = path.lowercased()
      return visibleFiles.contains { $0 == path || $0.hasPrefix(path + "/") }
    }
  }

  func tracksCopy(_ name: String) -> Bool {
    let target = ".agents/skills/" + name
    return trackedFiles?.contains { $0 == target || $0.hasPrefix(target + "/") } == true
  }

  func tracksLink(_ name: String) -> Bool { trackedFiles?.contains(".claude/skills/" + name) == true }

  func stashed(_ name: String) -> Bool {
    let result = Self.run(path, ["ls-tree", "-r", "-z", "--name-only", "refs/stash^3", "--"] + Self.targets(name))
    return result.ok && !result.stdout.isEmpty
  }

  static func targets(_ name: String) -> [String] { [".agents/skills/" + name, ".claude/skills/" + name] }

  /// A higher-priority .gitignore may re-include a file extension inside
  /// otherwise ignored directories. Probe every file before publishing.
  func checkIgnored(_ name: String, files: SkillFiles, shared: Bool) throws {
    let paths = files.entries.compactMap { entry -> String? in
      entry.value.data == nil ? nil : ".agents/skills/" + name + "/" + entry.key
    } + (shared ? [] : [".claude/skills/" + name])
    let input = paths.joined(separator: "\0") + "\0"
    let result = Shell.runWithInput("/usr/bin/env",
      ["git", "--no-optional-locks", "-c", "core.fsmonitor=false", "check-ignore", "--no-index", "-z", "--stdin"],
      input: input, cwd: path, timeout: 6, env: Shell.gitEnvironment())
    // 1 means none of them are ignored. Anything else is Git failing, not an answer.
    guard [0, 1].contains(result.status), result.stderr.isEmpty else {
      throw SkillProblem("Couldn’t check whether Git ignores \(name).")
    }
    guard result.stdout == input else { throw SkillShown(name: name) }
  }

  static func editing(_ original: Data, adding: Set<String>, removing: Set<String>) throws -> Data {
    let start = Data("# >>> Walrus project skills".utf8)
    let end = Data("# <<< Walrus project skills\n".utf8)
    let malformed = SkillProblem("The Walrus block in info/exclude was edited. Check it before retrying.")
    var before = original, after = Data(), lines = Set<String>()
    if let a = original.range(of: start) {
      guard let b = original.range(of: end), a.upperBound < b.lowerBound,
        let body = String(data: original[a.upperBound..<b.lowerBound], encoding: .utf8),
        body.hasSuffix("\n") else { throw malformed }
      var block = body.components(separatedBy: "\n")
      block.removeLast()
      let marker = block.removeFirst()
      guard marker == "" || marker == " (joined)",
        a.lowerBound == 0 ? marker == "" : original[a.lowerBound - 1] == 10 else { throw malformed }
      before = original.prefix(a.lowerBound - (marker.isEmpty ? 0 : 1))
      after = original.subdata(in: b.upperBound..<original.count)
      guard after.range(of: start) == nil, after.range(of: end) == nil else { throw malformed }
      for line in block {
        let history = Self.historyLine(line)
        guard line.hasPrefix("/"), line.contains("/.agents/skills/") || line.contains("/.claude/skills/") || history,
          history || SkillImport.valid(String(line.split(separator: "/").last ?? "")) else { throw malformed }
        lines.insert(line)
      }
    } else if original.range(of: end) != nil { throw malformed }
    lines.subtract(removing)
    lines.formUnion(adding)
    if lines.isEmpty { return before + after }
    let joined = !before.isEmpty && before.last != 10
    let body = (joined ? " (joined)\n" : "\n") + lines.sorted().joined(separator: "\n") + "\n"
    return before + (joined ? Data([10]) : Data()) + start + Data(body.utf8) + end + after
  }

  private static func historyLine(_ line: String) -> Bool {
    guard let range = line.range(of: "/.agents/.walrus-", options: .backwards) else { return false }
    return UUID(uuidString: String(line[range.upperBound...])) != nil
  }

  func ignores(_ relative: String) -> Bool {
    Self.run(path, ["check-ignore", "-q", "--", relative]).ok
  }

  @discardableResult func exclude(_ name: String, enabled: Bool, history: Bool = false) throws -> Bool {
    let info = try SkillFolder("info", in: metadata.fd, create: true)
    let entry = try info.info("exclude")
    let read = { try info.read("exclude", limit: 4 * 1024 * 1024) }
    let original = try entry == nil ? Data() : read()
    let lines = Set((history ? [name] : Self.targets(name)).map { "/" + prefix + $0 })
    let updated = try Self.editing(original, adding: enabled ? lines : [], removing: enabled ? [] : lines)
    guard updated != original else { return false }
    let temp = "exclude.walrus-\(UUID())"
    try info.write(temp, updated, mode: (entry?.st_mode ?? 0o644) & 0o777)
    var discardTemp = true
    defer { if discardTemp { unlinkat(info.fd, temp, 0) } }
    guard try info.info("exclude")?.st_ino == entry?.st_ino, try entry == nil || read() == original,
      renameatx_np(info.fd, temp, info.fd, "exclude", UInt32(entry == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
    else { throw SkillProblem("Git’s exclude file changed. Try again.") }
    if let entry {
      guard (try? info.info(temp)?.st_ino) == entry.st_ino, (try? info.read(temp)) == original else {
        discardTemp = renameatx_np(info.fd, temp, info.fd, "exclude", UInt32(RENAME_SWAP)) == 0
        throw SkillProblem("Git’s exclude file changed. Try again.")
      }
    }
    return true
  }
}
