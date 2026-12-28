import Foundation

/// Which of an agent's commands the slash menu lists, best match first.
package enum SlashCommands {
  /// `query` is what follows the slash. The exact name first, then names starting with it, then
  /// ones with a part starting with it (`plugin:review`, `code-review`), then any containing it.
  /// The agent's own order holds within each.
  package static func matches(_ commands: [SessionChoice], query: String) -> [SessionChoice] {
    let q = query.lowercased()
    guard !q.isEmpty else { return commands }
    var ranked: [[SessionChoice]] = [[], [], [], []]
    for command in commands {
      let name = String(command.name.lowercased().trimmingPrefix("/"))
      if let rank = rank(name, q) { ranked[rank].append(command) }
    }
    return Array(ranked.joined())
  }

  private static func rank(_ name: String, _ q: String) -> Int? {
    if name == q { return 0 }
    if name.hasPrefix(q) { return 1 }
    if name.contains(":" + q) || name.contains("-" + q) { return 2 }
    return name.contains(q) ? 3 : nil
  }
}
