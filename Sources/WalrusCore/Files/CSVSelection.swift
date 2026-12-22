import Foundation

/// Coordinates refer to the original records, including the first one, so an agent and
/// the grid can refer to the same cells even when the file has no header.
package struct CSVSelection: Hashable, Sendable {
  package let rowRange: ClosedRange<Int>
  package let columnRange: ClosedRange<Int>

  package init(rowRange: ClosedRange<Int>, columnRange: ClosedRange<Int>) {
    self.rowRange = rowRange
    self.columnRange = columnRange
  }

  package static func columnLabel(_ zeroBased: Int) -> String {
    guard zeroBased >= 0 else { return "" }
    var column = zeroBased
    var letters: [UInt8] = []
    repeat {
      letters.append(UInt8(65 + column % 26))
      column = column / 26 - 1
    } while column >= 0
    return String(decoding: letters.reversed(), as: UTF8.self)
  }

  package var address: String {
    guard rowRange.lowerBound >= 0, rowRange.upperBound < Int.max, columnRange.lowerBound >= 0 else { return "" }
    let first = "\(Self.columnLabel(columnRange.lowerBound))\(rowRange.lowerBound + 1)"
    let last = "\(Self.columnLabel(columnRange.upperBound))\(rowRange.upperBound + 1)"
    return first == last ? first : "\(first):\(last)"
  }
}

package enum CSVSelectionIntent: Sendable {
  case explain
  case checkIssues
}

extension CSVTable {
  private func contains(_ selection: CSVSelection) -> Bool {
    selection.rowRange.lowerBound >= 0 && selection.rowRange.upperBound < rows.count
      && selection.columnRange.lowerBound >= 0 && selection.columnRange.upperBound < columnCount
  }

  /// Tab-separated clipboard data keeps quoted newlines and tabs in their original cell.
  /// A short record stays short. An explicitly empty field is quoted to distinguish it
  /// from a record with no fields inside the selection.
  package func copyText(for selection: CSVSelection) -> String {
    guard contains(selection) else { return "" }
    let columns = selection.columnRange.lowerBound..<(selection.columnRange.upperBound + 1)
    let needsQuotes = CharacterSet(charactersIn: "\"\t\n\r")
    return selection.rowRange.map { r in
      let cells = rows[r].cells
      return columns.clamped(to: cells.indices)
        .map { index in
          let cell = cells[index]
          if cell.isEmpty || cell.rangeOfCharacter(from: needsQuotes) != nil {
            return "\"" + cell.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
          }
          return cell
        }.joined(separator: "\t")
    }.joined(separator: "\n")
  }

  /// The draft names the whole range, but quotes a bounded rectangle from its top left.
  /// Each row has a cell address, since a CSV record can span several physical lines.
  package func prompt(
    for selection: CSVSelection, path: String, intent: CSVSelectionIntent, usingFirstRowAsLabels: Bool = false
  ) -> String {
    guard contains(selection) else { return "" }
    let question: String
    switch intent {
    case .explain: question = "Explain the selected CSV cells."
    case .checkIssues: question = "Check the selected CSV cells for data quality issues and suggest fixes."
    }
    let firstLine = rows[selection.rowRange.lowerBound].lines.lowerBound
    let lastLine = rows[selection.rowRange.upperBound].lines.upperBound
    let lines = firstLine == lastLine ? "source line \(firstLine)" : "source lines \(firstLine)–\(lastLine)"
    let pathPrefix = ComposerSnippet.prefix(path, maxBytes: 1_024)
    let file = String(pathPrefix).debugDescription + (pathPrefix.endIndex < path.endIndex ? " (path truncated)" : "")
    let title = "\(question)\nFile \(file), cells \(selection.address) (\(lines))."
    let left = selection.columnRange.lowerBound
    let columns = left...min(left + 11, selection.columnRange.upperBound)
    let firstColumn = CSVSelection.columnLabel(left)
    let lastColumn = CSVSelection.columnLabel(columns.upperBound)
    var excerpt: [String] = []
    var bytes = 0
    for row in selection.rowRange.prefix(40) {
      let number = row + 1
      let address = columns.count == 1 ? "\(firstColumn)\(number)" : "\(firstColumn)\(number):\(lastColumn)\(number)"
      let cells = rows[row].cells
      let values = columns.map { promptValue(in: cells, at: $0, maxBytes: 120) }
      let line = address + "  " + values.joined(separator: ", ")
      if bytes + line.utf8.count > 10_000 { break }
      excerpt.append(line)
      bytes += line.utf8.count + 1
    }
    let total = selection.rowRange.count * selection.columnRange.count
    let omitted = total - excerpt.count * columns.count
    if usingFirstRowAsLabels, !excerpt.isEmpty {
      let names = columns.map { column in
        CSVSelection.columnLabel(column) + " = " + promptValue(in: rows[0].cells, at: column, maxBytes: 60)
      }
      excerpt.insert("Column labels from the first record\n" + names.joined(separator: ", "), at: 0)
    }
    if omitted > 0 { excerpt.append("\(omitted) selected cell\(omitted == 1 ? "" : "s") omitted from this excerpt.") }

    let relevant = issues.filter { selection.rowRange.contains($0.row) }
    for issue in relevant.prefix(5) { excerpt.append("Record \(issue.row + 1): \(issue.message)") }
    if relevant.count > 5 { excerpt.append("\(relevant.count - 5) more recorded issues in these rows.") }
    if issues.count < issueCount { excerpt.append("The file has additional issues beyond the recorded details.") }
    if isTruncated { excerpt.append("The preview covers only part of the file.") }
    return ComposerSnippet.fenced(excerpt.joined(separator: "\n"), title: title)
  }

  private func promptValue(in cells: [String], at column: Int, maxBytes: Int) -> String {
    guard column < cells.count else { return "<missing>" }
    let cell = cells[column]
    let prefix = ComposerSnippet.prefix(cell, maxBytes: maxBytes)
    return String(prefix).debugDescription + (prefix.endIndex < cell.endIndex ? " (value truncated)" : "")
  }
}
