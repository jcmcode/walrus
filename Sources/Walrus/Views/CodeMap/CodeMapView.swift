import SwiftUI
import WalrusCore

/// How a project's code connects, from folders down to single functions and types. Every level
/// reads the same way: what uses it on the left, what it uses on the right.
struct CodeMapView: View {
  @Environment(AppModel.self) private var appModel
  let project: Project
  @Bindable var model: CodeMapModel
  @FocusState private var mapFocused: Bool
  @State private var takingKeys: Task<Void, Never>?
  @State private var width: CGFloat = 0

  /// Below this the details go: the map needs the room.
  private static let detailsFrom: CGFloat = 820

  var body: some View {
    VStack(spacing: 0) {
      header.zIndex(1)
      Hairline()
      content
    }
    .themedSurface(.content)
    .background { GeometryReader { proxy in Color.clear.onChange(of: proxy.size.width, initial: true) { width = $1 } } }
    .onAppear(perform: takeKeys)
    .onDisappear { takingKeys?.cancel() }
    .onChange(of: model.moves) { takeKeys() }
    // The search field comes with the first map. A later one must not take the keys from it.
    .onChange(of: model.map == nil) { if model.map != nil { takeKeys() } }
    // The map has the keys, so the search is over.
    .onChange(of: mapFocused) { if mapFocused { model.query = "" } }
    .onKeyPress(.escape) { escape() }
    // Out here with Esc, not on the map: they work whichever part of the screen has the keys.
    // While something is typed in the search they are its own.
    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
      guard model.query.isEmpty, model.shown.focus == nil, model.map != nil, press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
      model.move(press.key == .leftArrow ? .left : press.key == .rightArrow ? .right : press.key == .upArrow ? .up : .down)
      return .handled
    }
    .onKeyPress(.return) {
      guard model.query.isEmpty, model.shown.focus == nil, let node = model.selectedNode else { return .ignored }
      model.go(to: node.place)
      return .handled
    }
  }

  /// Gives the map the keyboard. Asked again for a moment, because the chat, palette or level
  /// that had it is still on its way out: SwiftUI drops the request then without a word, and the
  /// window hands the keys to the first field it finds, the search.
  private func takeKeys() {
    mapFocused = true
    takingKeys?.cancel()
    takingKeys = Task {
      var held = 0
      for _ in 0..<12 where held < 2 {
        try? await Task.sleep(nanoseconds: 30_000_000)
        guard !Task.isCancelled, model.query.isEmpty else { return }
        // Kept for two looks in a row, it is the map's, and a click on the search is the user's.
        if mapFocused { held += 1 } else { (held, mapFocused) = (0, true) }
      }
    }
  }

  /// Esc undoes the last narrowing: the search, the selection, the level, then the screen.
  private func escape() -> KeyPress.Result {
    if !model.query.isEmpty {
      model.query = ""
      mapFocused = true
    } else if model.shown.focus == nil, model.selected != nil {
      model.selected = nil
    } else if model.place != .root {
      model.up()
    } else {
      appModel.closeGitGraph()
    }
    return .handled
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 6) {
      ChromeIconButton(symbol: "chevron.left", help: "Back", iconSize: 12) { model.back() }
        .disabled(model.history.isEmpty)
        .accessibilityLabel("Back")
      trail
      if model.cwd != project.path { checkout }
      Spacer(minLength: 6)
      if model.map != nil {
        GitFilterField(
          placeholder: "Find a file, function or type", text: $model.query, onEscape: { escape() },
          onMove: { model.match = min(max(0, model.match + $0), max(0, model.matches.count - 1)) },
          onSubmit: { model.openMatch() }
        )
        .overlay(alignment: .topTrailing) {
          if !model.query.isEmpty { CodeMapMatches(model: model).offset(y: 32) }
        }
        Toggle("Tests", isOn: $model.tests)
          .toggleStyle(.checkbox).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
          .help("Tests use everything, which hides how the rest is arranged")
          .padding(.horizontal, 4)
      }
      ChromeIconButton(symbol: "arrow.clockwise", help: "Read the code again", busy: model.loading) { model.refresh() }
        .disabled(model.loading)
        .accessibilityLabel("Read the code again")
      ChromeIconButton(symbol: "xmark", help: "Close", iconSize: 11.5) { appModel.closeGitGraph() }
        .accessibilityLabel("Close code map")
    }
    .padding(.horizontal, 8)
    .frame(height: 42)
  }

  /// A chat's worktree, whose code can differ from the project's.
  private var checkout: some View {
    let name = (model.cwd as NSString).lastPathComponent
    return HStack(spacing: 4) {
      Image(systemName: "folder").font(.system(size: 10))
      Text(name).font(Theme.ui(12)).lineLimit(1).truncationMode(.middle)
    }
    .foregroundStyle(Theme.textMuted)
    .padding(.leading, 6)
    .help("Showing the worktree at \(model.cwd)")
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Worktree \(name)")
  }

  /// Every level when there is room. If not, the ones in the middle become one "…", because names
  /// cut down to a letter or two say nothing.
  private var trail: some View {
    let all = model.trail
    return ViewThatFits(in: .horizontal) {
      crumbs(all, hidden: nil)
      if all.count > 3 { crumbs([all[0]] + all.suffix(2), hidden: all[all.count - 3]) }
      if all.count > 2 { crumbs([all[0], all[all.count - 1]], hidden: all[all.count - 2]) }
      crumbs(Array(all.suffix(1)), hidden: all.dropLast().last)
    }
  }

  /// `hidden` is the last of the levels left out before the one after it.
  private func crumbs(_ places: [CodeMapPlace], hidden: CodeMapPlace?) -> some View {
    HStack(spacing: 4) {
      ForEach(Array(places.enumerated()), id: \.element) { n, place in
        if n > 0 { chevron }
        if let hidden, n == min(1, places.count - 1) {
          Button { model.go(to: hidden) } label: {
            Text("…").font(Theme.ui(13)).foregroundStyle(Theme.textDim).padding(.horizontal, 3).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("Go to \(name(hidden))")
          .accessibilityLabel("Go to \(name(hidden))")
          chevron
        }
        let last = n == places.count - 1
        Button { model.go(to: place) } label: {
          Text(name(place))
            .font(Theme.ui(13, last ? .semibold : .regular)).foregroundStyle(last ? Theme.text : Theme.textDim)
            .lineLimit(1).truncationMode(.middle)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!last)
        .accessibilityRemoveTraits(last ? .isButton : [])
      }
    }
  }

  private var chevron: some View {
    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textFaint).accessibilityHidden(true)
  }

  private func name(_ place: CodeMapPlace) -> String { place == .root ? project.name : model.map?.name(of: place) ?? "" }

  // MARK: Content

  /// Keeps the keyboard at every level and while there is nothing to show yet: a view that has
  /// it and goes away takes it along.
  private var content: some View {
    level
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .focusable()
      .focusEffectDisabled()
      .focused($mapFocused)
  }

  @ViewBuilder private var level: some View {
    if let map = model.map {
      if let error = map.error {
        GitScreenMessage(symbol: "exclamationmark.triangle", title: "Couldn't read this project", message: error) {
          GitScreenButton(title: "Try Again") { model.refresh() }
        }
      } else if map.files.isEmpty {
        GitScreenMessage(symbol: "map", title: "No code to map", message: Self.nothing(map)) {}
      } else if let focus = model.shown.focus, let place = model.trail.last, let symbol = map.symbol(at: place) {
        CodeMapFocusView(model: model, map: map, symbol: symbol, focus: focus, open: open)
          .id(place)
      } else {
        HStack(spacing: 0) {
          VStack(spacing: 0) {
            CodeMapCanvas(model: model) { mapFocused = true }
              .id(model.trail.last)
            Hairline()
            footer(map)
          }
          if width >= Self.detailsFrom {
            Hairline(vertical: true)
            CodeMapDetails(model: model, map: map, open: open).frame(width: 290)
          }
        }
      }
    } else {
      GitScreenMessage(symbol: nil, title: "Reading the code") {}
    }
  }

  private static let languages = "The map reads Swift, TypeScript, JavaScript, Svelte and Vue."

  private static func nothing(_ map: CodeMap) -> String {
    let others = map.unread.prefix(3).map(\.language.title).joined(separator: ", ")
    return others.isEmpty
      ? "This folder has none. " + languages
      : languages + " This project is written in \(others)."
  }

  private func footer(_ map: CodeMap) -> some View {
    HStack(spacing: 14) {
      CodeMapKey(model: model)
      Spacer(minLength: 8)
      if model.scope.hiddenInside > 0 || model.showsAll {
        Button(model.showsAll ? "Show the most connected" : "Show \(model.scope.hiddenInside) more") { model.toggleAll() }
          .buttonStyle(.plain).foregroundStyle(Theme.accent)
      }
      if !map.unread.isEmpty || map.skipped > 0 {
        let others = map.unread.prefix(3).map { "\($0.files) \($0.language.title)" } + (map.skipped > 0 ? ["\(map.skipped) too big or generated"] : [])
        Text("Not read: " + others.joined(separator: ", ")).help(Self.languages)
      }
      CodeMapZoom(model: model).fixedSize()
    }
    .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
    .padding(.leading, 14).padding(.trailing, 6)
    .frame(height: 28)
  }

  private func open(_ path: String, _ line: Int) { appModel.openFile(path, in: model.cwd, line: line) }
}

/// What the colors mean while a box is lit. A view of its own, because it follows the pointer:
/// read in the screen's body, that drew the whole screen again for every box passed over.
private struct CodeMapKey: View {
  let model: CodeMapModel

  var body: some View {
    if model.selected == nil, model.hovered == nil {
      ViewThatFits(in: .horizontal) {
        Text("Click a box to see its connections, double-click to go inside")
        Text("Double-click a box to go inside")
      }
    } else {
      key(Theme.green, "Uses it")
      key(Theme.blue, "It uses")
    }
  }

  private func key(_ color: Color, _ text: String) -> some View {
    HStack(spacing: 5) {
      Capsule().fill(color).frame(width: 14, height: 3)
      Text(text)
    }
  }
}

/// Down here and not over the map, where it hid whichever box was in the corner. A view of its
/// own, so that resizing the window doesn't draw the whole screen again for the percentage.
private struct CodeMapZoom: View {
  let model: CodeMapModel

  var body: some View {
    let scale = model.zoom ?? model.fit
    let percent = Int((scale * 100).rounded())
    HStack(spacing: 0) {
      ChromeIconButton(symbol: "minus", help: "Zoom out", size: 24, iconSize: 10.5) { model.zoom = max(0.4, scale - 0.15) }
        .accessibilityLabel("Zoom out")
      Button { model.zoom = nil } label: {
        Text("\(percent)%").font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textDim)
          .frame(width: 40, height: 24).contentShape(Rectangle())
      }
      .buttonStyle(.plain).help("Fit the window's width")
      .accessibilityLabel("Zoom to fit").accessibilityValue("\(percent) percent")
      ChromeIconButton(symbol: "plus", help: "Zoom in", size: 24, iconSize: 10.5) { model.zoom = min(1.6, scale + 0.15) }
        .accessibilityLabel("Zoom in")
    }
  }
}

/// What the search field finds, under it.
private struct CodeMapMatches: View {
  let model: CodeMapModel

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if model.matches.isEmpty {
        Text("Nothing by that name").font(Theme.ui(12)).foregroundStyle(Theme.textMuted).padding(10)
      }
      ForEach(Array(model.matches.enumerated()), id: \.element.id) { n, match in
        Button {
          model.match = n
          model.openMatch()
        } label: {
          HStack(spacing: 8) {
            CodeMapIcon(kind: match.kind)
            Text(match.title).font(Theme.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Spacer(minLength: 8)
            Text(match.detail).font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.head)
          }
          .padding(.horizontal, 8).frame(height: 28)
          .background(n == model.match ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(5)
    .frame(width: 380, alignment: .leading)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .overlay { RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.border, lineWidth: 1) }
    .shadow(color: Theme.shadow(0.35), radius: 14, y: 6)
  }
}
