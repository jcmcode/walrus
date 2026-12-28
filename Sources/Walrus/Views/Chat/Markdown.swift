import AppKit
import SwiftUI
import WalrusCore

// MARK: - Parser

enum MDBlock: Hashable {
  case paragraph(AttributedString)
  case heading(Int, AttributedString)
  case code(lang: String, text: String, highlighted: AttributedString)
  case list([MDListItem])
  case quote([MDBlock])
  case table(headers: [AttributedString], rows: [[AttributedString]])
  case rule

  /// For body text of `base`, shared by both renderers.
  static func headingSize(_ level: Int, base: CGFloat) -> CGFloat {
    switch level {
    case 1: (base * 1.38).rounded()
    case 2: (base * 1.18).rounded()
    case 3: base * 1.06
    default: base
    }
  }
}

struct MDListItem: Hashable {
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

  /// Parsed blocks carry theme colors, so each theme gets its own cache entries.
  private static var themeKey: String { Theme.palette.colorCacheKey }

  /// As memory pressure does. Used by the layout soak.
  static func purgeCache() { cache.removeAllObjects() }

  /// Lets a remounted lazy row lay out its finished message immediately.
  static func cachedBlocks(_ text: String, messageID: String?, joinsLines: Bool = false) -> [MDBlock]? {
    guard let messageID,
      let document = cache.object(forKey: key(joinsLines: joinsLines, "message/\(messageID)")),
      document.text == text else { return nil }
    return document.blocks
  }

  private static func key(joinsLines: Bool, _ source: String) -> NSString {
    "\(themeKey)/\(joinsLines ? "joined/" : "")\(source)" as NSString
  }

  /// Off the main thread, so switching to a thread renders cached markdown on the first frame. The
  /// default `tail` covers the last page and two nearby ones that can mount in the viewport.
  static func prewarm(_ items: [ChatItem], tail: Int = 3 * TranscriptLayout.pageSize) {
    for item in items.suffix(tail).reversed() where item.kind == .assistant && !item.text.isEmpty {
      if Task.isCancelled { return }
      _ = blocks(item.text, messageID: item.id)
    }
  }

  /// One version per message, including the highlighted code. On append, restarts after the last
  /// completed blank line or closing fence outside a code block.
  static func blocks(_ text: String, messageID: String?, joinsLines: Bool = false) -> [MDBlock] {
    let key = key(joinsLines: joinsLines, messageID.map { "message/\($0)" } ?? "text/\(text.hashValue)")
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
    blocks += parse(source, checkpoint: &tail, joinsLines: joinsLines, isStart: prefix.bytes == 0)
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
    linkBareURLs(&a)
    return a
  }

  private static let urlDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

  /// A written-out `http://…` is a link too, as agents rarely bracket one. Code spans and existing
  /// links are left as they are; anything without a scheme stays text.
  private static func linkBareURLs(_ a: inout AttributedString) {
    let plain = String(a.characters)
    guard plain.contains("://"), let urlDetector else { return }
    for match in urlDetector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
      guard let url = match.url, let found = Range(match.range, in: plain),
        plain[found].lowercased().hasPrefix("http://") || plain[found].lowercased().hasPrefix("https://"),
        let range = Range<AttributedString.Index>(match.range, in: a),
        !a[range].runs.contains(where: { $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true })
      else { continue }
      a[range].link = url
      a[range].foregroundColor = Theme.blue
    }
  }

  private static func parse(
    _ text: String, checkpoint: inout Checkpoint, joinsLines: Bool, isStart: Bool = false, quoteDepth: Int = 0
  ) -> [MDBlock] {
    let raw = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
    let lines = raw.enumerated().map { i, bytes in
      String(decoding: i + 1 < raw.count && bytes.last == 13 ? bytes.dropLast() : bytes[...], as: UTF8.self)
    }
    var out: [MDBlock] = []
    var para: [String] = []
    var list: [MDListItem] = []
    var itemLines: [String] = []  // the last list item's source, when joining
    var i = 0
    // A file's front matter is a list of settings, not a paragraph to join.
    var frontMatterEnd = 0
    if joinsLines, isStart, lines.count > 2, lines[0] == "---", lines[1].contains(":"),
      let end = lines.dropFirst().prefix(while: { !$0.isEmpty }).firstIndex(of: "---")
    {
      frontMatterEnd = end
    }
    var openHTML: String?  // what closes the HTML comment or <pre> the parser is inside

    func flushPara() {
      if !para.isEmpty {
        var joins = joinsLines && i > frontMatterEnd
        if joinsLines {
          // Blank lines split a comment into several paragraphs, none of which may join.
          if openHTML != nil { joins = false }
          openHTML = MarkdownLines.openHTML(openHTML, after: para)
        }
        out.append(.paragraph(inline(joins ? MarkdownLines.joined(para) : para.joined(separator: "\n"))))
        para = []
      }
    }
    /// Parsed as one, so bold or a link may wrap too. Once per item, however many lines it has.
    func closeItem() {
      if itemLines.count > 1, !list.isEmpty {
        list[list.count - 1].text = inline(MarkdownLines.joined(itemLines))
      }
      itemLines = []
    }
    func flushList() {
      closeItem()
      if !list.isEmpty {
        out.append(.list(list))
        list = []
      }
    }
    func flush() {
      flushPara()
      flushList()
    }
    /// A later append can resume parsing from line `i`.
    func markCheckpoint() {
      if i < raw.count {
        checkpoint = Checkpoint(bytes: text.utf8.distance(from: text.startIndex, to: raw[i].startIndex), blocks: out.count)
      }
    }

    while i < lines.count {
      let line = lines[i]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      // fenced code (also tolerates an unterminated fence while streaming)
      if let fence = MarkdownFence(opening: trimmed) {
        flush()
        let lang = fence.info
        var code: [String] = []
        i += 1
        while i < lines.count, !fence.isClosed(by: lines[i]) {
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
      // GFM table: a header row followed by a separator row like | --- | --- |
      if i + 1 < lines.count, trimmed.contains("|"), isTableSeparator(lines[i + 1]) {
        flush()
        let headers = MarkdownTable.cells(trimmed).map(inline)
        i += 2
        var rows: [[AttributedString]] = []
        while i < lines.count {
          let rt = lines[i].trimmingCharacters(in: .whitespaces)
          guard rt.contains("|") else { break }
          var cells = MarkdownTable.cells(rt, columns: headers.count).map(inline)
          while cells.count < headers.count { cells.append(AttributedString("")) }
          rows.append(cells)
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
      if let first = trimmed.first, first == "-" || first == "*" || first == "_",
        trimmed.prefix(3).count == 3, trimmed.allSatisfy({ $0 == first })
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
        // A line of thousands of ">" characters would recurse through the parser and SwiftUI layout
        // once per character. The remaining text is kept literally.
        let inner: [MDBlock] = quoteDepth < 24
          ? parse(contents, checkpoint: &nested, joinsLines: joinsLines, quoteDepth: quoteDepth + 1)
          : [.paragraph(AttributedString(contents))]
        out.append(.quote(inner))
        continue
      }
      if let (item, body) = listItem(line, trimmed: trimmed) {
        flushPara()
        closeItem()
        list.append(item)
        if joinsLines { itemLines = [body] }
        i += 1
        continue
      }
      // Continuation of a list item: indented text right after it.
      if !list.isEmpty, line.hasPrefix(" ") || line.hasPrefix("\t") {
        if joinsLines {
          itemLines.append(line)  // `line` keeps a hard break's spaces
        } else {
          list[list.count - 1].text += AttributedString("\n") + inline(trimmed)
        }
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
    guard line.contains("|") else { return false }
    let cells = MarkdownTable.cells(line)
    return !cells.isEmpty && cells.allSatisfy { cell in
      cell.contains("-") && cell.allSatisfy { $0 == "-" || $0 == ":" }
    }
  }

  private static func heading(_ t: String) -> (Int, String)? {
    let n = t.prefix(7).prefix(while: { $0 == "#" }).count
    guard (1...6).contains(n), t.dropFirst(n).first == " " else { return nil }
    return (n, String(t.dropFirst(n + 1)).trimmingCharacters(in: .whitespaces))
  }

  /// The item and its source text. `t` has lost the line's trailing spaces, which mark a hard break,
  /// so the source comes from `line`.
  private static func listItem(_ line: String, trimmed t: String) -> (MDListItem, String)? {
    let trailing = String(line.reversed().prefix { $0 == " " })
    func item(_ indent: Int, _ marker: String, _ body: String) -> (MDListItem, String) {
      (MDListItem(indent: indent, marker: marker, text: inline(body)), body + trailing)
    }
    var spaces = 0
    for c in line {
      if c == " " { spaces += 1 } else if c == "\t" { spaces += 4 } else { break }
    }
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
      return item(spaces / 2, marker, body)
    }
    let digits = t.prefix(10).prefix(while: \.isNumber)
    if !digits.isEmpty, digits.count < 10 {
      let rest = t.dropFirst(digits.count)
      if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
        return item(spaces / 2, String(digits) + ".", String(rest.dropFirst(2)))
      }
    }
    return nil
  }
}

// MARK: - View

struct MarkdownView: View, Equatable {
  let text: String
  var messageID: String?
  /// One selectable view per run of prose, so a drag can select across blocks.
  var selectableProse = false
  /// Reads as a Markdown file: lines that only wrap are joined. Chat keeps its breaks.
  var joinsLines = false
  @State private var rendered: Rendered?
  @State private var requests: AsyncStream<String>.Continuation?

  /// Blocks bake in theme colors: re-parse when the theme changes.
  private struct RenderKey: Equatable {
    let messageID: String?
    let theme: String
    /// Saving a previewed file under another extension changes it in place.
    let joinsLines: Bool
  }

  /// The source and theme let the parse task skip a redundant view update.
  private struct Rendered {
    let text: String
    let theme: String
    let joinsLines: Bool
    let blocks: [MDBlock]
  }

  init(text: String, messageID: String? = nil, selectableProse: Bool = false, joinsLines: Bool = false) {
    self.text = text
    self.messageID = messageID
    self.selectableProse = selectableProse
    self.joinsLines = joinsLines
    // Seeded from the cache so a mounted message lays out once, at its final height.
    _rendered = State(initialValue: MarkdownParser.cachedBlocks(text, messageID: messageID, joinsLines: joinsLines).map {
      Rendered(text: text, theme: Theme.palette.colorCacheKey, joinsLines: joinsLines, blocks: $0)
    })
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.messageID == rhs.messageID && lhs.text == rhs.text && lhs.selectableProse == rhs.selectableProse
      && lhs.joinsLines == rhs.joinsLines
  }

  @Environment(\.isLazyTranscriptHistory) private var synchronous

  /// Rows the parse can't wait for. In a lazy stack a row that grows from nothing a pass later
  /// keeps the stack re-laying itself out (see TranscriptLayout), so there a cache miss (memory
  /// pressure evicts parsed messages) parses right away unless the text is huge.
  private static let synchronousLimit = 24_000

  var body: some View {
    let blocks = rendered?.blocks ?? MarkdownParser.cachedBlocks(text, messageID: messageID, joinsLines: joinsLines)
      ?? (synchronous && text.utf8.count <= Self.synchronousLimit
        ? MarkdownParser.blocks(text, messageID: messageID, joinsLines: joinsLines) : [])
    VStack(alignment: .leading, spacing: 10) {
      if selectableProse {
        let segments = ProseSegment.split(blocks)
        ForEach(segments.indices, id: \.self) { i in
          switch segments[i] {
          case .prose(let run):
            SelectableProse(blocks: run, messageText: messageID == nil ? nil : text)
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
    .task(id: RenderKey(messageID: messageID, theme: Theme.palette.colorCacheKey, joinsLines: joinsLines)) {
      let theme = Theme.palette.colorCacheKey
      let (stream, input) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
      requests = input
      input.yield(text)
      defer { input.finish() }
      for await source in stream {
        guard !Task.isCancelled else { break }
        // Already showing these blocks (seeded from the cache on mount).
        if let rendered, rendered.text == source, rendered.theme == theme, rendered.joinsLines == joinsLines { continue }
        let blocks: [MDBlock]
        if let cached = MarkdownParser.cachedBlocks(source, messageID: messageID, joinsLines: joinsLines) {
          blocks = cached
        } else {
          blocks = await Task.detached(priority: .userInitiated) { [messageID, joinsLines] in
            MarkdownParser.blocks(source, messageID: messageID, joinsLines: joinsLines)
          }.value
        }
        guard !Task.isCancelled else { break }
        rendered = Rendered(text: source, theme: theme, joinsLines: joinsLines, blocks: blocks)
      }
    }
    .onChange(of: text) { _, text in requests?.yield(text) }
  }
}

/// Settings › Chat font size.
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
      Text(FileLinkRewriter.apply(a, map: fileMap))
        .font(.system(size: MDBlock.headingSize(level, base: base))).fontWeight(.semibold)
        .foregroundStyle(Theme.text)
        .padding(.top, level <= 2 ? 8 : 3)
        .fixedSize(horizontal: false, vertical: true)
    case .code(let lang, let code, let highlighted):
      CodeBlockView(lang: lang, code: code, highlighted: highlighted)
    case .list(let items):
      VStack(alignment: .leading, spacing: 5) {
        ForEach(items.indices, id: \.self) { index in
          let it = items[index]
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
          ForEach(inner.indices, id: \.self) { i in MDBlockView(block: inner[i]) }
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
          ForEach(headers.indices, id: \.self) { i in
            Text(headers[i])
              .font(.system(size: base * 0.92, weight: .semibold))
              .foregroundStyle(Theme.text)
              .padding(.horizontal, 10).padding(.vertical, 7)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .background(Theme.panel)

        ForEach(rows.indices, id: \.self) { rIdx in
          let row = rows[rIdx]
          Hairline()
            .gridCellUnsizedAxes(.horizontal)
          GridRow {
            ForEach(row.indices, id: \.self) { i in
              Text(FileLinkRewriter.apply(row[i], map: fileMap))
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
    .outlined(Theme.sidebar, radius: Theme.radius)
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
        MessageCopyButton(text: code, iconSize: 10, copied: $copied)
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
    .outlined(Theme.sidebar, radius: Theme.corner(7))
    .clipShape(RoundedRectangle(cornerRadius: Theme.corner(7)))
  }
}
