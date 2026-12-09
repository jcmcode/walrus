import AppKit
import SwiftUI
import WalrusCore

/// The grid shows records as they appear in the file, including a possible header on row 1.
struct CSVPreview: View {
  let table: CSVTable
  let path: String
  var ask: ((String) -> Void)?
  var askHelp = "Add a question about these cells to the chat draft"
  @Binding var labelsFromFirstRow: Bool
  @State private var selection: CSVSelection?
  @State private var issueJump: CSVRowJump?
  @State private var showingIssues = false

  var body: some View {
    VStack(spacing: 0) {
      if table.rows.isEmpty {
        Text(table.isTruncated ? "No complete records fit in the preview" : "This CSV is empty")
          .font(Theme.ui(13)).foregroundStyle(Theme.textMuted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        HStack(spacing: 9) {
          Text(selection?.address ?? "Select cells")
            .font(Theme.mono(11)).foregroundStyle(selection == nil ? Theme.textMuted : Theme.text)
            .lineLimit(1)
            .help("Drag across cells, or hold Shift and click or use the arrow keys to extend a selection.")
          Spacer(minLength: 1)
          Button {
            labelsFromFirstRow.toggle()
          } label: {
            ViewThatFits(in: .horizontal) {
              Label("Row 1 labels", systemImage: "rectangle.topthird.inset.filled").fixedSize()
              Image(systemName: "rectangle.topthird.inset.filled")
            }
            .foregroundStyle(labelsFromFirstRow ? Theme.accent : Theme.textMuted)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Use row 1 as column labels")
          .accessibilityAddTraits(labelsFromFirstRow ? .isSelected : [])
          .help("Use row 1 as column labels and include those names in questions to the agent.")
          Button {
            if let selection { Self.copy(table.copyText(for: selection)) }
          } label: {
            Image(systemName: "doc.on.doc")
          }
          .accessibilityLabel("Copy selection")
          .help("Copy selection (⌘C)")
          .disabled(selection == nil)
          if ask != nil {
            Menu {
              Button(CSVSelectionIntent.explain.menuTitle) { insert(selection, .explain) }
              Button(CSVSelectionIntent.checkIssues.menuTitle) { insert(selection, .checkIssues) }
            } label: {
              Label("Ask Agent", systemImage: "text.bubble")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .disabled(selection == nil)
            .help(askHelp)
          }
        }
        .font(Theme.ui(11)).padding(.horizontal, 8).frame(height: 30)
        .background(Theme.panel)
        Hairline()
        CSVGrid(table: table, selection: $selection, issueJump: issueJump, labelsFromFirstRow: labelsFromFirstRow,
                onAsk: ask == nil ? nil : insert)
      }

      Hairline()
      HStack(spacing: 8) {
        Text("\(table.rows.count) rows × \(table.columnCount) cols")
          .lineLimit(1)
          .accessibilityLabel("\(table.rows.count) rows, \(table.columnCount) columns")
        if table.isTruncated {
          Text("Partial preview")
            .foregroundStyle(Theme.amber)
            .help("This CSV exceeds the preview limits. Counts and issues cover the displayed portion.")
        }
        Spacer(minLength: 1)
        if table.issueCount > 0 {
          Button {
            showingIssues.toggle()
          } label: {
            Label("\(table.issueCount) \(table.issueCount == 1 ? "issue" : "issues")", systemImage: "exclamationmark.triangle")
          }
          .buttonStyle(.plain).foregroundStyle(Theme.amber)
          .popover(isPresented: $showingIssues) { issueList }
        }
      }
      .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
      .padding(.horizontal, 8).frame(height: 26).background(Theme.panel)
    }
    .background(Theme.bg)
  }

  private var issueList: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(table.issues.indices, id: \.self) { i in
          let issue = table.issues[i]
          Button {
            guard table.columnCount > 0, table.rows.indices.contains(issue.row) else { return }
            selection = CSVSelection(rowRange: issue.row...issue.row, columnRange: 0...(table.columnCount - 1))
            issueJump = CSVRowJump(row: issue.row)
            showingIssues = false
          } label: {
            VStack(alignment: .leading, spacing: 2) {
              Text("Row \(issue.row + 1)").font(Theme.mono(11, .semibold)).foregroundStyle(Theme.accent)
              Text(issue.message).font(Theme.ui(12)).foregroundStyle(Theme.text)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          if i != table.issues.indices.last { Hairline() }
        }
        if table.issueCount > table.issues.count {
          Text("Showing the first \(table.issues.count) issues.").font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        }
      }.padding(12)
    }
    .frame(width: 300, height: min(300, CGFloat(table.issues.count) * 62 + 20))
  }

  private func insert(_ selection: CSVSelection?, _ intent: CSVSelectionIntent) {
    guard let selection, let ask else { return }
    ask(table.prompt(for: selection, path: path, intent: intent, usingFirstRowAsLabels: labelsFromFirstRow))
  }

  fileprivate static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

private extension CSVSelectionIntent {
  var menuTitle: String {
    switch self {
    case .explain: "Explain Selection"
    case .checkIssues: "Check Selection for Issues"
    }
  }
}

/// Clicking the same issue twice should bring it back into view after scrolling away.
private struct CSVRowJump {
  let id = UUID()
  let row: Int
}

private struct CSVGrid: NSViewRepresentable {
  let table: CSVTable
  @Binding var selection: CSVSelection?
  let issueJump: CSVRowJump?
  let labelsFromFirstRow: Bool
  let onAsk: ((CSVSelection, CSVSelectionIntent) -> Void)?

  func makeNSView(context: Context) -> NSScrollView {
    let grid = CSVGridView(table: table)
    let scroll = NSScrollView()
    scroll.hasHorizontalScroller = true
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = grid
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let grid = scroll.documentView as? CSVGridView else { return }
    grid.onSelect = { selection = $0 }
    grid.onAsk = onAsk
    grid.applyTheme()
    grid.showColumnLabels(labelsFromFirstRow)
    if let issueJump, issueJump.id != grid.lastJump {
      grid.lastJump = issueJump.id
      grid.showRow(issueJump.row)
    }
  }
}

/// AppKit reuses visible cells and handles two-axis scrolling and column resizing. Selection
/// belongs to the grid because NSTableView's built-in selection covers whole rows or columns.
final class CSVGridView: NSTableView, NSTableViewDelegate, NSTableViewDataSource {
  private struct Position {
    let row: Int
    let column: Int
  }

  let csv: CSVTable
  var onSelect: ((CSVSelection?) -> Void)?
  var onAsk: ((CSVSelection, CSVSelectionIntent) -> Void)?
  var lastJump: UUID?
  private var anchor: Position?
  private var focus: Position?
  private(set) var selection: CSVSelection?
  private var draggingRows = false
  private var labelsFromFirstRow = false
  private var accent: NSColor?
  private let fieldID = NSUserInterfaceItemIdentifier("CSVCell")

  init(table: CSVTable) {
    csv = table
    super.init(frame: .zero)
    style = .plain
    rowHeight = 24
    gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
    intercellSpacing = NSSize(width: 1, height: 1)
    columnAutoresizingStyle = .noColumnAutoresizing
    allowsColumnReordering = false
    selectionHighlightStyle = .none
    usesAutomaticRowHeights = false
    setAccessibilityLabel("CSV table")
    setAccessibilityHelp("Use arrow keys to move between cells. Hold Shift to extend the selection.")
    let gutter = NSTableColumn(identifier: .init("row"))
    gutter.title = "#"
    gutter.width = CGFloat(String(table.rows.count).count * 8 + 22)
    gutter.resizingMask = []
    addTableColumn(gutter)
    for index in 0..<table.columnCount {
      let column = NSTableColumn(identifier: .init(String(index)))
      column.title = CSVSelection.columnLabel(index)
      column.minWidth = 48
      column.maxWidth = 800
      let sample = table.rows.prefix(24).compactMap { row -> Int? in
        guard index < row.cells.count else { return nil }
        return ComposerSnippet.prefix(row.cells[index], maxBytes: 144).prefix(36).count
      }.max() ?? 0
      column.width = CGFloat(max(76, min(248, sample * 7 + 22)))
      column.resizingMask = .userResizingMask
      addTableColumn(column)
    }
    delegate = self
    dataSource = self
    applyTheme()
    reloadData()
  }

  required init?(coder: NSCoder) { nil }

  func showColumnLabels(_ enabled: Bool) {
    guard enabled != labelsFromFirstRow, let cells = csv.rows.first?.cells else { return }
    labelsFromFirstRow = enabled
    for (index, column) in tableColumns.dropFirst().enumerated() {
      let letter = CSVSelection.columnLabel(index)
      let label = enabled && index < cells.count
        ? String(ComposerSnippet.prefix(cells[index], maxBytes: 160)).components(separatedBy: .whitespacesAndNewlines)
          .filter { !$0.isEmpty }.joined(separator: " ")
        : ""
      column.title = label.isEmpty ? letter : "\(letter) · \(label)"
      column.headerToolTip = column.title
    }
    headerView?.needsDisplay = true
  }

  func applyTheme() {
    let background = NSColor(Theme.bg), ink = NSColor(Theme.accent)
    guard backgroundColor != background || accent != ink || gridColor != NSColor(Theme.border) else { return }
    backgroundColor = background
    gridColor = NSColor(Theme.border)
    accent = ink
    reloadData()
  }

  func numberOfRows(in tableView: NSTableView) -> Int { csv.rows.count }

  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let column else { return nil }
    let field = makeView(withIdentifier: fieldID, owner: self) as? CSVCellView ?? CSVCellView()
    field.identifier = fieldID
    let cells = csv.rows[row].cells
    let col = Int(column.identifier.rawValue)
    let raw = col.flatMap { $0 < cells.count ? cells[$0] : nil }
    let label = col.map { CSVSelection.columnLabel($0) + String(row + 1) } ?? "Row \(row + 1)"
    // Limit the text handed to AppKit's layout engine; copy and agent actions use the source.
    let display = raw.map { String(ComposerSnippet.prefix($0, maxBytes: 512)) }
    field.textField?.stringValue = col == nil ? String(row + 1) : (display ?? "—")
    field.textField?.alignment = col == nil ? .right : .left
    field.textField?.textColor = NSColor(col == nil || raw == nil ? Theme.textMuted : Theme.text)
    field.textField?.setAccessibilityLabel(label)
    field.toolTip = col == nil ? label : raw.map { String(ComposerSnippet.prefix($0, maxBytes: 2_048)) } ?? "Missing field"
    field.paint(selected: col.map { contains(row, $0) } ?? false, gutter: col == nil)
    return field
  }

  private func contains(_ row: Int, _ column: Int) -> Bool {
    guard let selection else { return false }
    return selection.rowRange.contains(row) && selection.columnRange.contains(column)
  }

  private func updateSelection(from start: Position, to end: Position, notify: Bool = true) {
    anchor = start
    focus = end
    let next = CSVSelection(rowRange: min(start.row, end.row)...max(start.row, end.row),
                            columnRange: min(start.column, end.column)...max(start.column, end.column))
    guard selection != next else { return }
    selection = next
    repaintSelection()
    if notify { onSelect?(next) }
  }

  private func repaintSelection() {
    let visible = rows(in: visibleRect)
    let columns = columnIndexes(in: visibleRect)
    guard visible.location != NSNotFound else { return }
    for row in visible.location..<NSMaxRange(visible) {
      for col in columns where col > 0 {
        let field = view(atColumn: col, row: row, makeIfNecessary: false) as? CSVCellView
        field?.paint(selected: contains(row, col - 1), gutter: false)
      }
    }
  }

  func showRow(_ row: Int) {
    guard csv.rows.indices.contains(row), csv.columnCount > 0 else { return }
    updateSelection(from: Position(row: row, column: 0), to: Position(row: row, column: csv.columnCount - 1),
                    notify: false)
    scrollRowToVisible(row)
  }

  /// Rows otherwise claim the right-click and offer their own (empty) context menu.
  /// Every point in this read-only grid belongs to the same rectangle selection.
  override func hitTest(_ point: NSPoint) -> NSView? {
    super.hitTest(point) == nil ? nil : self
  }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let row = row(at: point), column = column(at: point)
    guard row >= 0, column >= 0, csv.columnCount > 0 else { return }
    window?.makeFirstResponder(self)
    draggingRows = column == 0
    let cell = Position(row: row, column: max(0, column - 1))
    let start = event.modifierFlags.contains(.shift) ? anchor ?? cell : cell
    updateSelection(from: draggingRows ? Position(row: start.row, column: 0) : start,
                    to: draggingRows ? Position(row: row, column: csv.columnCount - 1) : cell)
  }

  override func mouseDragged(with event: NSEvent) {
    guard let anchor, csv.columnCount > 0, !csv.rows.isEmpty else { return }
    autoscroll(with: event)
    var point = convert(event.locationInWindow, from: nil)
    point.x = min(max(point.x, 0), rect(ofColumn: numberOfColumns - 1).maxX - 1)
    point.y = min(max(point.y, 0), rect(ofRow: numberOfRows - 1).maxY - 1)
    let row = row(at: point), column = column(at: point)
    guard row >= 0, column >= 0 else { return }
    updateSelection(from: anchor, to: Position(row: row, column: draggingRows ? csv.columnCount - 1 : max(0, column - 1)))
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let point = convert(event.locationInWindow, from: nil)
    let row = row(at: point), column = column(at: point)
    guard row >= 0, column >= 0, csv.columnCount > 0 else { return nil }
    if column == 0 {
      updateSelection(from: Position(row: row, column: 0), to: Position(row: row, column: csv.columnCount - 1))
    } else if !contains(row, column - 1) {
      let cell = Position(row: row, column: column - 1)
      updateSelection(from: cell, to: cell)
    }
    let menu = NSMenu()
    menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "").target = self
    if onAsk != nil {
      menu.addItem(.separator())
      for intent in [CSVSelectionIntent.explain, .checkIssues] {
        let item = menu.addItem(withTitle: intent.menuTitle, action: #selector(askAboutSelection(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = intent
      }
    }
    return menu
  }

  @objc private func askAboutSelection(_ sender: NSMenuItem) {
    // An agent can replace the file while the native menu is tracking. Only the mounted
    // revision may contribute cells to the draft.
    guard window != nil, let selection, let intent = sender.representedObject as? CSVSelectionIntent else { return }
    onAsk?(selection, intent)
  }

  override func keyDown(with event: NSEvent) {
    let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
    guard modifiers.isSubset(of: .shift), !csv.rows.isEmpty, csv.columnCount > 0 else {
      super.keyDown(with: event)
      return
    }
    var dr = 0, dc = 0
    switch event.keyCode {
    case 123: dc = -1
    case 124: dc = 1
    case 125: dr = 1
    case 126: dr = -1
    default: super.keyDown(with: event); return
    }
    let next = focus.map { Position(row: min(max($0.row + dr, 0), csv.rows.count - 1),
                                    column: min(max($0.column + dc, 0), csv.columnCount - 1)) }
      ?? Position(row: 0, column: 0)
    updateSelection(from: modifiers.contains(.shift) ? anchor ?? next : next, to: next)
    scrollRowToVisible(next.row)
    scrollColumnToVisible(next.column + 1)
  }

  @objc func copy(_ sender: Any?) {
    if let selection { CSVPreview.copy(csv.copyText(for: selection)) }
  }

  override func selectAll(_ sender: Any?) {
    guard !csv.rows.isEmpty, csv.columnCount > 0 else { return }
    updateSelection(from: Position(row: 0, column: 0), to: Position(row: csv.rows.count - 1, column: csv.columnCount - 1))
  }
}

private final class CSVCellView: NSTableCellView {
  init() {
    super.init(frame: .zero)
    wantsLayer = true
    let label = NSTextField(labelWithString: "")
    label.font = NSFont.systemFont(ofSize: 12)
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.cell?.usesSingleLineMode = true
    addSubview(label)
    textField = label
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    textField?.frame = bounds.insetBy(dx: 7, dy: 4)
  }

  func paint(selected: Bool, gutter: Bool) {
    layer?.backgroundColor = selected ? NSColor(Theme.accent).withAlphaComponent(0.26).cgColor
      : (gutter ? NSColor(Theme.sidebar).cgColor : nil)
    setAccessibilitySelected(selected)
  }
}
