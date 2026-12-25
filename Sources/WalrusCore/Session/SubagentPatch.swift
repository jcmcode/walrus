import Foundation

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

  /// Nil when the row has to go whole.
  init?(from old: ChatItem, to new: ChatItem, base: Int) {
    guard old.id == new.id, let before = old.tool?.subagent?.children, !before.isEmpty,
      let after = new.tool?.subagent?.children, after.count >= before.count else { return nil }
    self.base = base
    count = after.count
    children = [:]
    // Unchanged children share their storage, so comparing them doesn't read the text.
    for i in after.indices where i >= before.count || after[i] != before[i] { children[i] = after[i] }
    row = new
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

/// One session's subagent rows as the host last sent them or, in the window, as it last applied
/// them. A patch is made from one and applied to the other, never to what is on screen, so it gives
/// exactly the row the host has.
struct DeliveredSubagents {
  private var rows: [Int: (sequence: Int, item: ChatItem)] = [:]

  /// Host: replaces the rows in `change` that can go as patches.
  mutating func pack(_ change: inout SessionChange, sequence: Int) {
    let sent = rows
    note(change, sequence: sequence)
    guard !change.full else { return }
    var patches: [Int: SubagentPatch] = [:]
    for (i, item) in change.edits {
      guard let last = sent[i] else { continue }
      patches[i] = SubagentPatch(from: last.item, to: item, base: last.sequence)
    }
    guard !patches.isEmpty else { return }
    for i in patches.keys { change.edits[i] = nil }
    change.patches = patches
  }

  /// Window: turns the patches in `change` back into rows. False when one doesn't follow what was
  /// applied here; its row is left out, and the window asks for the whole transcript.
  mutating func unpack(_ change: inout SessionChange, sequence: Int) -> Bool {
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
    note(change, sequence: sequence)
    return complete
  }

  private mutating func note(_ change: SessionChange, sequence: Int) {
    if change.full { rows.removeAll() }
    for (i, item) in change.edits { rows[i] = item.tool?.subagent == nil ? nil : (sequence, item) }
  }
}
