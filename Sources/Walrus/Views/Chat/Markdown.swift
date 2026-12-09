import AppKit
import SwiftUI
import WalrusCore

// MARK: - Parser

enum MDBlock {
  case paragraph(AttributedString)
  case heading(Int, AttributedString)
  case code(lang: String, text: String, highlighted: AttributedString)
  case list([MDListItem])
  case quote([MDBlock])
  case table(headers: [AttributedString], rows: [[AttributedString]])
  case rule
}

struct MDListItem {
  var indent: Int
  var marker: String  // "•" or "1."
  var text: AttributedString
}

enum MarkdownParser {
  private struct Checkpoint {
    var bytes = 0
    var blocks = 0
  }

  private final class Document {
    let text: String
    let blocks: [MDBlock]
    let checkpoint: Checkpoint

    init(_ text: String, blocks: [MDBlock], checkpoint: Checkpoint) {
      self.text = text
      self.blocks = blocks
      self.checkpoint = checkpoint
    }
  }

  nonisolated(unsafe) private static let cache: NSCache<NSString, Document> = {
    let c = NSCache<NSString, Document>()
    c.countLimit = 400
    c.totalCostLimit = 16 * 1024 * 1024
    return c
  }()

  /// Parsed blocks carry theme colors (inline code, links, highlighted code), so each theme
  /// gets its own cache entries and a theme switch re-renders instead of showing stale colors.
  private static var themeKey: String { Theme.palette.colorCacheKey }

  /// Drops every parsed document, as memory pressure does. Used by the layout soak.
  static func purgeCache() { cache.removeAllObjects() }

  /// A remounted lazy row can lay out its finished message immediately.
  static func cachedBlocks(_ text: String, messageID: String?) -> [MDBlock]? {
    guard let messageID, let document = cache.object(forKey: "\(themeKey)/message/\(messageID)" as NSString),
      document.text == text else { return nil }
    return document.blocks
  }

  /// Pre-parse the assistant messages among the newest `tail` items off the main thread so
  /// switching to a thread renders cached markdown synchronously on the first frame. The
  /// default covers the last page and two nearby pages that can mount in the viewport.
  static func prewarm(_ items: [ChatItem], tail: Int = 3 * TranscriptLayout.pageSize) {
    for item in items.suffix(tail).reversed() where item.kind == .assistant && !item.text.isEmpty {
      if Task.isCancelled { return }
      if cachedBlocks(item.text, messageID: item.id) == nil {
        _ = blocks(item.text, messageID: item.id)
      }
    }
  }

  /// One version per message, including the highlighted code. On append, restart
  /// after the last completed blank line or closing fence outside a code block.
  static func blocks(_ text: String, messageID: String?) -> [MDBlock] {
    let key = "\(themeKey)/\(messageID.map { "message/\($0)" } ?? "text/\(text.hashValue)")" as NSString
    let previous = cache.object(forKey: key)
    if let previous, previous.text == text { return previous.blocks }

    var prefix = Checkpoint()
    var blocks: [MDBlock] = []
    if let previous, previous.checkpoint.bytes > 0,
      text.utf8.starts(with: previous.text.utf8.prefix(previous.checkpoint.bytes))
    {
      prefix = previous.checkpoint
      blocks = Array(previous.blocks.prefix(prefix.blocks))
    }
    var tail = Checkpoint()
    let source = prefix.bytes == 0 ? text : String(decoding: text.utf8.dropFirst(prefix.bytes), as: UTF8.self)
    blocks += parse(source, checkpoint: &tail)
    let end = Checkpoint(bytes: prefix.bytes + tail.bytes, blocks: prefix.blocks + tail.blocks)
    cache.setObject(Document(text, blocks: blocks, checkpoint: end), forKey: key, cost: text.utf8.count)
    return blocks
  }

  static func inline(_ s: String) -> AttributedString {
    var opts = AttributedString.MarkdownParsingOptions()
    opts.interpretedSyntax = .inlineOnlyPreservingWhitespace
    guard var a = try? AttributedString(markdown: s, options: opts) else {
      return AttributedString(s)
    }
    for run in a.runs {
      if run.inlinePresentationIntent?.contains(.code) == true {
        a[run.range].backgroundColor = Theme.raised
        a[run.range].foregroundColor = SyntaxHighlight.Colors.current.inlineCode
      }
      if run.link != nil {
        a[run.range].foregroundColor = Theme.blue
      }
    }
    return a
  }

  private static func parse(_ text: String, checkpoint: inout Checkpoint, quoteDepth: Int = 0) -> [MDBlock] {
    let raw = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
    let lines = raw.enumerated().map { i, bytes in
      String(decoding: i + 1 < raw.count && bytes.last == 13 ? bytes.dropLast() : bytes[...], as: UTF8.self)
    }
    var out: [MDBlock] = []
    var para: [String] = []
    var list: [MDListItem] = []
    var i = 0

    func flushPara() {
      if !para.isEmpty {
        out.append(.paragraph(inline(para.joined(separator: "\n"))))
        para = []
      }
    }
    func flushList() {
      if !list.isEmpty {
        out.append(.list(list))
        list = []
      }
    }
    func flush() {
      flushPara()
      flushList()
    }
    /// A later append can resume parsing from line `i` without re-reading what came before.
    func markCheckpoint() {
      if i < raw.count {
        checkpoint = Checkpoint(bytes: text.utf8.distance(from: text.startIndex, to: raw[i].startIndex), blocks: out.count)
      }
    }

    while i < lines.count {
      let line = lines[i]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      // fenced code (also tolerates an unterminated fence while streaming)
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        flush()
        let fence = String(trimmed.prefix(3))
        let lang = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
        var code: [String] = []
        i += 1
        while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
          code.append(lines[i])
          i += 1
        }
        let closed = i < lines.count
        i += 1
        let source = code.joined(separator: "\n")
        let highlighted = closed
          ? SyntaxHighlight.highlight(source, language: lang)
          : SyntaxHighlight.highlightStreaming(code, language: lang)
        out.append(.code(lang: lang, text: source, highlighted: highlighted))
        markCheckpoint()
        continue
      }
      if trimmed.isEmpty {
        flush()
        i += 1
        markCheckpoint()
        continue
      }
      // GFM table: header row with '|' followed by separator row like | --- | --- |
      if i + 1 < lines.count, trimmed.contains("|"), isTableSeparator(lines[i + 1]) {
        flush()
        let headers = splitTableRow(trimmed).map { inline($0) }
        i += 2
        var rows: [[AttributedString]] = []
        while i < lines.count {
          let rt = lines[i].trimmingCharacters(in: .whitespaces)
          guard !rt.isEmpty, rt.contains("|") else { break }
          var cells = splitTableRow(rt).map { inline($0) }
          while cells.count < headers.count { cells.append(AttributedString("")) }
          rows.append(Array(cells.prefix(headers.count)))
          i += 1
        }
        out.append(.table(headers: headers, rows: rows))
        continue
      }
      if let h = heading(trimmed) {
        flush()
        out.append(.heading(h.0, inline(h.1)))
        i += 1
        continue
      }
      if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" }),
        Set(trimmed).count == 1
      {
        flush()
        out.append(.rule)
        i += 1
        continue
      }
      if trimmed.hasPrefix(">") {
        flush()
        var q: [String] = []
        while i < lines.count {
          let t = lines[i].trimmingCharacters(in: .whitespaces)
          guard t.hasPrefix(">") else { break }
          var s = String(t.dropFirst())
          if s.hasPrefix(" ") { s.removeFirst() }
          q.append(s)
          i += 1
        }
        var nested = Checkpoint()
        let contents = q.joined(separator: "\n")
        // A line of thousands of ">" characters otherwise recurses through the parser
        // and SwiftUI layout once per character. Preserve the remaining text literally.
        let inner: [MDBlock] = quoteDepth < 24
          ? parse(contents, checkpoint: &nested, quoteDepth: quoteDepth + 1)
          : [.paragraph(AttributedString(contents))]
        out.append(.quote(inner))
        continue
      }
      if let item = listItem(line) {
        flushPara()
        list.append(item)
        i += 1
        continue
      }
      // continuation of a list item (indented text right after an item)
      if !list.isEmpty, line.hasPrefix(" ") || line.hasPrefix("\t") {
        var last = list.removeLast()
        last.text = last.text + AttributedString("\n") + inline(trimmed)
        list.append(last)
        i += 1
        continue
      }
      flushList()
      para.append(line)
      i += 1
    }
    flush()
    return out
  }

  private static func isTableSeparator(_ line: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard t.contains("-") && t.contains("|") else { return false }
    let cells = splitTableRow(t)
    guard !cells.isEmpty else { return false }
    return cells.allSatisfy { cell in
      let c = cell.trimmingCharacters(in: .whitespaces)
      return !c.isEmpty && c.allSatisfy { $0 == "-" || $0 == ":" } && c.contains("-")
    }
  }

  private static func splitTableRow(_ line: String) -> [String] {
    var s = line.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("|") { s.removeFirst() }
    if s.hasSuffix("|") { s.removeLast() }
    return s.split(separator: "|", omittingEmptySubsequences: false).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
  }

  private static func heading(_ t: String) -> (Int, String)? {
    var n = 0
    for c in t { if c == "#" { n += 1 } else { break } }
    guard n >= 1, n <= 6, t.count > n, t[t.index(t.startIndex, offsetBy: n)] == " " else {
      return nil
    }
    return (n, String(t.dropFirst(n + 1)).trimmingCharacters(in: .whitespaces))
  }

  private static func listItem(_ line: String) -> MDListItem? {
    var spaces = 0
    for c in line {
      if c == " " { spaces += 1 } else if c == "\t" { spaces += 4 } else { break }
    }
    let t = line.trimmingCharacters(in: .whitespaces)
    for b in ["- ", "* ", "+ "] where t.hasPrefix(b) {
      var body = String(t.dropFirst(2))
      var marker = "•"
      if body.hasPrefix("[ ] ") {
        marker = "☐"
        body = String(body.dropFirst(4))
      } else if body.lowercased().hasPrefix("[x] ") {
        marker = "☑"
        body = String(body.dropFirst(4))
      }
      return MDListItem(indent: spaces / 2, marker: marker, text: inline(body))
    }
    var digits = ""
    for c in t { if c.isNumber { digits.append(c) } else { break } }
    if !digits.isEmpty, digits.count < 10 {
      let rest = t.dropFirst(digits.count)
      if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
        return MDListItem(
          indent: spaces / 2, marker: digits + ".", text: inline(String(rest.dropFirst(2))))
      }
    }
    return nil
  }
}

// MARK: - View

struct MarkdownView: View, Equatable {
  let text: String
  var messageID: String?
  /// Render runs of prose in one selectable text view (`SelectableProse`) so a drag can
  /// select across paragraphs, headings and lists. Callers opt in where text is meant to
  /// be selected; everything else keeps plain SwiftUI `Text`.
  var selectableProse = false
  @State private var rendered: Rendered?
  @State private var requests: AsyncStream<String>.Continuation?

  /// Re-parse when the theme changes: blocks bake in theme colors.
  private struct RenderKey: Equatable {
    let messageID: String?
    let theme: String
  }

  /// Blocks with the text and theme they were parsed from. `MDBlock` isn't Equatable, so
  /// every assignment invalidates the view; knowing what is already shown lets the
  /// parse task skip assigning the same blocks again.
  private struct Rendered {
    let text: String
    let theme: String
    let blocks: [MDBlock]
  }

  init(text: String, messageID: String? = nil, selectableProse: Bool = false) {
    self.text = text
    self.messageID = messageID
    self.selectableProse = selectableProse
    // Seeded from the cache so a mounted message lays out once at its final height,
    // instead of laying out, then again when the parse task hands back the same blocks.
    _rendered = State(initialValue: MarkdownParser.cachedBlocks(text, messageID: messageID).map {
      Rendered(text: text, theme: Theme.palette.colorCacheKey, blocks: $0)
    })
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.messageID == rhs.messageID && lhs.text == rhs.text && lhs.selectableProse == rhs.selectableProse
  }

  @Environment(\.isLazyTranscriptHistory) private var synchronous

  /// Rows the parse can't wait for. Off the main thread a message appears a pass later and
  /// its row grows from nothing; inside a lazy stack that jump at the viewport edge is what
  /// keeps the stack re-laying itself out (see TranscriptLayout), so there a cache miss
  /// (memory pressure evicts parsed messages) parses right away unless the text is huge.
  private static let synchronousLimit = 24_000

  var body: some View {
    let blocks = rendered?.blocks ?? MarkdownParser.cachedBlocks(text, messageID: messageID)
      ?? (synchronous && text.utf8.count <= Self.synchronousLimit
        ? MarkdownParser.blocks(text, messageID: messageID) : [])
    VStack(alignment: .leading, spacing: 10) {
      if selectableProse {
        let segments = ProseSegment.split(blocks)
        ForEach(segments.indices, id: \.self) { i in
          switch segments[i] {
          case .prose(let run):
            SelectableProse(blocks: run, contentKey: ProseSegment.key(run), messageText: messageID == nil ? nil : text)
              .padding(.top, ProseSegment.leadingPadding(run))
          case .block(let block): MDBlockView(block: block)
          }
        }
      } else {
        ForEach(blocks.indices, id: \.self) { i in MDBlockView(block: blocks[i]) }
      }
    }
    .foregroundStyle(Theme.text)
    .frame(maxWidth: .infinity, alignment: .leading)
    .resolvingFileLinks(in: text)  // clickable file paths (Views/Viewer/FileLinks.swift)
    .task(id: RenderKey(messageID: messageID, theme: Theme.palette.colorCacheKey)) {
      let theme = Theme.palette.colorCacheKey
      let (stream, input) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
      requests = input
      input.yield(text)
      defer { input.finish() }
      for await source in stream {
        guard !Task.isCancelled else { break }
        // Already showing these blocks (seeded from the cache on mount).
        if let rendered, rendered.text == source, rendered.theme == theme { continue }
        let blocks: [MDBlock]
        if let cached = MarkdownParser.cachedBlocks(source, messageID: messageID) {
          blocks = cached
        } else {
          blocks = await Task.detached(priority: .userInitiated) { [messageID] in
            MarkdownParser.blocks(source, messageID: messageID)
          }.value
        }
        guard !Task.isCancelled else { break }
        rendered = Rendered(text: source, theme: theme, blocks: blocks)
      }
    }
    .onChange(of: text) { _, text in requests?.yield(text) }
  }
}

/// Base body size for the transcript (Settings → Chat font size).
private struct ChatFontSizeKey: EnvironmentKey {
  static let defaultValue: CGFloat = 13
}

private struct LazyTranscriptHistoryKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  /// Markdown and diffs in old history need a stable height on their first layout pass.
  var isLazyTranscriptHistory: Bool {
    get { self[LazyTranscriptHistoryKey.self] }
    set { self[LazyTranscriptHistoryKey.self] = newValue }
  }

  var chatFontSize: CGFloat {
    get { self[ChatFontSizeKey.self] }
    set { self[ChatFontSizeKey.self] = newValue }
  }
}

private struct MDBlockView: View {
  let block: MDBlock
  @Environment(\.chatFontSize) private var base
  @Environment(\.fileLinkMap) private var fileMap

  var body: some View {
    switch block {
    case .paragraph(let a):
      Text(FileLinkRewriter.apply(a, map: fileMap)).lineSpacing(3.5).fixedSize(horizontal: false, vertical: true)
    case .heading(let level, let a):
      Text(FileLinkRewriter.apply(a, map: fileMap)).font(headingFont(level)).fontWeight(.semibold)
        .foregroundStyle(Theme.text)
        .padding(.top, level <= 2 ? 8 : 3)
        .fixedSize(horizontal: false, vertical: true)
    case .code(let lang, let code, let highlighted):
      CodeBlockView(lang: lang, code: code, highlighted: highlighted)
    case .list(let items):
      VStack(alignment: .leading, spacing: 5) {
        ForEach(Array(items.enumerated()), id: \.offset) { _, it in
          HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(it.marker)
              .foregroundStyle(it.marker == "☑" ? Theme.green : Theme.textMuted)
              .frame(minWidth: 16, alignment: .trailing)
            Text(FileLinkRewriter.apply(it.text, map: fileMap)).lineSpacing(2.5).fixedSize(horizontal: false, vertical: true)
          }
          .padding(.leading, CGFloat(it.indent) * 16)
        }
      }
    case .quote(let inner):
      HStack(spacing: 10) {
        RoundedRectangle(cornerRadius: Theme.corner(1.5)).fill(Theme.borderStrong).frame(width: 3)
        VStack(alignment: .leading, spacing: 8) {
          ForEach(Array(inner.enumerated()), id: \.offset) { _, b in MDBlockView(block: b) }
        }
        .foregroundStyle(Theme.textDim)
      }
      .padding(.vertical, 2)
      .fixedSize(horizontal: false, vertical: true)
    case .table(let headers, let rows):
      MDTableView(headers: headers, rows: rows)
    case .rule:
      Hairline().padding(.vertical, 6)
    }
  }

  private func headingFont(_ l: Int) -> Font {
    switch l {
    case 1: .system(size: (base * 1.38).rounded())
    case 2: .system(size: (base * 1.18).rounded())
    case 3: .system(size: base * 1.06)
    default: .system(size: base)
    }
  }
}

private struct MDTableView: View {
  let headers: [AttributedString]
  let rows: [[AttributedString]]
  @Environment(\.chatFontSize) private var base
  @Environment(\.fileLinkMap) private var fileMap

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
        GridRow {
          ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
            Text(h)
              .font(.system(size: base * 0.92, weight: .semibold))
              .foregroundStyle(Theme.text)
              .padding(.horizontal, 10).padding(.vertical, 7)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .background(Theme.panel)

        ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
          Hairline()
            .gridCellUnsizedAxes(.horizontal)
          GridRow {
            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
              Text(FileLinkRewriter.apply(cell, map: fileMap))
                .font(.system(size: base * 0.92))
                .foregroundStyle(Theme.textDim)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .background(rIdx.isMultiple(of: 2) ? Theme.bg.opacity(0.4) : Theme.sidebar.opacity(0.6))
        }
      }
    }
    .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
  }
}

struct CodeBlockView: View {
  let lang: String
  let code: String
  let highlighted: AttributedString
  @State private var copied = false
  @Environment(\.chatFontSize) private var base

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(lang.isEmpty ? "code" : lang.lowercased())
          .font(Theme.mono(10.5, .medium))
          .foregroundStyle(Theme.textMuted)
        Spacer()
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(code, forType: .string)
          copied = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
              .font(.system(size: 10))
            Text(copied ? "Copied" : "Copy")
              .font(Theme.ui(11))
          }
          .foregroundStyle(copied ? Theme.green : Theme.textMuted)
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 12).padding(.vertical, 6)
      .background(Theme.panel)

      Hairline()

      ScrollView(.horizontal, showsIndicators: false) {
        Text(code.isEmpty ? AttributedString(" ") : highlighted)
          .font(Theme.mono(base * 0.9))
          .lineSpacing(3)
          .textSelection(.enabled)
          .padding(12)
          .fixedSize(horizontal: true, vertical: true)
      }
    }
    .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
    .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(Theme.border, lineWidth: 1))
    .clipShape(RoundedRectangle(cornerRadius: Theme.corner(7)))
  }
}
