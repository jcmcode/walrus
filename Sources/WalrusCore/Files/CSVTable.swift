import Foundation

/// A bounded preview. Rows retain their source order and physical line numbers so a
/// selection can still point to its file when one quoted field spans several lines.
package struct CSVTable: Sendable {
  package struct Row: Equatable, Sendable {
    package let cells: [String]
    package let lines: ClosedRange<Int>
  }

  package struct Issue: Equatable, Sendable {
    /// Index in `rows`, including the first record when displayed as a header.
    package let row: Int
    package let message: String
  }

  package private(set) var rows: [Row] = []
  package private(set) var columnCount = 0
  package private(set) var issues: [Issue] = []
  package private(set) var issueCount = 0
  package private(set) var isTruncated = false

  package static func isCSV(_ path: String) -> Bool {
    (path as NSString).pathExtension.lowercased() == "csv"
  }

  /// Keep the UTF-8 signature in the editable source. Only the parsed grid skips it.
  /// NUL bytes commonly indicate a UTF-16 export, which needs conversion before editing.
  package static func source(from data: Data) -> String? {
    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
    // Foundation can consume the signature while decoding. Restore the exact source bytes.
    return data.starts(with: [0xef, 0xbb, 0xbf]) ? String(decoding: data, as: UTF8.self) : text
  }

  /// Commas and quotes are ASCII syntax even beside a Unicode combining mark. Parse
  /// their bytes, preserving all other text, including the spelling of quoted newlines.
  package static func parse(_ text: String) -> CSVTable {
    var parser = Parser(text)
    return parser.parse()
  }

  private struct Parser {
    static let maxBytes = 4_000_000
    static let maxRows = 5_000
    static let maxColumns = 64
    static let maxIssues = 100

    let bytes: [UInt8]
    let end: Int
    var offset: Int
    var line = 1
    var table = CSVTable()
    var firstWidth: Int?

    init(_ text: String) {
      bytes = Array(text.utf8.prefix(Self.maxBytes + 1))
      end = min(bytes.count, Self.maxBytes)
      offset = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
      table.isTruncated = bytes.count > end
    }

    mutating func parse() -> CSVTable {
      while offset < end, table.rows.count < Self.maxRows {
        let startLine = line
        let issuesBeforeRow = table.issues.count, countBeforeRow = table.issueCount
        var cells: [String] = []
        var width = 0
        repeat {
          if width > 0 { offset += 1 }  // comma between fields
          width += 1
          if let value = readField(column: width) { cells.append(value) }
        } while offset < end && bytes[offset] == 0x2c

        // The byte limit landed inside a record. Its fields and quote diagnostics could
        // both change with the remaining bytes, so expose only the complete records.
        if offset == end, bytes.count > end {
          table.issues.removeLast(table.issues.count - issuesBeforeRow)
          table.issueCount = countBeforeRow
          break
        }
        if let firstWidth, width != firstWidth {
          report("Expected \(firstWidth) \(firstWidth == 1 ? "field" : "fields") from the first record, found \(width).")
        } else if firstWidth == nil {
          firstWidth = width
        }
        table.rows.append(Row(cells: cells, lines: startLine...line))
        table.columnCount = max(table.columnCount, cells.count)
        if width > cells.count { table.isTruncated = true }
        if offset < end { advanceNewline() }
      }
      if offset < end { table.isTruncated = true }
      return table
    }

    mutating func readField(column: Int) -> String? {
      let keep = column <= Self.maxColumns
      var value = ""
      var unexpectedQuote = false
      if offset < end, bytes[offset] == 0x22 {
        offset += 1
        let start = offset
        var escaped = false
        var closed = false
        while offset < end {
          if bytes[offset] == 0x22 {
            if offset + 1 < end, bytes[offset + 1] == 0x22 {
              escaped = true
              offset += 2
            } else {
              closed = true
              break
            }
          } else if isNewline(bytes[offset]) {
            advanceNewline()
          } else {
            offset += 1
          }
        }
        if keep {
          value = String(decoding: bytes[start..<offset], as: UTF8.self)
          if escaped { value = value.replacingOccurrences(of: "\"\"", with: "\"", options: .literal) }
        }
        guard closed else {
          report("Column \(column) has an unclosed quoted field.")
          return keep ? value : nil
        }
        offset += 1
        if offset < end, bytes[offset] != 0x2c, !isNewline(bytes[offset]) {
          let sourceLine = line
          report("Column \(column) has text after its closing quote on line \(sourceLine).")
          unexpectedQuote = true
        }
      }

      let start = offset
      while offset < end, bytes[offset] != 0x2c, !isNewline(bytes[offset]) {
        if bytes[offset] == 0x22, !unexpectedQuote {
          let sourceLine = line
          report("Column \(column) contains a quote inside an unquoted field on line \(sourceLine).")
          unexpectedQuote = true
        }
        offset += 1
      }
      guard keep else { return nil }
      if start < offset { value += String(decoding: bytes[start..<offset], as: UTF8.self) }
      return value
    }

    func isNewline(_ byte: UInt8) -> Bool { byte == 0x0a || byte == 0x0d }

    mutating func advanceNewline() {
      if bytes[offset] == 0x0d, offset + 1 < end, bytes[offset + 1] == 0x0a { offset += 1 }
      offset += 1
      line += 1
    }

    mutating func report(_ message: @autoclosure () -> String) {
      if table.issues.count < Self.maxIssues {
        table.issues.append(Issue(row: table.rows.count, message: message()))
      }
      table.issueCount += 1
    }
  }
}
