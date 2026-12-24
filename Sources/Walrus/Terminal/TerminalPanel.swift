import AppKit
import SwiftUI
import WalrusCore

/// The content with the terminal panel under it. The content keeps its place in the view tree
/// whether the panel is closed, open or filling the height, so no chat or editor remounts.
struct TerminalPanelHost<Content: View>: View {
  @Environment(AppModel.self) private var model
  @ViewBuilder let content: Content
  @AppStorage("terminalDrawerHeight") private var stored: Double = Double(TerminalPanelGeometry.defaultHeight)
  /// Held here until the drag ends, so the defaults aren't written on every frame.
  @State private var live: CGFloat?
  /// Mounted the first time it opens, and kept, so ⌘J is instant after that.
  @State private var mounted = false

  var body: some View {
    let open = model.showTerminal, filled = model.terminalFillsContent
    GeometryReader { proxy in
      let height = TerminalPanelGeometry.height(live ?? CGFloat(stored), viewport: proxy.size.height)
      ZStack(alignment: .bottom) {
        content
          .frame(width: proxy.size.width, height: open ? max(0, proxy.size.height - height) : proxy.size.height)
          .frame(maxHeight: .infinity, alignment: .top)
          .opacity(filled ? 0 : 1)
          .allowsHitTesting(!filled)
          .accessibilityHidden(filled)
        if mounted || open {
          TerminalPanel(open: open, filled: filled, height: height) { asked in
            live = TerminalPanelGeometry.height(asked, viewport: proxy.size.height)
          } end: {
            if let live { stored = Double(live) }
            live = nil
          } reset: {
            stored = Double(TerminalPanelGeometry.defaultHeight)
          }
          .frame(height: filled ? proxy.size.height : height)
          // Hidden, it keeps its size and is clipped away, so its shells aren't resized.
          .frame(height: open ? nil : 0, alignment: .top)
          .clipped()
          .opacity(open ? 1 : 0)
          .allowsHitTesting(open)
          .accessibilityHidden(!open)
        }
      }
    }
    .onChange(of: open, initial: true) { _, open in if open { mounted = true } }
    // The user asked for something the panel would be lying over.
    .onChange(of: shownInstead) { _, _ in model.terminalFilled = false }
  }

  private var shownInstead: [AnyHashable] {
    [model.newChatProject, model.githubProject, model.gitGraphProject, model.openRambleID, model.showDiff]
  }
}

/// The panel: its edge, a bar and the terminals of the checkout being worked in.
private struct TerminalPanel: View {
  @Environment(AppModel.self) private var model
  let open: Bool
  let filled: Bool
  let height: CGFloat
  let drag: (CGFloat) -> Void
  let end: () -> Void
  let reset: () -> Void

  var body: some View {
    let place = model.terminalPlace
    let unavailable = place.flatMap(model.terminalUnavailable)
    let store = TerminalTabStore.shared
    VStack(spacing: 0) {
      if !filled {
        PanelResizeHandle(label: "Resize terminal panel", panelWidth: height, axis: .vertical, drag: drag, end: end, reset: reset)
      }
      if let place { TerminalPanelBar(place: place, filled: filled, usable: unavailable == nil && store.ready(place.owner)) }
      Hairline()
      ZStack {
        Theme.bg
        if TerminalCache.startsShells {
          // The place on show may not be in the store's list yet; it is added below.
          let current = open && unavailable == nil ? place : nil
          let places = (current.map { [$0] } ?? []) + store.mounted.filter { $0.owner != current?.owner }
          ForEach(places) { item in
            // Nothing is attached to a folder that is going away.
            if store.ready(item.owner), model.terminalUnavailable(item) == nil {
              TerminalTabPanes(place: item, visible: open && item.owner == place?.owner)
            }
          }
        }
        if let unavailable {
          Text(unavailable).font(Theme.ui(12)).foregroundStyle(Theme.textMuted).padding()
        } else if let place, !store.ready(place.owner) {
          HStack(spacing: 10) {
            if store.restores.failed.contains(place.owner) {
              Text("Couldn’t check terminal sessions.")
              Button("Retry") { model.openTerminalPanel() }.controlSize(.small)
            } else {
              Text("Checking terminal sessions…")
            }
          }
          .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .themedSurface(.content)
    .background(TerminalPanelMarker(open: open))
    .onChange(of: open && unavailable == nil ? place : nil, initial: true) { previous, place in
      if let previous, previous != place { store.cancelRestore(previous.owner) }
      guard let place else { return }
      store.mount(place)
      store.prepare(place, model: model)
      model.refreshProjectCommands()
    }
    // The chat in front changed under a terminal that had the keyboard. The new one doesn't
    // take it (nobody asked), so it goes where the user is now.
    .onChange(of: unavailable == nil ? place?.owner : nil) { left, _ in
      if let left { TerminalCache.shared.forgetFocus(of: left) }
      if open, let window = TerminalPanelMarker.window { model.returnKeyboardFromTerminal(to: window) }
    }
  }
}

/// Whose terminals these are, their tabs, and what can be done with them.
private struct TerminalPanelBar: View {
  @Environment(AppModel.self) private var model
  let place: TerminalPlace
  let filled: Bool
  let usable: Bool
  @State private var renamingID: UUID?
  @State private var renameText = ""

  var body: some View {
    let store = TerminalTabStore.shared
    let tabs = store.tabs(for: place)
    let active = store.activeTab(for: place)
    HStack(spacing: 2) {
      TerminalPlaceLabel(place: place)
      Rectangle().fill(Theme.border).frame(width: 1, height: 14).padding(.horizontal, 4)
      ScrollViewReader { scroller in
        ScrollView(.horizontal) {
          HStack(spacing: 2) {
            ForEach(tabs) { tab in
              TerminalTabButton(
                tab: tab, active: tab.id == active.id, canClose: tabs.count > 1, isRenaming: renamingID == tab.id,
                renameText: $renameText,
                onSelect: { model.selectTerminalTab(tab, in: place) },
                onClose: { model.closeTerminalTab(tab, in: place) },
                onStartRename: {
                  renameText = tab.displayTitle
                  renamingID = tab.id
                },
                onCommitRename: {
                  if renamingID == tab.id { store.rename(tab.id, to: renameText, for: place) }
                  renamingID = nil
                },
                onCancelRename: { renamingID = nil }
              )
              .id(tab.id)
            }
          }
        }
        .scrollIndicators(.never)
        .disabled(!usable)
        .onChange(of: active.id, initial: true) { _, id in scroller.scrollTo(id) }
      }
      button("plus", "New terminal tab") { model.newTerminalTab() }.disabled(!usable)
      TerminalRunMenu(place: place).disabled(!usable)
      button("text.insert", "Insert this terminal’s recent output into the chat’s message") { model.sendPanelOutput() }
        .disabled(!usable || model.terminalOutputChat == nil)
      button("questionmark.bubble", "Explain output: put it in the chat’s message with a question, not sent") {
        model.sendPanelOutput(question: AppModel.explainOutput)
      }
      .disabled(!usable || model.terminalOutputChat == nil)
      button(filled ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
             filled ? "Restore the terminal panel’s height" : "Fill the window with the terminal panel") {
        model.toggleTerminalFill()
      }
      button("chevron.down", "Hide the terminal panel (⌘J). What runs in it goes on.") { model.closeTerminalPanel() }
    }
    .padding(.leading, 10).padding(.trailing, 5)
    .frame(height: 30)
    .background(Theme.sidebar)
  }

  private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
    ChromeIconButton(symbol: symbol, help: help, size: 24, iconSize: 11, action: action)
      .accessibilityLabel(help)
  }
}

/// The chat or folder the terminals belong to.
private struct TerminalPlaceLabel: View {
  @Environment(AppModel.self) private var model
  let place: TerminalPlace

  var body: some View {
    let thread = place.thread.flatMap(model.threadInfo(for:))
    let folder = (place.cwd as NSString).lastPathComponent
    let title = thread?.title ?? model.projects.first { $0.path == place.cwd }?.name ?? folder
    HStack(spacing: 5) {
      if let thread {
        ChatLogo(thread: thread, size: 11).frame(width: 13, height: 13)
      } else {
        Image(systemName: "folder").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
      }
      Text(title)
        .font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.textDim)
        .lineLimit(1).truncationMode(.tail)
        .frame(maxWidth: 150, alignment: .leading)
        .fixedSize()
      // The chat above runs elsewhere, and a shell looks the same on any machine.
      if model.chromeThread.map(model.isRemote) == true {
        Text("on this Mac").font(Theme.ui(11.5)).foregroundStyle(Theme.amber).fixedSize()
      }
    }
    .help("Terminals of “\(title)” in \((place.cwd as NSString).abbreviatingWithTildeInPath)")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Terminals of \(title)")
  }
}

/// Commands to run here: what the project offers, everyday Git, the user's own and the last few.
/// Every item reads exactly as the line that will run.
private struct TerminalRunMenu: View {
  @Environment(AppModel.self) private var model
  let place: TerminalPlace
  /// How many of the project's are listed before the rest go into a menu of their own.
  private static let shown = 12

  var body: some View {
    Menu {
      TerminalRunItems(commands: model.projectCommands[place.cwd] ?? [], shown: Self.shown)
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "play.fill").font(.system(size: 8.5))
        Text("Run").font(Theme.ui(11.5, .medium))
      }
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 7).frame(height: 22)
      .contentShape(Rectangle())
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    .fixedSize()
    .onHover { if $0 { model.refreshProjectCommands() } }
    .help("Run a command here. Hold ⌥ to only type it at the prompt.")
    .accessibilityLabel("Run a command")
  }
}

private struct TerminalRunItems: View {
  @Environment(AppModel.self) private var model
  let commands: [ProjectCommand]
  let shown: Int

  var body: some View {
    let kept = model.terminalProject?.terminalCommands ?? TerminalCommands()
    if !kept.recent.isEmpty {
      Section("Recent") { ForEach(kept.recent, id: \.self) { item($0) } }
    }
    Section("Saved") {
      ForEach(kept.saved) { saved in item(saved.line, name: saved.name) }
      Button("Save Command…") { edit(adding: true) }
      if !kept.saved.isEmpty { Button("Edit Saved Commands…") { edit(adding: false) } }
    }
    if !commands.isEmpty {
      Section("Project") {
        ForEach(commands.prefix(shown)) { item($0.line) }
        if commands.count > shown {
          Menu("More") { ForEach(commands.dropFirst(shown)) { item($0.line) } }
        }
      }
    }
    Section("Git") { ForEach(ProjectCommands.git) { item($0.line) } }
    Section { Text("Hold ⌥ to type it without running") }
  }

  private func edit(adding: Bool) {
    guard let project = model.terminalProject else { return }
    model.savedCommandsEditor = SavedCommandsRequest(project: project, adding: adding)
  }

  private func item(_ line: String, name: String? = nil) -> some View {
    Button(name.map { "\($0): \(line)" } ?? line) {
      model.runInTerminal(line, execute: !NSEvent.modifierFlags.contains(.option))
    }
  }
}

/// An invisible view behind the panel, for what has to be asked by place: is the keyboard in it,
/// is a click on it. SwiftUI doesn't nest the AppKit views under one another, so both are
/// answered by frame. Hidden, the panel stays mounted at no height, so it counts only while open.
struct TerminalPanelMarker: NSViewRepresentable {
  @Environment(AppModel.self) private var model
  let open: Bool

  func makeNSView(context: Context) -> MarkerView { MarkerView() }
  func updateNSView(_ view: MarkerView, context: Context) {
    view.open = open
    view.model = model
  }

  final class MarkerView: NSView {
    var open = false
    weak var model: AppModel?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      if TerminalPanelMarker.current === self, window == nil { TerminalPanelMarker.current = nil }
      guard window != nil else { return }
      TerminalPanelMarker.current = self
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
        guard let self, event.window === self.window else { return event }
        if self.contains(event) {
          // The monitor runs first, so this is where the keyboard was before the click.
          if !TerminalPanelMarker.hasKeyboard { self.model?.terminalFromEditor = MarkdownPanelHitArea.keyboardIsInside }
        } else {
          TerminalCache.shared.forgetFocus()  // a shell still starting doesn't call them back
        }
        return event
      }
    }

    func contains(_ event: NSEvent) -> Bool {
      open && event.window === window && !isHiddenOrHasHiddenAncestor
        && visibleBounds.contains(convert(event.locationInWindow, from: nil))
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
  }

  @MainActor fileprivate static weak var current: MarkerView?

  /// The filled panel lies over `view`, which must not take the keyboard: it couldn't be seen.
  @MainActor static func covers(_ view: NSView) -> Bool {
    guard let current, current.window === view.window else { return false }
    return current.model?.terminalFillsContent == true
  }

  @MainActor static var window: NSWindow? { current?.window }

  /// The click landed on the panel, which may lie over the content.
  @MainActor static func contains(_ event: NSEvent) -> Bool { current?.contains(event) ?? false }

  /// The keyboard is in the open panel: a terminal, or a tab's name being edited.
  @MainActor static var hasKeyboard: Bool {
    guard let current, current.open, let window = current.window, current.bounds.height > 1,
      let focused = FocusedRect.of(window)
    else { return false }
    return FocusedRect.contains(current, focused)
  }
}
