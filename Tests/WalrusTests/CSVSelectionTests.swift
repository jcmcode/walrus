import WalrusCore

func csvSelectionTests(_ t: T) throws {
  t.eq([0, 25, 26, 51, 52, 701, 702].map(CSVSelection.columnLabel), ["A", "Z", "AA", "AZ", "BA", "ZZ", "AAA"])
  let range = CSVSelection(rowRange: 1...2, columnRange: 1...3)
  t.eq(range.address, "B2:D3")
  t.eq(CSVSelection(rowRange: 0...0, columnRange: 0...0).address, "A1")

  let table = CSVTable.parse("one,two,three,four\nprivate,\"x\ny\",\"a\t\"\"b\"\"\",\nother,kept\n")
  t.eq(table.copyText(for: range), "\"x\ny\"\t\"a\t\"\"b\"\"\"\t\"\"\nkept")
  let prompt = table.prompt(for: range, path: "path with spaces.csv", intent: .explain)
  t.expect(prompt.hasPrefix("Explain"))
  t.expect(prompt.contains("File \"path with spaces.csv\", cells B2:D3 (source lines 2–4)."))
  t.expect(prompt.contains("B2:D2  \"x\\ny\", \"a\\t\\\"b\\\"\", \"\""))
  t.expect(prompt.contains("B3:D3  \"kept\", <missing>, <missing>"))
  t.expect(prompt.contains("Record 3:"))
  t.expect(!prompt.contains("private") && !prompt.contains("other") && !prompt.contains("three"))
  let single = CSVSelection(rowRange: 1...1, columnRange: 3...3)
  t.eq(table.copyText(for: single), "\"\"")
  t.eq(table.copyText(for: CSVSelection(rowRange: 2...2, columnRange: 3...3)), "")
  let check = table.prompt(for: single, path: "sample.csv", intent: .checkIssues)
  t.expect(check.contains("data quality issues") && !check.contains("Record 3:"))
  let outside = CSVSelection(rowRange: 0...10, columnRange: 0...1)
  t.eq(table.copyText(for: outside), "")
  t.eq(table.prompt(for: outside, path: "sample.csv", intent: .explain), "")

  let wide = (0..<15).map { "cell\($0)" }.joined(separator: ",")
  let large = CSVTable.parse(Array(repeating: wide, count: 50).joined(separator: "\n"))
  let all = CSVSelection(rowRange: 0...49, columnRange: 0...14)
  let sample = large.prompt(for: all, path: "wide.csv", intent: .explain)
  t.expect(sample.contains("A1:O50") && sample.contains("A40:L40"))
  t.expect(sample.contains("270 selected cells omitted"))
  t.expect(!sample.contains("cell12"))

  let ticks = String(repeating: "`", count: 80)
  let long = String(repeating: "🚀", count: 600)
  let special = CSVTable.parse(ticks + "," + long)
  let both = CSVSelection(rowRange: 0...0, columnRange: 0...1)
  let quoted = special.prompt(for: both, path: "special.csv", intent: .explain)
  t.expect(quoted.contains("\n" + ticks + "`\n"))
  t.expect(quoted.contains("value truncated") && !quoted.contains(long))
  t.eq(special.copyText(for: both), ticks + "\t" + long)

  let fullRow = Array(repeating: String(repeating: "x", count: 120), count: 10).joined(separator: ",")
  let heavy = CSVTable.parse(Array(repeating: fullRow, count: 40).joined(separator: "\n"))
  let heavyPrompt = heavy.prompt(
    for: CSVSelection(rowRange: 0...39, columnRange: 0...9), path: "heavy.csv", intent: .checkIssues)
  let shownRows = heavyPrompt.split(separator: "\n").filter { $0.hasPrefix("A") && $0.contains(":J") }.count
  t.expect(shownRows > 0 && shownRows < 40 && heavyPrompt.utf8.count < 11_000)
  t.expect(heavyPrompt.contains("\((40 - shownRows) * 10) selected cells omitted"))

  let header = (1...15).map { "name\($0)" }.joined(separator: ",")
  let labeled = CSVTable.parse(header + "\n" + wide)
  let across = CSVSelection(rowRange: 1...1, columnRange: 1...14)
  let withoutLabels = labeled.prompt(for: across, path: "table.csv", intent: .explain)
  t.expect(!withoutLabels.contains("name"))
  let withLabels = labeled.prompt(for: across, path: "table.csv", intent: .explain, usingFirstRowAsLabels: true)
  t.expect(withLabels.contains("Column labels from the first record\nB = \"name2\""))
  t.expect(withLabels.contains("M = \"name13\"") && withLabels.contains("B2:M2") && withLabels.contains("2 selected cells omitted"))
  t.expect(!withLabels.contains("\"name1\"") && !withLabels.contains("name14") && !withLabels.contains("name15"))

  let shortHeader = CSVTable.parse(long + ",\n1,2,3")
  let shortLabels = shortHeader.prompt(
    for: CSVSelection(rowRange: 1...1, columnRange: 0...2), path: "table.csv", intent: .checkIssues,
    usingFirstRowAsLabels: true)
  t.expect(shortLabels.contains("A = \"" + String(repeating: "🚀", count: 15) + "\" (value truncated), B = \"\", C = <missing>"))
  t.expect(shortLabels.contains("A2:C2  \"1\", \"2\", \"3\"") && !shortLabels.contains(long))
}
