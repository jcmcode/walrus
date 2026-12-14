import SwiftUI
import WalrusCore

struct EditDiffLine: Identifiable, Sendable {
  enum Kind: Sendable { case context, add, del, gap }
  let id: Int
  let kind: Kind
  let oldNo: Int?
  let newNo: Int?
  let text: String
}

enum LineDiff {
  struct Source: Equatable, Sendable {
    let old: String?
    let new: String

    /// Bound both the string work and the LCS matrix for a cold, visible history row.
    var isCompact: Bool {
      [old ?? "", new].allSatisfy { text in
        text.utf8.count <= 4096
          && text.utf8.split(separator: 10, maxSplits: 64, omittingEmptySubsequences: false).count <= 64
      }
    }
  }

  struct Result: Sendable {
    let source: Source
    var lines: [EditDiffLine] = []
    var adds = 0
    var dels = 0
  }

  /// Unified-style diff with `context` lines around changes.
  @concurrent static func compute(_ source: Source, context: Int = 3) async throws -> Result {
    try render(source, context: context)
  }

  static func render(_ source: Source, context: Int = 3) throws -> Result {
    try Task.checkCancellation()
    let a = source.old.map { $0.isEmpty ? [] : $0.components(separatedBy: "\n") } ?? []
    let b = source.new.isEmpty ? [] : source.new.components(separatedBy: "\n")
    // trim common prefix/suffix
    var p = 0
    while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
    var s = 0
    while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
    let ma = Array(a[p..<(a.count - s)])
    let mb = Array(b[p..<(b.count - s)])

    var ops: [(EditDiffLine.Kind, String)] = a[..<p].map { (.context, $0) }
    ops += try middle(ma, mb)
    try Task.checkCancellation()
    ops += a[(a.count - s)...].map { (.context, $0) }

    var keep = [Bool](repeating: false, count: ops.count)
    for (i, op) in ops.enumerated() where op.0 != .context {
      for j in max(0, i - context)...min(ops.count - 1, i + context) { keep[j] = true }
    }
    var result = Result(source: source)
    var oldNo = 1
    var newNo = 1
    var skipping = false
    for (i, op) in ops.enumerated() {
      if keep[i] {
        skipping = false
        result.lines.append(EditDiffLine(id: result.lines.count, kind: op.0,
          oldNo: op.0 == .add ? nil : oldNo, newNo: op.0 == .del ? nil : newNo, text: op.1))
      } else if !skipping {
        skipping = true
        result.lines.append(EditDiffLine(id: result.lines.count, kind: .gap, oldNo: nil, newNo: nil, text: ""))
      }
      if op.0 == .add { result.adds += 1 } else { oldNo += 1 }
      if op.0 == .del { result.dels += 1 } else { newNo += 1 }
    }
    return result
  }

  private static func middle(_ a: [String], _ b: [String]) throws -> [(EditDiffLine.Kind, String)] {
    if a.isEmpty { return b.map { (.add, $0) } }
    if b.isEmpty { return a.map { (.del, $0) } }
    if a.count > 4_000_000 / b.count { return a.map { (.del, $0) } + b.map { (.add, $0) } }
    let n = a.count
    let m = b.count
    let width = m + 1
    var t = [Int32](repeating: 0, count: (n + 1) * width)
    for i in stride(from: n - 1, through: 0, by: -1) {
      try Task.checkCancellation()
      let offset = i * width
      for j in stride(from: m - 1, through: 0, by: -1) {
        let k = offset + j
        t[k] = a[i] == b[j] ? t[k + width + 1] + 1 : max(t[k + width], t[k + 1])
      }
    }
    var out: [(EditDiffLine.Kind, String)] = []
    var i = 0
    var j = 0
    while i < n, j < m {
      if a[i] == b[j] {
        out.append((.context, a[i]))
        i += 1
        j += 1
      } else if t[(i + 1) * width + j] >= t[i * width + j + 1] {
        out.append((.del, a[i]))
        i += 1
      } else {
        out.append((.add, b[j]))
        j += 1
      }
    }
    while i < n {
      out.append((.del, a[i]))
      i += 1
    }
    while j < m {
      out.append((.add, b[j]))
      j += 1
    }
    return out
  }
}

struct DiffView: View {
  @Environment(\.isLazyTranscriptHistory) private var history
  let cacheKey: String
  let path: String
  let oldText: String?
  let newText: String
  var cwd: String? = nil
  var maxHeight: CGFloat = 320
  var onOpenFile: ((String) -> Void)? = nil
  @State private var result: LineDiff.Result?

  private final class Cached {
    let result: LineDiff.Result
    init(_ result: LineDiff.Result) { self.result = result }
  }

  /// Remounting a history row should restore its final height on the first pass. Tool ids
  /// can repeat across threads or edits, so verify the source before reusing a result.
  private static let cache: NSCache<NSString, Cached> = {
    let cache = NSCache<NSString, Cached>()
    cache.countLimit = 120
    cache.totalCostLimit = 12 * 1024 * 1024
    return cache
  }()

  static func purgeCache() {
    cache.removeAllObjects()
    blockTextCache.removeAllObjects()
  }
  static func isCached(_ key: String) -> Bool { cache.object(forKey: key as NSString) != nil }

  private func store(_ diff: LineDiff.Result) {
    let cost = (diff.source.old?.utf8.count ?? 0) + diff.source.new.utf8.count
      + diff.lines.count * MemoryLayout<EditDiffLine>.stride
    Self.cache.setObject(Cached(diff), forKey: cacheKey as NSString, cost: cost)
  }

  private func availableDiff(_ source: LineDiff.Source, compactHistory: Bool) -> LineDiff.Result? {
    if let result, result.source == source { return result }
    if let hit = Self.cache.object(forKey: cacheKey as NSString)?.result, hit.source == source { return hit }
    guard compactHistory, let compact = try? LineDiff.render(source) else { return nil }
    store(compact)
    return compact
  }

  var body: some View {
    let source = LineDiff.Source(old: oldText, new: newText)
    let compactHistory = history && source.isCompact
    let diff = availableDiff(source, compactHistory: compactHistory)
    let lines = diff?.lines ?? []
    VStack(alignment: .leading, spacing: 0) {
      DiffHeader(path: path, cwd: cwd, adds: diff?.adds ?? 0, dels: diff?.dels ?? 0, onOpenFile: onOpenFile)

      Hairline()

      let rowCount = lines.count
      // Large history diffs reserve their scroll viewport on the very first pass, even
      // after cache eviction. Finishing a background diff cannot move the lazy boundary.
      let contentHeight = (history && !compactHistory) || rowCount >= 18
        ? maxHeight : max(CGFloat(rowCount) * 19 + 8, 28)
      GeometryReader { geo in
        ScrollView([.horizontal, .vertical]) {
          if rowCount <= Self.blockLimit {
            block(diff, lines, minWidth: geo.size.width)
              .frame(minWidth: geo.size.width, minHeight: contentHeight, alignment: .topLeading)
          } else {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(lines) { l in
                row(l, minWidth: geo.size.width)
              }
            }
            .frame(minWidth: geo.size.width, minHeight: contentHeight, alignment: .topLeading)
            .textSelection(.enabled)
          }
        }
      }
      .frame(height: contentHeight)
      .overlay { if diff == nil { ProgressView().controlSize(.small) } }
      .background(Theme.bg)
    }
    .outlined(Theme.sidebar, radius: Theme.corner(7))
    .clipShape(RoundedRectangle(cornerRadius: Theme.corner(7)))
    .task(id: diff == nil ? source : nil) {
      guard diff == nil else { return }
      guard let computed = try? await LineDiff.compute(source), !Task.isCancelled else { return }
      store(computed)
      result = computed
    }
  }

  /// The file name and counts. Its own view so hovering the name redraws only this bar,
  /// not the diff below, whose text `block` builds afresh on every pass.
  private struct DiffHeader: View {
    let path: String
    let cwd: String?
    let adds: Int
    let dels: Int
    let onOpenFile: ((String) -> Void)?
    @State private var pathHover = false

    var body: some View {
      HStack(spacing: 7) {
        Image(systemName: FileIcon.symbol(for: path))
          .font(.system(size: 10.5))
          .foregroundStyle(FileIcon.color(for: path))
        if let onOpenFile {
          Button {
            FileActions.open(FileReference.resolve(path, cwd: cwd ?? "/")?.absolutePath ?? path, viewer: { _ in onOpenFile(path) })
          } label: {
            Text(path).lineLimit(1).truncationMode(.head)
              .foregroundStyle(Theme.text)
              .fileHoverStyle($pathHover)
          }
          .buttonStyle(.plain)
          .fileContextMenu(path: path, cwd: cwd)
          .help("Open \(path) in the viewer (⌘-click: default app)")
        } else {
          Text(path).lineLimit(1).truncationMode(.head)
            .foregroundStyle(Theme.text)
        }
        Spacer()
        HStack(spacing: 5) {
          if adds > 0 { Text("+\(adds)").foregroundStyle(Theme.green) }
          if dels > 0 { Text("−\(dels)").foregroundStyle(Theme.red) }
        }
      }
      .font(Theme.mono(11))
      .padding(.horizontal, 10).padding(.vertical, 6)
      .background(Theme.panel)
    }
  }

  /// Diffs up to this many lines render as one block (see `block`); longer ones keep a
  /// lazy stack of per-line rows so a huge Write doesn't lay out every line at once.
  static let blockLimit = 200

  /// Extra space between lines, matching the per-line rows' 1.5pt top and bottom padding.
  private static let lineGap: CGFloat = 3

  /// The whole diff as two multi-line `Text`s (gutter and code) over a canvas of line
  /// backgrounds. Edit cards are the costliest rows to mount when switching threads: as
  /// one selectable `Text` per line, a 20-line edit built about 200 views and ~20
  /// separate text selections. The code is now one selection, so several lines can be
  /// copied at once, and still without the line numbers.
  private func block(_ diff: LineDiff.Result?, _ lines: [EditDiffLine], minWidth: CGFloat) -> some View {
    let text = blockText(diff, lines)
    let gutter = text.gutter
    let code = text.code
    let kinds = lines.map(\.kind)
    return HStack(alignment: .top, spacing: 0) {
      Text(gutter)
      Text(code)
        .textSelection(.enabled)
        .fixedSize()
        .padding(.trailing, 12)
      Spacer(minLength: 0)
    }
    .font(Theme.mono(11.5))
    .lineSpacing(Self.lineGap)
    .padding(.vertical, Self.lineGap / 2)
    .frame(minWidth: minWidth, alignment: .leading)
    .background {
      // Sized from the laid-out text, so stripes stay on their lines with any font.
      Canvas { ctx, size in
        guard !kinds.isEmpty else { return }
        let h = size.height / CGFloat(kinds.count)
        for (i, k) in kinds.enumerated() {
          let fill: Color? = switch k {
          case .add: Theme.diffAddBg
          case .del: Theme.diffDelBg
          case .gap: Theme.sidebar
          case .context: nil
          }
          if let fill { ctx.fill(Path(CGRect(x: 0, y: CGFloat(i) * h, width: size.width, height: h)), with: .color(fill)) }
        }
      }
    }
  }

  /// The two attributed strings of `block`. Building them walks every line, so they are kept
  /// beside the diff result and rebuilt only for another source or another theme (their
  /// colors are resolved when built).
  private final class BlockText {
    let source: LineDiff.Source?
    let themeKey: Int
    let gutter: AttributedString
    let code: AttributedString
    init(source: LineDiff.Source?, themeKey: Int, gutter: AttributedString, code: AttributedString) {
      self.source = source
      self.themeKey = themeKey
      self.gutter = gutter
      self.code = code
    }
  }

  private static let blockTextCache: NSCache<NSString, BlockText> = {
    let cache = NSCache<NSString, BlockText>()
    cache.countLimit = 120
    return cache
  }()

  private func blockText(_ diff: LineDiff.Result?, _ lines: [EditDiffLine]) -> BlockText {
    var hasher = Hasher()
    hasher.combine(Theme.palette.colorCacheKey)
    let themeKey = hasher.finalize()
    if let source = diff?.source,
      let hit = Self.blockTextCache.object(forKey: cacheKey as NSString),
      hit.source == source, hit.themeKey == themeKey
    {
      return hit
    }
    let digits = max(3, String(lines.compactMap { max($0.oldNo ?? 0, $0.newNo ?? 0) }.max() ?? 0).count)
    var gutter = AttributedString()
    var code = AttributedString()
    for (i, l) in lines.enumerated() {
      let end = i == lines.count - 1 ? "" : "\n"
      var numbers = AttributedString(
        l.kind == .gap
          ? String(repeating: " ", count: 2 * (digits + 1))
          : Self.number(l.oldNo, digits: digits) + Self.number(l.newNo, digits: digits))
      numbers.foregroundColor = Theme.textFaint
      var sign = AttributedString((l.kind == .add ? " + " : l.kind == .del ? " − " : "   ") + end)
      sign.foregroundColor = l.kind == .add ? Theme.green : l.kind == .del ? Theme.red : .clear
      gutter += numbers + sign
      var text = AttributedString((l.kind == .gap ? "⋯" : Self.singleLine(l.text)) + end)
      text.foregroundColor = l.kind == .gap ? Theme.textFaint : l.kind == .del ? Theme.textDim : Theme.text
      code += text
    }
    let built = BlockText(source: diff?.source, themeKey: themeKey, gutter: gutter, code: code)
    if diff != nil { Self.blockTextCache.setObject(built, forKey: cacheKey as NSString) }
    return built
  }

  /// Characters text layout treats as line breaks even inside one diff line.
  private static let lineBreaks: Set<Unicode.Scalar> = ["\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"]

  /// One diff line as exactly one visual line. `block` lays every line out in one `Text`
  /// and sizes the gutter and stripes as `height / lineCount`, so a CR (from a CRLF file
  /// or a bare one) or a Unicode separator would otherwise push every later line out of
  /// step with its numbers and background. A trailing CR is dropped; others show as a symbol.
  static func singleLine(_ text: String) -> String {
    var scalars = Substring(text).unicodeScalars
    if scalars.last == "\r" { scalars.removeLast() }
    guard scalars.contains(where: lineBreaks.contains) else {
      return scalars.count == text.unicodeScalars.count ? text : String(scalars)
    }
    var out = String.UnicodeScalarView()
    for u in scalars {
      if lineBreaks.contains(u) {
        out.append(u == "\r" ? "\u{240D}" : "\u{2424}")
      } else {
        out.append(u)
      }
    }
    return String(out)
  }

  @ViewBuilder
  private func row(_ l: EditDiffLine, minWidth: CGFloat) -> some View {
    if l.kind == .gap {
      Text("⋯").font(Theme.mono(10.5)).foregroundStyle(Theme.textFaint)
        .padding(.leading, 78).padding(.vertical, 1)
        .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
        .background(Theme.sidebar)
    } else {
      HStack(spacing: 0) {
        gutter(l)
        Text(l.text.isEmpty ? " " : Self.singleLine(l.text))
          .foregroundStyle(l.kind == .del ? Theme.textDim : Theme.text)
          .fixedSize()
          .padding(.trailing, 12)
        Spacer(minLength: 0)
      }
      .font(Theme.mono(11.5))
      .padding(.vertical, 1.5)
      .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
      .background(bg(l.kind))
    }
  }

  /// Both line numbers and the +/− sign as one monospaced `Text`. Edit cards are the
  /// costliest rows to mount when switching threads, and three separately framed
  /// columns per line tripled the views each card built.
  private func gutter(_ l: EditDiffLine) -> Text {
    var numbers = AttributedString(Self.number(l.oldNo, digits: 5) + Self.number(l.newNo, digits: 5))
    numbers.foregroundColor = Theme.textFaint
    var sign = AttributedString(l.kind == .add ? " + " : l.kind == .del ? " − " : "   ")
    sign.foregroundColor = l.kind == .add ? Theme.green : l.kind == .del ? Theme.red : .clear
    return Text(numbers + sign)
  }

  /// A line number right-aligned in `digits` columns (blank for none), with a trailing space.
  private static func number(_ n: Int?, digits: Int) -> String {
    let s = n.map(String.init) ?? ""
    return String(repeating: " ", count: max(0, digits - s.count)) + s + " "
  }

  private func bg(_ k: EditDiffLine.Kind) -> Color {
    switch k {
    case .add: Theme.diffAddBg
    case .del: Theme.diffDelBg
    default: .clear
    }
  }
}
