import Foundation

/// Auto-expanded tool rows measure all displayed text. Bound layout work by showing the command's
/// start, failure tail and omitted count. Copy retains full output.
package struct OutputPreview: Equatable {
  /// The text to lay out: the whole output, or head + marker + tail.
  package let text: String
  package let totalLines: Int
  package let truncated: Bool

  package static let maxLines = 300
  package static let maxBytes = 32 * 1024

  package init(_ full: String, maxLines: Int = OutputPreview.maxLines, maxBytes: Int = OutputPreview.maxBytes) {
    var lines = 1
    for byte in full.utf8 where byte == 10 { lines += 1 }
    totalLines = lines
    guard lines > maxLines || full.utf8.count > maxBytes else {
      text = full
      truncated = false
      return
    }
    truncated = true
    let bytes = Array(full.utf8)
    let newlines = bytes.indices.filter { bytes[$0] == 10 }
    let keepLines = max(1, maxLines / 2)
    let keepBytes = max(1, maxBytes / 2)
    // Head: up to the newline that ends line `keepLines`, at most `keepBytes`.
    var headEnd = min(bytes.count, keepBytes)
    if newlines.count >= keepLines { headEnd = min(headEnd, newlines[keepLines - 1]) }
    headEnd = Self.boundary(bytes, headEnd)
    // Tail: after the newline that starts the last `keepLines` lines, at most `keepBytes`.
    var tailStart = max(headEnd, bytes.count - keepBytes)
    if newlines.count >= keepLines { tailStart = max(tailStart, newlines[newlines.count - keepLines] + 1) }
    tailStart = Self.boundary(bytes, tailStart)
    let head = String(decoding: bytes[..<headEnd], as: UTF8.self)
    let tail = String(decoding: bytes[tailStart...], as: UTF8.self)
    let hiddenLines = newlines.lazy.filter { $0 >= headEnd && $0 < tailStart }.count
    let hidden = hiddenLines > 1
      ? "\(hiddenLines - 1) more lines"
      : ByteCountFormatter.string(fromByteCount: Int64(tailStart - headEnd), countStyle: .file) + " more"
    text = head + "\n… \(hidden) …\n" + tail
  }

  /// Moves `i` back off UTF-8 continuation bytes so a cut never splits a scalar.
  private static func boundary(_ bytes: [UInt8], _ i: Int) -> Int {
    var i = i
    while i > 0, i < bytes.count, bytes[i] & 0xC0 == 0x80 { i -= 1 }
    return i
  }
}
