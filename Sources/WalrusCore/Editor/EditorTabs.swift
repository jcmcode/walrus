import Foundation

/// A project's open editor tabs, as remembered between launches. Files only: a new document
/// that was never saved is handled by the question asked on quitting.
package struct EditorTabs: Codable, Equatable, Sendable {
  package struct Tab: Codable, Equatable, Sendable {
    package var path: String
    /// The caret's 1-based line.
    package var line: Int?
    /// The chat it was opened from.
    package var thread: UUID?
    package init(path: String, line: Int? = nil, thread: UUID? = nil) {
      self.path = path
      self.line = line
      self.thread = thread
    }
  }

  package var tabs: [Tab]
  package var selected: String?
  package var visible: Bool
  package var expanded: Bool
  package var width: Double?

  package init(tabs: [Tab], selected: String? = nil, visible: Bool = false, expanded: Bool = false, width: Double? = nil) {
    self.tabs = tabs
    self.selected = selected
    self.visible = visible
    self.expanded = expanded
    self.width = width
  }

  /// Each field on its own, so a value another build wrote never loses the list.
  package init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    tabs = ((try? c.decode([Lossy].self, forKey: .tabs)) ?? []).compactMap(\.tab)
    selected = try? c.decodeIfPresent(String.self, forKey: .selected)
    visible = (try? c.decodeIfPresent(Bool.self, forKey: .visible)) ?? false
    expanded = (try? c.decodeIfPresent(Bool.self, forKey: .expanded)) ?? false
    width = (try? c.decodeIfPresent(Double.self, forKey: .width)).flatMap { $0 > 0 && $0 <= 1 ? $0 : nil }
  }

  /// A tab that can't be read is left out alone.
  private struct Lossy: Decodable {
    let tab: Tab?
    init(from decoder: Decoder) throws { tab = try? Tab(from: decoder) }
  }

  package static func decode(_ data: Data) -> [UUID: EditorTabs] {
    let raw = (try? JSONDecoder().decode([String: EditorTabs].self, from: data)) ?? [:]
    return Dictionary(uniqueKeysWithValues: raw.compactMap { key, tabs in UUID(uuidString: key).map { ($0, tabs) } })
  }

  package static func encode(_ all: [UUID: EditorTabs]) -> Data? {
    try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: all.map { ($0.uuidString, $1) }))
  }
}
