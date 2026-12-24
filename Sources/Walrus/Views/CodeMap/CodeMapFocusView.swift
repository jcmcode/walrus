import SwiftUI
import WalrusCore

/// One function or type: its code in the middle, where it is used from on the left, what it
/// rests on to the right. Every name leads to the same screen for that one, in the code too, so
/// a call can be followed as far as it goes.
struct CodeMapFocusView: View {
  let model: CodeMapModel
  let map: CodeMap
  let symbol: Int
  let focus: CodeMapFocus
  let open: (String, Int) -> Void

  /// The code with its links, worked out once: finding them is too much for every layout.
  @State private var linked = AttributedString()

  private static let scheme = "walrus-map"

  private var it: CodeMap.Symbol { map.symbols[symbol] }
  private var path: String { map.files[it.file].path }

  var body: some View {
    GeometryReader { proxy in
      let side = min(300, max(180, proxy.size.width * 0.26))
      HStack(spacing: 0) {
        column(focus.before, empty: it.kind == .type || it.kind == .extension ? "Nothing found that makes, returns or adopts it" : "Nothing found that uses it").frame(width: side)
        Hairline(vertical: true)
        middle
        Hairline(vertical: true)
        column(focus.after, empty: "It uses nothing else in this project").frame(width: side)
      }
    }
    .onAppear(perform: link)
    .onChange(of: model.revision) { link() }
    .onChange(of: Theme.isLight) { link() }
  }

  // MARK: Sides

  private func column(_ groups: [CodeMapFocus.Group], empty: String) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        if groups.isEmpty { Text(empty).font(Theme.ui(12)).foregroundStyle(Theme.textMuted) }
        ForEach(groups) { group in CodeMapGroup(model: model, map: map, group: group, home: it.file) }
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  // MARK: Middle

  private var middle: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        CodeMapIcon(kind: it.kind)
        VStack(alignment: .leading, spacing: 2) {
          Text(it.kind == .file ? "Top-level code" : map.title(symbol)).font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
          Text("\(it.word) in \(map.files[it.file].name), line \(it.line)").font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        Spacer(minLength: 8)
        GitScreenButton(title: "Open in Editor") { open(path, it.line) }
      }
      .padding(.horizontal, 16).padding(.vertical, 12)
      Hairline()
      ScrollView(.vertical) {
        VStack(alignment: .leading, spacing: 0) {
          if !focus.members.isEmpty { members }
          code
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(maxWidth: .infinity)
  }

  private var members: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(focus.members.prefix(40), id: \.self) { n in
        CodeMapRow(icon: map.symbols[n].kind, title: map.symbols[n].name, detail: uses(n)) { model.go(to: map.place(of: n)) }
      }
      if focus.members.count > 40 {
        Text("and \(focus.members.count - 40) more below").font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).padding(.top, 6)
      }
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
    .overlay(alignment: .bottom) { Hairline() }
  }

  private func uses(_ n: Int) -> String {
    let tests = model.tests || map.files[it.file].isTest
    let count = map.incoming[n].filter { tests || !map.files[map.symbols[map.links[$0].from].file].isTest }.map { map.links[$0].lines.count }.reduce(0, +)
    return count == 0 ? "" : count == 1 ? "1 use" : "\(count) uses"
  }

  @ViewBuilder private var code: some View {
    if model.shown.source.isEmpty {
      Text(model.loading ? "This file has changed. Reading it again…" : "This code can't be read any more.")
        .font(Theme.ui(12)).foregroundStyle(Theme.textMuted).padding(16)
    } else {
      source
    }
  }

  private var source: some View {
    ScrollView(.horizontal) {
      HStack(alignment: .top, spacing: 14) {
        Text(model.shown.source.indices.map { String(it.line + $0) }.joined(separator: "\n"))
          .foregroundStyle(Theme.textFaint).multilineTextAlignment(.trailing).accessibilityHidden(true)
        Text(linked).textSelection(.enabled)
          .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == Self.scheme, let n = Int(url.lastPathComponent), map.symbols.indices.contains(n) else { return .discarded }
            model.go(to: map.place(of: n))
            return .handled
          })
      }
      .font(Theme.mono(11.5)).lineSpacing(3)
      .fixedSize()
      .padding(16)
      if it.endLine - it.line >= CodeMapModel.mostSource {
        Text("Only the first \(CodeMapModel.mostSource) lines are shown").font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).padding([.horizontal, .bottom], 16)
      }
    }
  }

  /// Underlines every name the map can place and has it lead there.
  private func link() {
    let source = model.shown.source
    let text = source.joined(separator: "\n")
    var out = SyntaxHighlight.highlight(text, language: SyntaxHighlight.language(forPath: path))
    linked = out
    guard String(out.characters) == text else { return }
    var starts = [0]
    for line in source { starts.append(starts.last! + line.utf16.count + 1) }
    let ns = text as NSString
    let quiet = Syntax.tokenize(text, language: Language.detect(path: path)).filter { $0.kind == .comment || $0.kind == .string }
    /// A name in a comment or string isn't a use of it, unless the string has code in it.
    func isQuiet(_ hit: NSRange) -> Bool {
      quiet.contains { token in
        guard NSIntersectionRange(token.range, hit).length > 0 else { return false }
        guard token.kind == .string else { return true }
        let before = ns.substring(with: NSRange(location: token.range.location, length: hit.location - token.range.location))
        return !before.contains("\\(") && !before.contains("${")
      }
    }
    let naming = ["let", "var", "const", "func", "function", "class", "struct", "enum", "case", "interface", "type"]
    var patterns: [String: NSRegularExpression] = [:]
    var taken: Set<Int> = []
    let inside = map.files[it.file].symbols.filter { map.symbols[$0].line >= it.line && map.symbols[$0].endLine <= it.endLine }
    for from in inside {
      for l in map.outgoing[from] {
        let link = map.links[l], name = map.symbols[link.to].name
        guard link.to != symbol else { continue }
        if patterns[name] == nil {
          patterns[name] = try? NSRegularExpression(pattern: "(?<![\\w$])\(NSRegularExpression.escapedPattern(for: name))(?![\\w$])")
        }
        for line in link.lines where line >= it.line && line - it.line < source.count {
          let start = starts[line - it.line], end = starts[line - it.line + 1] - 1
          for hit in patterns[name]?.matches(in: text, range: NSRange(location: start, length: end - start)) ?? [] {
            // `let branch = Git.branch(…)` names a new thing first, and `open(path: x)` a label.
            let before = ns.substring(with: NSRange(location: start, length: hit.range.location - start))
            if let word = before.split(separator: " ").last, before.hasSuffix(" "), naming.contains(String(word)) { continue }
            let next = NSMaxRange(hit.range)
            if next < ns.length, ns.character(at: next) == 58, before.hasSuffix("(") || before.hasSuffix(", ") { continue }
            guard !isQuiet(hit.range), taken.insert(hit.range.location).inserted, let range = Range(hit.range, in: text),
              let low = AttributedString.Index(range.lowerBound, within: out), let high = AttributedString.Index(range.upperBound, within: out)
            else { continue }
            out[low..<high].link = URL(string: "\(Self.scheme):///\(link.to)")
            out[low..<high].underlineStyle = .single
          }
        }
      }
    }
    linked = out
  }
}

/// One reason things are connected ("Calls"), and what by.
private struct CodeMapGroup: View {
  let model: CodeMapModel
  let map: CodeMap
  let group: CodeMapFocus.Group
  /// The file in focus: names from elsewhere say where they are.
  let home: Int
  @State private var all = false

  private static let most = 14

  var body: some View {
    let shown = all ? group.entries[...] : group.entries.prefix(Self.most)
    VStack(alignment: .leading, spacing: 2) {
      Text(group.title).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.textDim).padding(.bottom, 4)
      ForEach(shown) { entry in
        let s = map.symbols[entry.symbol]
        CodeMapLink(
          kind: s.kind, title: s.kind == .file ? s.name : map.title(entry.symbol),
          place: s.kind == .file ? "Top-level code" : s.file == home ? "This file" : map.files[s.file].name, count: entry.lines.count, certain: entry.certain
        ) { model.go(to: map.placeOfTopLevel(entry.symbol)) }
      }
      if group.entries.count > shown.count {
        Button("Show \(group.entries.count - shown.count) more") { all = true }
          .buttonStyle(.plain).font(Theme.ui(11.5)).foregroundStyle(Theme.accent).padding(.top, 4)
      }
    }
  }
}

private struct CodeMapLink: View {
  let kind: CodeSymbolKind
  let title: String
  let place: String
  let count: Int
  let certain: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        CodeMapIcon(kind: kind)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
          Text(certain ? place : place + " · matched by name").font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.middle)
        }
        Spacer(minLength: 4)
        if count > 1 { Text("×\(count)").font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted) }
      }
      .padding(.horizontal, 6).frame(height: 38)
      .background(hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .padding(.horizontal, -6)
    .help(certain ? title : "\(title)\nMatched by name only, so it may be something else")
  }
}
