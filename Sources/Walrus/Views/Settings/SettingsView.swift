import AppKit
import SwiftUI
import WalrusCore

/// Settings window (⌘,): named pages in a sidebar, with a search that finds a single setting
/// or docs entry.
/// It is drawn like the main window (one frame around a content sheet) in the active theme, so
/// a theme or color change shows here as you make it. Every change is saved to config.json
/// immediately.
struct SettingsView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.surfacePreview) private var preview
  @AppStorage(SettingsTab.selectionKey) private var savedTab = SettingsTab.general
  @State private var navigator = SettingsNavigator()
  @State private var query = ""
  @State private var fullScreen = false
  /// Snapshots show one page or search without touching the user's saved choice.
  var previewTab: SettingsTab?
  var previewQuery: String?

  nonisolated static let size = CGSize(width: 820, height: 640)
  private static let sidebarWidth: CGFloat = 196

  private var tab: SettingsTab { previewTab ?? savedTab }

  var body: some View {
    let glass = Theme.isGlass
    HStack(spacing: 0) {
      SettingsSidebar(tab: tab, query: $query) { tab, hit in
        savedTab = tab
        navigator.doc = hit?.doc
        if let setting = hit?.setting { navigator.target = setting }
      }
      .padding(.top, Theme.topBarHeight)
      .padding(.leading, glass ? Theme.floatingInset : 0)
      .frame(width: Self.sidebarWidth)
      .background {
        if glass {
          Color.clear
            .themedSurface(.floating, in: RoundedRectangle(cornerRadius: Theme.floatingRadius, style: .continuous))
            .padding(.leading, Theme.floatingInset).padding(.vertical, Theme.floatingInset)
        }
      }
      VStack(spacing: 0) {
        Text(tab.title)
          .font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text)
          .accessibilityAddTraits(.isHeader)
          .padding(.leading, 20)
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(height: Theme.topBarHeight)
          .background(ChromeDragArea())
        page
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .modifier(SettingsSheet(enabled: !glass))
          .padding([.trailing, .bottom], glass ? 0 : 8)
      }
    }
    .background(alignment: .top) { ChromeDragArea().frame(height: Theme.topBarHeight) }
    .ignoresSafeArea(.container, edges: .top)
    .frame(width: Self.size.width)
    .frame(minHeight: Self.size.height, idealHeight: Self.size.height, maxHeight: .infinity)
    .background { (glass ? Color.clear : Theme.chrome).ignoresSafeArea() }
    .background { WindowSurface().ignoresSafeArea() }
    .background {
      WindowChrome(fullScreen: $fullScreen, glass: glass && !reduceTransparency && preview != .reducedTransparency,
                   background: Theme.bg)
    }
    .environment(navigator)
    .onAppear { if let previewQuery { query = previewQuery } }
    .onChange(of: model.config) { _, _ in model.saveConfig() }
  }

  @ViewBuilder private var page: some View {
    switch tab {
    case .general: GeneralSettings()
    case .appearance: AppearanceSettings()
    case .appIcon: AppIconSettingsPage()
    case .notifications: NotificationSettings()
    case .island: IslandSettings()
    case .agents: AgentsSettings()
    case .devices: DevicesSettings()
    case .subagents: SubagentsSettings()
    case .ramble: RambleSettings()
    case .status: StatusSettingsTab()
    case .editor: EditorSettingsPage()
    case .terminal: TerminalSettings()
    case .browser: BrowserSettings()
    case .usage: UsageSettings()
    case .github: GitHubSettings()
    case .docs: DocsSettings()
    }
  }
}

/// The page as a rounded sheet set into the window's frame, like the main window's content.
private struct SettingsSheet: ViewModifier {
  let enabled: Bool

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: enabled ? Theme.radiusLarge : 0, style: .continuous)
    content
      .background(enabled ? Theme.bg : .clear)
      .clipShape(shape)
      .overlay { shape.strokeBorder(enabled ? Theme.border : .clear, lineWidth: 1).allowsHitTesting(false) }
  }
}

/// Something the search found: a setting, or an entry in the docs.
private enum SearchHit: Hashable {
  case setting(SettingID)
  case doc(DocEntry)

  /// Settings come first, since a docs entry often mentions the setting's name too.
  static func search(_ query: String, in config: WalrusConfig) -> [SearchHit] {
    SettingID.search(query, in: config).map(SearchHit.setting) + DocTopic.search(query).map(SearchHit.doc)
  }

  var setting: SettingID? { if case .setting(let id) = self { id } else { nil } }
  var doc: DocEntry? { if case .doc(let entry) = self { entry } else { nil } }
  var tab: SettingsTab { setting?.tab ?? .docs }
  var title: String { setting?.title ?? doc?.title ?? "" }
}

/// The pages by name, or what the search found. ↑ and ↓ in the search field move through
/// whichever is showing, so the window works without the pointer.
private struct SettingsSidebar: View {
  @Environment(AppModel.self) private var model
  let tab: SettingsTab
  @Binding var query: String
  let open: (SettingsTab, SearchHit?) -> Void
  /// The result Return opens, and the one that is open.
  @State private var picked = 0
  @State private var opened: SearchHit?
  @FocusState private var searching: Bool

  private var isFiltering: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

  var body: some View {
    let results = isFiltering ? SearchHit.search(query, in: model.config) : []
    VStack(alignment: .leading, spacing: 0) {
      searchField(results)
      ScrollView {
        VStack(alignment: .leading, spacing: 1) {
          if isFiltering {
            if results.isEmpty {
              Text("Nothing matches “\(query)”.").settingsNote().padding(8)
            }
            ForEach(Array(results.enumerated()), id: \.element) { i, id in
              SettingsSidebarRow(
                title: id.title, detail: id.tab.title, symbol: id.tab.symbol, selected: id == opened, suggested: i == picked
              ) {
                reveal(i, results)
              }
            }
          } else {
            ForEach(Array(SettingsTab.groups.enumerated()), id: \.offset) { i, group in
              if i > 0 { Hairline().padding(.horizontal, 8).padding(.vertical, 8) }
              ForEach(group) { t in
                SettingsSidebarRow(title: t.title, symbol: t.symbol, selected: t == tab) { open(t, nil) }
              }
            }
          }
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 12)
      }
      .scrollIndicators(.never)
    }
    .onChange(of: query) { _, _ in
      picked = 0
      opened = nil
    }
    .background {
      // In the window, so it wins over the menu's Find, which would bring the main window forward.
      Button("Find a setting") { searching = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
    }
  }

  private func searchField(_ results: [SearchHit]) -> some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
      TextField("Search settings and docs", text: $query, prompt: Text(verbatim: ""))
        .textFieldStyle(.plain)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
        // Drawn here because the field ignores a color set on its own prompt.
        .overlay(alignment: .leading) {
          if query.isEmpty {
            Text("Search settings and docs").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
              .allowsHitTesting(false).accessibilityHidden(true)
          }
        }
        .focused($searching)
        .onSubmit { reveal(picked, results) }
        .onKeyPress(.downArrow) { move(1, results) }
        .onKeyPress(.upArrow) { move(-1, results) }
        .onKeyPress(.escape) {
          guard !query.isEmpty else { return .ignored }
          query = ""
          return .handled
        }
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.leading, 8).padding(.trailing, 5)
    .frame(height: 28)
    .themedSurface(.field, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay {
      RoundedRectangle(cornerRadius: Theme.radius)
        .strokeBorder(searching ? Theme.accent.opacity(0.7) : Theme.border, lineWidth: 1)
    }
    .padding(.horizontal, 10)
  }

  private func reveal(_ i: Int, _ results: [SearchHit]) {
    guard results.indices.contains(i) else { return }
    picked = i
    opened = results[i]
    open(results[i].tab, results[i])
  }

  private func move(_ step: Int, _ results: [SearchHit]) -> KeyPress.Result {
    if isFiltering {
      guard !results.isEmpty else { return .handled }
      // The first press of ↓ opens the suggested result; later ones move on from it.
      reveal(opened == nil ? picked : min(max(picked + step, 0), results.count - 1), results)
    } else {
      let tabs = SettingsTab.groups.flatMap { $0 }
      let i = (tabs.firstIndex(of: tab) ?? 0) + step
      if tabs.indices.contains(i) { open(tabs[i], nil) }
    }
    return .handled
  }
}

private struct SettingsSidebarRow: View {
  let title: String
  var detail: String?
  let symbol: String
  let selected: Bool
  var suggested = false
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    Button(action: action) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: symbol)
          .font(.system(size: 12)).foregroundStyle(selected ? Theme.accent : Theme.textMuted)
          .frame(width: 18)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(Theme.ui(13)).foregroundStyle(selected ? Theme.text : Theme.textDim)
            .lineLimit(2).multilineTextAlignment(.leading)
          if let detail { Text(detail).font(Theme.ui(11)).foregroundStyle(Theme.textMuted) }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 7).padding(.vertical, 5)
      .background(selected ? Theme.selected : hover || suggested ? Theme.raised : .clear, in: shape)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
