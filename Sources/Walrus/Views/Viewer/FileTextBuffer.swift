/// Swift String equality treats different Unicode spellings of a character as equal.
/// CSV values can be identifiers, so editing, saving and reloading them tracks their
/// original UTF-8. Views use the revision and cached dirty state without walking the file.
struct FileTextBuffer {
  private(set) var text: String
  private(set) var savedText: String
  private(set) var revision = 0
  private(set) var isDirty = false

  init(_ text: String = "") {
    self.text = text
    savedText = text
  }

  static func matches(_ lhs: String, _ rhs: String, csv: Bool) -> Bool {
    // The counts are stored for native strings, so most unequal texts are told apart at once.
    csv ? lhs.utf8.count == rhs.utf8.count && lhs.utf8.elementsEqual(rhs.utf8) : lhs == rhs
  }

  @discardableResult
  mutating func edit(_ value: String, csv: Bool) -> Bool {
    guard !Self.matches(text, value, csv: csv) else { return false }
    text = value
    revision += 1
    isDirty = !Self.matches(text, savedText, csv: csv)
    return true
  }

  /// A write can finish after a later edit. Keep that edit dirty against what landed.
  mutating func saved(_ snapshot: String, csv: Bool) {
    savedText = snapshot
    isDirty = !Self.matches(text, snapshot, csv: csv)
  }

  /// Returns whether a source editor needs to install new text and drop its old undo history.
  @discardableResult
  mutating func load(_ disk: String, csv: Bool) -> Bool {
    let changed = !Self.matches(text, disk, csv: csv)
    if changed {
      text = disk
      revision += 1
    }
    savedText = disk
    isDirty = false
    return changed
  }
}
