import Foundation

/// Chats keep separate terminals even when they work in the same folder.
package enum TerminalOwner: Hashable, Sendable {
  case thread(UUID)
  case folder(String)

  package var sessionName: String {
    switch self {
    case .thread(let id): Tmux.threadSessionName(id)
    case .folder(let path): Tmux.folderSessionName(path)
    }
  }

  package var fileName: String {
    if case .thread(let id) = self { return id.uuidString + ".json" }
    return sessionName + ".json"
  }
}

/// How often a terminal whose attach client exits is attached again without being asked: a few
/// times in a row, and afresh once one has lasted.
package struct ReattachLimit {
  private var since: [String: Date] = [:]
  private var tries: [String: Int] = [:]

  package init() {}

  package mutating func attached(_ name: String, at now: Date = Date()) { since[name] = now }

  package mutating func allow(_ name: String, at now: Date = Date()) -> Bool {
    if let start = since[name], now.timeIntervalSince(start) > 30 { tries[name] = 0 }
    since[name] = nil
    guard tries[name, default: 0] < 3 else { return false }
    tries[name, default: 0] += 1
    return true
  }
}

/// Preserve legacy drawer titles and selection but verify live shells with private tmux.
package struct TerminalDrawer: Codable, Sendable {
  package struct Tab: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package var title: String
    package let sessionName: String
    package var number: Int?
    /// A running command is a label for this launch, never a saved command to execute.
    package var command: String?
    private enum CodingKeys: CodingKey { case id, title, sessionName, number }

    package var displayTitle: String {
      if let number, title == "Terminal \(number)", let command { return command }
      return title
    }
  }

  /// Scope lookups to one opening so close, removal or reopening invalidates late results.
  package struct Restores {
    package struct Request: Equatable, Sendable {
      fileprivate let id = UUID()
      package let owner: TerminalOwner
      fileprivate let addingTab: Bool

      package func restore(data: Data?, sessions: [String]?) -> TerminalDrawer? {
        guard let sessions else { return nil }
        var drawer = TerminalDrawer.restore(owner: owner, data: data, sessions: sessions)
        if addingTab { drawer.add(owner: owner) }
        return drawer
      }
    }

    package private(set) var pending: [TerminalOwner: Request] = [:]
    package private(set) var failed: Set<TerminalOwner> = []

    package init() {}

    @discardableResult
    package mutating func begin(_ owner: TerminalOwner, addingTab: Bool = false) -> Request {
      let request = Request(owner: owner, addingTab: addingTab)
      failed.remove(owner)
      pending[owner] = request
      return request
    }

    package mutating func cancel(_ owner: TerminalOwner) {
      pending[owner] = nil
      failed.remove(owner)
    }

    /// Only a successful, current lookup may mount shells or replace the saved file.
    package mutating func finish(_ request: Request, drawer: TerminalDrawer?) -> TerminalDrawer? {
      let owner = request.owner
      guard pending[owner] == request else { return nil }
      pending[owner] = nil
      if drawer == nil { failed.insert(owner) }
      return drawer
    }
  }

  package var tabs: [Tab]
  package var active: UUID

  package init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    tabs = ((try? c.decode([LenientValue<Tab>].self, forKey: .tabs)) ?? []).compactMap(\.value)
    active = (try? c.decode(UUID.self, forKey: .active)) ?? tabs.first?.id ?? UUID()
  }

  package init(owner: TerminalOwner) {
    if case .thread(let id) = owner { active = id } else { active = UUID() }
    tabs = [Tab(id: active, title: "Terminal 1", sessionName: owner.sessionName, number: 1)]
  }

  @discardableResult
  package mutating func add(owner: TerminalOwner) -> Tab {
    let id = UUID()
    // A label can be reused after a close. The underlying session never should be.
    var number = tabs.count + 1
    while tabs.contains(where: { $0.number == number || $0.title == "Terminal \(number)" }) { number += 1 }
    let tab = Tab(id: id, title: "Terminal \(number)",
      sessionName: owner.sessionName + "-" + id.uuidString.lowercased(), number: number)
    tabs.append(tab)
    active = id
    return tab
  }

  package static func restore(owner: TerminalOwner, data: Data?, sessions: [String]) -> Self {
    let base = owner.sessionName
    let prefix = base + "-"
    // Rebuild exact drawer names from the thread. Never attach or kill using saved targets.
    var result = Self(owner: owner)
    var live: [String: UUID] = [:]
    for name in sessions {
      if name == base { live[name] = result.active; continue }
      guard name.hasPrefix(prefix) else { continue }
      let suffix = String(name.dropFirst(prefix.count))
      if let id = UUID(uuidString: suffix), id != result.active, id.uuidString.lowercased() == suffix {
        live[name] = id
      } else if let number = Int(suffix), number > 0, number < Int.max, String(number) == suffix {
        live[name] = UUID()
      }
    }
    guard !live.isEmpty else { return result }
    result.tabs = []
    let saved = data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    var selected: UUID?
    func number(for name: String) -> Int {
      if name == base { return 1 }
      if let n = Int(name.dropFirst(prefix.count)) { return n + 1 }
      var n = 2
      while result.tabs.contains(where: { $0.number == n }) || live[prefix + String(n - 1)] != nil { n += 1 }
      return n
    }
    for tab in saved?.tabs ?? [] {
      guard let id = live.removeValue(forKey: tab.sessionName) else { continue }
      if tab.id == saved?.active { selected = id }
      result.tabs.append(Tab(id: id, title: tab.title, sessionName: tab.sessionName,
        number: tab.number ?? number(for: tab.sessionName)))
    }
    for name in live.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
      let number = number(for: name)
      result.tabs.append(Tab(id: live[name]!, title: "Terminal \(number)", sessionName: name, number: number))
    }
    result.active = selected ?? result.tabs[0].id
    return result
  }
}
