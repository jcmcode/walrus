import Foundation

/// The rows a session changed. `children` holds the rows where only the row's own fields and those
/// of its subagent's children changed, as the reducer reported them.
struct RowEdits {
  private(set) var rows = IndexSet()
  private(set) var children: [Int: IndexSet] = [:]

  init(rows: IndexSet = [], children: [Int: IndexSet] = [:]) {
    self.rows = rows
    self.children = children
  }

  var all: IndexSet { rows.union(IndexSet(children.keys)) }
  var isEmpty: Bool { rows.isEmpty && children.isEmpty }

  mutating func formUnion(_ other: RowEdits) {
    rows.formUnion(other.rows)
    children.merge(other.children) { $0.union($1) }
    for i in other.rows { children[i] = nil }
    for i in other.children.keys where rows.contains(i) { children[i] = nil }
  }
}

/// A subagent's row without the children the window already has. The row holds the subagent's whole
/// transcript, often megabytes, which every event from a running one would otherwise send again.
struct SubagentPatch: Codable {
  /// The delivery that last carried this row, which the window must have applied.
  var base: Int
  /// The row without its children.
  var row: ChatItem
  var count: Int
  /// The children changed or added since `base`, by position.
  var children: [Int: ChatItem]

  /// `touched` is every child edited since `base`, when there were `sent`. Content isn't compared:
  /// equal strings can differ in their bytes. Nil when the row has to go whole.
  init?(_ item: ChatItem, touched: IndexSet, sent: Int, base: Int) {
    guard let kids = item.tool?.subagent?.children, kids.count >= sent,
      (sent..<kids.count).allSatisfy(touched.contains), touched.allSatisfy(kids.indices.contains) else { return nil }
    self.base = base
    count = kids.count
    children = Dictionary(uniqueKeysWithValues: touched.map { ($0, kids[$0]) })
    row = item
    row.tool?.subagent?.children = []
  }

  /// Nil when this doesn't fit `old`.
  func applied(to old: ChatItem) -> ChatItem? {
    guard old.id == row.id, var kids = old.tool?.subagent?.children else { return nil }
    for (i, child) in children.sorted(by: { $0.key < $1.key }) {
      if kids.indices.contains(i) { kids[i] = child }
      else if i == kids.count { kids.append(child) }
      else { return nil }
    }
    guard kids.count == count, row.tool?.subagent != nil else { return nil }
    var item = row
    item.tool?.subagent?.children = kids
    return item
  }
}

/// Host: how one session's subagent rows stood when last sent.
struct SentSubagents {
  private var rows: [Int: (sequence: Int, children: Int)] = [:]

  /// Replaces the rows in `change` that can go as patches.
  mutating func pack(_ change: inout SessionChange, _ edits: RowEdits?, sequence: Int) {
    if change.full { rows.removeAll() }
    var patches: [Int: SubagentPatch] = [:]
    for (i, item) in change.edits {
      if let last = rows[i], let touched = edits?.children[i] {
        patches[i] = SubagentPatch(item, touched: touched, sent: last.children, base: last.sequence)
      }
      rows[i] = item.tool?.subagent.map { (sequence, $0.children.count) }
    }
    guard !patches.isEmpty else { return }
    for i in patches.keys { change.edits[i] = nil }
    change.patches = patches
  }
}

/// Window: one session's subagent rows as last applied. A patch is applied to these, never to what
/// is on screen, so it gives exactly the row the host has.
struct AppliedSubagents {
  private var rows: [Int: (sequence: Int, item: ChatItem)] = [:]

  /// Turns the patches in `change` back into rows and drops the rows that don't fit onto the
  /// `shown` ones: a new mirror can start with a later delivery. False when that leaves the mirror
  /// without some of the host's rows, and the window has to ask for all of them.
  mutating func unpack(_ change: inout SessionChange, onto shown: Int, sequence: Int) -> Bool {
    var complete = true
    for (i, patch) in change.patches ?? [:] {
      if let last = rows[i], last.sequence == patch.base, let item = patch.applied(to: last.item) {
        change.edits[i] = item
      } else {
        rows[i] = nil
        complete = false
      }
    }
    change.patches = nil
    if change.full { rows.removeAll() }
    var count = change.full ? 0 : shown
    for (i, item) in change.edits.sorted(by: { $0.key < $1.key }) {
      if i <= count {
        count = max(count, i + 1)
        rows[i] = item.tool?.subagent == nil ? nil : (sequence, item)
      } else {
        rows[i] = nil
        change.edits[i] = nil
      }
    }
    return complete && count == change.count
  }
}
