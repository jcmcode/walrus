import Foundation

/// Persist only saved files. Quit handles unsaved documents separately.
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

  /// Store pane paths separately so older builds can still open every file.
  package struct Split: Codable, Equatable, Sendable {
    package struct Pane: Codable, Equatable, Sendable {
      package var tabs: [String]
      package var selected: String?
      package init(tabs: [String], selected: String? = nil) {
        self.tabs = tabs
        self.selected = selected
      }
    }
    package var root: WorkspaceNode
    package var focused: UUID?
    /// By the pane's id in `root`.
    package var panes: [String: Pane]
    package init(root: WorkspaceNode, focused: UUID? = nil, panes: [String: Pane]) {
      self.root = root
      self.focused = focused
      self.panes = panes
    }
  }

  /// Every open file, whichever pane it is in.
  package var tabs: [Tab]
  package var selected: String?
  package var visible: Bool
  package var expanded: Bool
  package var width: Double?
  /// Nil for one pane.
  package var split: Split?
  /// The checkout the user picked to work in. Nil follows the chat.
  package var checkout: String?

  /// Respect an intentionally empty workspace on launch. Older builds omit this flag.
  package var closed: Closed?

  package struct Closed: Codable, Equatable, Sendable {
    /// The chat that was closed; nil for a terminal or browser.
    package var chat: UUID?
    package var checkout: String?
    package init(chat: UUID? = nil, checkout: String? = nil) {
      self.chat = chat
      self.checkout = checkout
    }
    package init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      chat = try? c.decodeIfPresent(UUID.self, forKey: .chat)
      checkout = try? c.decodeIfPresent(String.self, forKey: .checkout)
    }
  }

  package init(
    tabs: [Tab], selected: String? = nil, visible: Bool = false, expanded: Bool = false, width: Double? = nil,
    split: Split? = nil, checkout: String? = nil, closed: Closed? = nil
  ) {
    self.tabs = tabs
    self.selected = selected
    self.visible = visible
    self.expanded = expanded
    self.width = width
    self.split = split
    self.checkout = checkout
    self.closed = closed
  }

  /// Each field on its own, so a value another build wrote never loses the list.
  package init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    tabs = ((try? c.decode([LenientValue<Tab>].self, forKey: .tabs)) ?? []).compactMap(\.value)
    selected = try? c.decodeIfPresent(String.self, forKey: .selected)
    visible = (try? c.decodeIfPresent(Bool.self, forKey: .visible)) ?? false
    expanded = (try? c.decodeIfPresent(Bool.self, forKey: .expanded)) ?? false
    width = (try? c.decodeIfPresent(Double.self, forKey: .width)).flatMap { $0 > 0 && $0 <= 1 ? $0 : nil }
    split = try? c.decodeIfPresent(Split.self, forKey: .split)
    checkout = try? c.decodeIfPresent(String.self, forKey: .checkout)
    closed = try? c.decodeIfPresent(Closed.self, forKey: .closed)
  }

  package static func decode(_ data: Data) -> [UUID: EditorTabs] {
    let raw = (try? JSONDecoder().decode([String: EditorTabs].self, from: data)) ?? [:]
    return Dictionary(uniqueKeysWithValues: raw.compactMap { key, tabs in UUID(uuidString: key).map { ($0, tabs) } })
  }

  package static func encode(_ all: [UUID: EditorTabs]) -> Data? {
    try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: all.map { ($0.uuidString, $1) }))
  }
}
