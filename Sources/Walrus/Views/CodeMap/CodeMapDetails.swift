import SwiftUI
import WalrusCore

/// Beside the map: what this level is, or why the selected box is connected to each of its
/// neighbors, down to the line.
struct CodeMapDetails: View {
  let model: CodeMapModel
  let map: CodeMap
  let open: (String, Int) -> Void
  /// The neighbor whose reasons show.
  @State private var opened: Set<Reason> = []

  /// Two boxes can use each other, so which way matters.
  private struct Reason: Hashable {
    var heading: String
    var node: Int
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        // One value for all of it: rows are drawn again on their way out, when the model already
        // has the next screen, whose boxes have other numbers.
        if let node = model.selectedNode { box(node, in: model.scope) } else { level }
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .onChange(of: model.selected) { opened = [] }
    .onChange(of: model.revision) { opened = [] }
  }

  // MARK: Nothing selected

  private var level: some View {
    let s = model.shown.summary
    let place = model.trail.last ?? .root
    func count(_ n: Int, _ one: String) -> String { "\(n.formatted()) \(one)\(n == 1 ? "" : "s")" }
    var isFile = false
    switch place {
    case .file, .part: isFile = true
    default: break
    }
    return Group {
      VStack(alignment: .leading, spacing: 5) {
        Text(place == .root ? "The whole project" : map.name(of: place)).font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text)
        Text(
          [isFile ? nil : count(s.files, "file"), count(s.lines, "line"), count(s.types, "type"), count(s.functions, "function")]
            .compactMap { $0 }.joined(separator: " · ")
        )
        .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        if let start = start(of: place) {
          GitScreenButton(title: "Open in Editor", symbol: "doc.text") { open(start.path, start.line) }.padding(.top, 6)
        }
      }
      if !s.mostUsed.isEmpty {
        VStack(alignment: .leading, spacing: 2) {
          title("Most relied on")
          ForEach(s.mostUsed, id: \.symbol) { used in
            CodeMapRow(
              icon: map.symbols[used.symbol].kind, title: map.title(used.symbol), detail: used.files == 1 ? "1 file" : "\(used.files) files"
            ) { model.go(to: map.place(of: used.symbol)) }
          }
        }
      }
    }
  }

  /// Where the code of a place starts. A folder has none.
  private func start(of place: CodeMapPlace) -> (path: String, line: Int)? {
    switch place {
    case .file(let path): (path, 1)
    case .part(let path, _): (path, map.symbols(at: place, model.outline).map { map.symbols[$0].line }.min() ?? 1)
    case .symbol(let path, _, _): (path, map.symbol(at: place).map { map.symbols[$0].line } ?? 1)
    case .area, .rest: nil
    }
  }

  private func title(_ text: String) -> some View {
    Text(text).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.textDim).padding(.bottom, 4)
  }

  // MARK: A box

  @ViewBuilder private func box(_ node: CodeMapScope.Node, in scope: CodeMapScope) -> some View {
    let symbol = map.symbol(at: node.place)
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 8) {
        CodeMapIcon(kind: node.kind, word: node.word)
        Text(node.title).font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text).lineLimit(2).textSelection(.enabled)
      }
      Text(node.subtitle).font(Theme.ui(12)).foregroundStyle(Theme.textMuted).lineLimit(2)
      if let symbol, !map.symbols[symbol].signature.isEmpty {
        Text(map.symbols[symbol].signature).font(Theme.mono(11)).foregroundStyle(Theme.textDim).lineLimit(6).padding(.top, 4)
      }
      HStack(spacing: 8) {
        GitScreenButton(title: "Look Inside", key: "↩") { model.go(to: node.place) }
        if let start = start(of: node.place) {
          GitScreenButton(title: "Open in Editor") { open(start.path, start.line) }
        }
      }
      .padding(.top, 6)
    }
    if case .part = node.place { inside(node.place) }
    neighbors("Used by", scope, scope.edges.filter { $0.to == node.id && !$0.links.isEmpty }, \.from)
    neighbors("Uses", scope, scope.edges.filter { $0.from == node.id && !$0.links.isEmpty }, \.to)
  }

  /// What is in part of a file, to go straight to one of them.
  private func inside(_ place: CodeMapPlace) -> some View {
    let all = map.symbols(at: place, model.outline)
    // "and 1 more" would take the room of the one it hides.
    let most = all.count > 14 ? 12 : 14
    return VStack(alignment: .leading, spacing: 2) {
      title("Inside")
      ForEach(all.prefix(most), id: \.self) { n in
        CodeMapRow(icon: map.symbols[n].kind, title: map.symbols[n].name) { model.go(to: map.place(of: n)) }
      }
      if all.count > most { Text("and \(all.count - most) more").font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).padding(.top, 4) }
    }
  }

  @ViewBuilder private func neighbors(
    _ heading: String, _ scope: CodeMapScope, _ edges: [CodeMapScope.Edge], _ other: KeyPath<CodeMapScope.Edge, Int>
  ) -> some View {
    if !edges.isEmpty {
      VStack(alignment: .leading, spacing: 2) {
        title(heading)
        ForEach(edges.sorted { ($1.weight, $0[keyPath: other]) < ($0.weight, $1[keyPath: other]) }, id: other) { edge in
          let there = scope.nodes[edge[keyPath: other]]
          let reason = Reason(heading: heading, node: there.id)
          let isOpen = opened.contains(reason)
          CodeMapRow(
            icon: there.kind, word: there.word, title: there.title, detail: edge.weight == 1 ? "1 place" : "\(edge.weight) places", disclosed: isOpen
          ) { if isOpen { opened.remove(reason) } else { opened.insert(reason) } }
          if isOpen { reasons(edge) }
        }
      }
    }
  }

  /// The strongest links behind a line: who uses what, and where.
  private func reasons(_ edge: CodeMapScope.Edge) -> some View {
    let links = edge.links.map { map.links[$0] }.sorted { $0.lines.count > $1.lines.count }
    return VStack(alignment: .leading, spacing: 7) {
      ForEach(Array(links.prefix(8).enumerated()), id: \.offset) { _, link in
        Button { open(map.files[map.symbols[link.from].file].path, link.lines[0]) } label: {
          VStack(alignment: .leading, spacing: 1) {
            Text("\(map.title(link.from)) → \(map.title(link.to))\(link.certain ? "" : "?")")
              .font(Theme.ui(11.5)).foregroundStyle(Theme.textDim).lineLimit(2)
            Text("\(map.files[map.symbols[link.from].file].name):\(link.lines.prefix(4).map(String.init).joined(separator: ", "))")
              .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(link.certain ? "Open this line in the editor" : "Matched by name only, so it may be something else")
      }
      if links.count > 8 { Text("and \(links.count - 8) more").font(Theme.ui(11)).foregroundStyle(Theme.textMuted) }
    }
    .padding(.leading, 30).padding(.vertical, 5)
  }
}

/// A name that leads somewhere, with a count or place at its end.
struct CodeMapRow: View {
  let icon: CodeSymbolKind?
  var word = ""
  let title: String
  var detail = ""
  /// Nil for a row that goes somewhere instead of opening.
  var disclosed: Bool?
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        CodeMapIcon(kind: icon, word: word)
        Text(title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 6)
        Text(detail).font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted).lineLimit(1).layoutPriority(1)
        if let disclosed {
          Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.textFaint)
            .rotationEffect(.degrees(disclosed ? 90 : 0))
        }
      }
      .padding(.horizontal, 6).frame(height: 27)
      .background(hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .padding(.horizontal, -6)
    .help(title)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
    .accessibilityValue(disclosed.map { $0 ? "Expanded" : "Collapsed" } ?? "")
  }
}
