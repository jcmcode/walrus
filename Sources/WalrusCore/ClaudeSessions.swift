import Foundation

/// Read-only lookups in Claude Code's local conversation store
/// (`~/.claude/projects/<cwd with non-alphanumerics as "-">/<session id>.jsonl`).
public enum ClaudeSessions {
  public static var projectsDir: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
  }

  /// Claude's directory name for a working directory.
  public static func slug(_ cwd: String) -> String {
    String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
  }

  /// True when Claude has a stored conversation `id` for `cwd` (so `claude --resume id` works).
  public static func exists(id: String, cwd: String, in root: URL = projectsDir) -> Bool {
    FileManager.default.fileExists(
      atPath: root.appendingPathComponent(slug(cwd)).appendingPathComponent(id + ".jsonl").path)
  }

  /// Id of the newest conversation created in `cwd` at or after `since` (minus a little clock
  /// slack), skipping `excluding`. Used to adopt a conversation started in Claude's own TUI on a
  /// thread that had none yet.
  public static func newest(
    cwd: String, since: Date, excluding: Set<String> = [], in root: URL = projectsDir
  ) -> String? {
    let dir = root.appendingPathComponent(slug(cwd))
    let keys: Set<URLResourceKey> = [.creationDateKey]
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
    else { return nil }
    let lowerBound = since.addingTimeInterval(-2)
    return
      files
      .filter { $0.pathExtension == "jsonl" }
      .compactMap { url -> (String, Date)? in
        let id = url.deletingPathExtension().lastPathComponent
        guard !excluding.contains(id),
          let created = (try? url.resourceValues(forKeys: keys))?.creationDate,
          created >= lowerBound
        else { return nil }
        return (id, created)
      }
      .max { $0.1 < $1.1 }?.0
  }
}
