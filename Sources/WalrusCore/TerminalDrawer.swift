import Foundation

/// Titles and selection belong to the drawer. Only the private tmux server can say
/// which shells survived, including numbered tabs from before Walrus saved them.
package struct TerminalDrawer: Codable, Sendable {
  package struct Tab: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package var title: String
    package let sessionName: String
  }

  /// Every opening owns its lookup. A late result can't write through a close,
  /// worktree removal or a second opening, even when the thread ID hasn't changed.
  package struct Restores {
    package struct Request: Equatable, Sendable {
      fileprivate let id = UUID()
      package let thread: UUID
      fileprivate let addingTab: Bool

      package func restore(data: Data?, sessions: [String]?) -> TerminalDrawer? {
        guard let sessions else { return nil }
        var drawer = TerminalDrawer.restore(thread: thread, data: data, sessions: sessions)
        if addingTab { drawer.add(thread: thread) }
        return drawer
      }
    }

    package private(set) var pending: [UUID: Request] = [:]
    package private(set) var failed: Set<UUID> = []

    package init() {}

    @discardableResult
    package mutating func begin(_ thread: UUID, addingTab: Bool = false) -> Request {
      let request = Request(thread: thread, addingTab: addingTab)
      failed.remove(thread)
      pending[thread] = request
      return request
    }

    package mutating func cancel(_ thread: UUID) {
      pending[thread] = nil
      failed.remove(thread)
    }

    /// Only a successful, current lookup may mount shells or replace the saved file.
    package mutating func finish(_ request: Request, drawer: TerminalDrawer?) -> TerminalDrawer? {
      let thread = request.thread
      guard pending[thread] == request else { return nil }
      pending[thread] = nil
      if drawer == nil { failed.insert(thread) }
      return drawer
    }
  }

  package var tabs: [Tab]
  package var active: UUID

  private struct Entry: Decodable {
    let tab: Tab?
    init(from decoder: Decoder) throws { tab = try? Tab(from: decoder) }
  }

  package init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    tabs = ((try? c.decode([Entry].self, forKey: .tabs)) ?? []).compactMap(\.tab)
    active = (try? c.decode(UUID.self, forKey: .active)) ?? tabs.first?.id ?? UUID()
  }

  package init(thread: UUID) {
    tabs = [Tab(id: thread, title: "Terminal 1", sessionName: Tmux.threadSessionName(thread))]
    active = thread
  }

  @discardableResult
  package mutating func add(thread: UUID) -> Tab {
    let id = UUID()
    // A label can be reused after a close. The underlying session never should be.
    var number = tabs.count + 1
    while tabs.contains(where: { $0.title == "Terminal \(number)" }) { number += 1 }
    let tab = Tab(id: id, title: "Terminal \(number)",
      sessionName: Tmux.threadSessionName(thread) + "-" + id.uuidString.lowercased())
    tabs.append(tab)
    active = id
    return tab
  }

  package static func restore(thread: UUID, data: Data?, sessions: [String]) -> Self {
    let base = Tmux.threadSessionName(thread)
    let prefix = base + "-"
    // Never trust a saved target for attach or kill. Reconstruct it from the
    // thread and accept only this drawer's exact naming formats.
    var live: [String: UUID] = [:]
    for name in sessions {
      if name == base { live[name] = thread; continue }
      guard name.hasPrefix(prefix) else { continue }
      let suffix = String(name.dropFirst(prefix.count))
      if let id = UUID(uuidString: suffix), id != thread, id.uuidString.lowercased() == suffix {
        live[name] = id
      } else if let number = Int(suffix), number > 0, number < Int.max, String(number) == suffix {
        live[name] = UUID()
      }
    }
    guard !live.isEmpty else { return Self(thread: thread) }
    var result = Self(thread: thread)
    result.tabs = []
    let saved = data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    var selected: UUID?
    for tab in saved?.tabs ?? [] {
      guard let id = live.removeValue(forKey: tab.sessionName) else { continue }
      if tab.id == saved?.active { selected = id }
      result.tabs.append(Tab(id: id, title: tab.title, sessionName: tab.sessionName))
    }
    for name in live.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
      let index = name == base ? 0 : Int(name.dropFirst(prefix.count)) ?? result.tabs.count
      let number = index + 1
      result.tabs.append(Tab(id: live[name]!, title: "Terminal \(number)", sessionName: name))
    }
    result.active = selected ?? result.tabs[0].id
    return result
  }
}
