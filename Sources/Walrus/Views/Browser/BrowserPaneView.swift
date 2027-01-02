import AppKit
import SwiftUI
import WalrusBrowser
import WalrusCore
import WebKit

struct BrowserPaneView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.workspaceCovered) private var covered
  let page: BrowserPage
  let context: ScratchContext
  /// Design snapshots can't capture a live WKWebView, so they show a rendered image instead.
  var preview: NSImage? = nil
  /// Images for panes the snapshot workspace builds itself, by page id.
  static var snapshotPreviews: [UUID: NSImage] = [:]
  @State private var drawer: BrowserDrawer?
  @State private var servers: ServerSuggestions
  @FocusState private var editingAddress: Bool

  init(
    page: BrowserPage, context: ScratchContext, preview: NSImage? = nil, drawer: BrowserDrawer? = nil,
    servers: ServerSuggestions? = nil
  ) {
    self.page = page
    self.context = context
    self.preview = preview
    _drawer = State(initialValue: drawer)
    _servers = State(initialValue: servers ?? ServerSuggestions())
  }

  var body: some View {
    VStack(spacing: 0) {
      BrowserBar(page: page, context: context)
      BrowserToolbar(page: page, servers: servers, open: openServer, submitted: focusPage, editing: $editingAddress)
        .onChange(of: page.takeOverPending) { _, pending in
          // Keys must not reach the page while the agent's last action finishes.
          if pending { releasePageKeyboard() }
        }
      Hairline()
      ZStack(alignment: .top) {
        let shownPreview = preview ?? Self.snapshotPreviews[page.id]
        if let shownPreview {
          // An overlay so the image can never size the pane; an empty web view is white too.
          PagePlacement(size: page.pageSize) { _ in
            Color.white.overlay(alignment: .top) { Image(nsImage: shownPreview).resizable().aspectRatio(contentMode: .fit) }
              .clipped()
          }
        } else {
          WebViewHost(webView: page.webView, pageSize: page.pageSize)
        }
        PagePlacement(size: page.pageSize) { scale in
          BrowserActionOverlay(highlight: page.actionHighlight?.scaled(by: scale))
        }
        .allowsHitTesting(false)
        if page.isPicking {
          PagePlacement(size: page.pageSize) { scale in
            ZStack {
              BrowserActionOverlay(highlight: page.pickTarget.map { .element($0.rect).scaled(by: scale) }, fades: false)
              PickerSurface(page: page, scale: scale) { model.insertElement(of: page, at: $0) }
            }
          }
        }
        if page.url == nil && !page.isLoading && shownPreview == nil {
          VStack(spacing: 6) {
            Image(systemName: "globe").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.textFaint)
            Text("Type an address above, or ask the agent to open a page")
              .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Theme.bg)
        }
        if let notice = page.notice {
          NoticeStrip(text: notice) { page.dismissNotice() }
        }
        if !servers.shown.isEmpty { LocalServerList(servers: servers, open: openServer) }
      }
      .overlay {
        // Block user input while `takeOverPending` so user and agent never act at once.
        if page.takeOverPending {
          Theme.bg.opacity(0.25).contentShape(Rectangle()).onTapGesture {}
            .overlay(Rectangle().strokeBorder(Theme.accent.opacity(0.5), style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
        } else if page.userInControl {
          Rectangle().strokeBorder(Theme.accent.opacity(0.85), lineWidth: 2).allowsHitTesting(false)
        }
      }
      if let drawer {
        Hairline()
        BrowserDrawerView(page: page, drawer: drawer) { self.drawer = nil }
      }
      Hairline()
      BrowserStatusLine(page: page, drawer: $drawer)
    }
    .background(Theme.bg)
    .background(BrowserKeys(active: context.takesShortcuts && !covered, perform: perform))
    .onChange(of: covered) { _, covered in
      // Zoom and Code view keep the other panes mounted, even their WebKit views.
      guard covered else { return }
      editingAddress = false
      servers.leave()
      page.setPicking(false)
      releasePageKeyboard()
    }
    .onDisappear {
      page.setPicking(false)
      servers.leave()
    }
  }

  private func perform(_ key: BrowserKeys.Key) {
    // The agent's last action is still running: as the toolbar, which is disabled meanwhile.
    guard !page.takeOverPending else { return }
    switch key {
    case .reload: page.userReload()
    case .back: page.userBack()
    case .forward: page.userForward()
    case .address:
      // Focusing the field selects its contents. If it already has the keyboard, select them
      // now: a delayed selectAll can replace a draft in another pane on the very next keystroke.
      if editingAddress, let editor = page.webView.window?.firstResponder as? NSTextView, editor.isFieldEditor {
        editor.selectAll(nil)
      } else {
        editingAddress = true
      }
    }
  }

  private func openServer(_ server: LocalServer) {
    page.userOpen(server.address)
    editingAddress = false
    servers.leave()
    focusPage()
  }

  /// As a browser does once an address is entered, which also keeps its shortcuts at hand.
  private func focusPage() {
    guard !covered, !page.takeOverPending, let window = page.webView.window, window.attachedSheet == nil else { return }
    window.makeFirstResponder(page.webView)
  }

  private func releasePageKeyboard() {
    guard let window = page.webView.window, let responder = window.firstResponder as? NSView,
      responder.isDescendant(of: page.webView) else { return }
    window.makeFirstResponder(nil)
  }
}

/// Local servers suggested when the address field is focused and empty; probed on focus, never polled.
@MainActor
@Observable
final class ServerSuggestions {
  private(set) var shown: [LocalServer] = []
  private(set) var selected: LocalServer?
  /// A row is being pressed. Losing the focus then mustn't take the row away before the click ends.
  @ObservationIgnored private var pressing = false
  @ObservationIgnored private var focused = false
  @ObservationIgnored private var offering = false
  @ObservationIgnored private var dismissed = false
  @ObservationIgnored private var found: [LocalServer]?
  @ObservationIgnored private var lookup: Task<Void, Never>?
  /// Isolated runs never read this Mac's real servers: a check says what is listening instead.
  @ObservationIgnored private let find: (@Sendable (String) -> [LocalServer])?

  init() {
    if Snapshots.isIsolatedRun { find = nil } else { find = { LocalServers.find(for: $0) } }
  }

  init(find: @escaping @Sendable (String) -> [LocalServer]) { self.find = find }

  /// Design snapshots show a list without a focused field.
  init(showing servers: [LocalServer]) {
    find = nil
    shown = servers
    selected = servers.first
  }

  func field(focused: Bool, empty: Bool, folder: String) {
    if focused, !self.focused { dismissed = false }
    if !focused { forget() }
    self.focused = focused
    offering = focused && empty
    guard offering, !dismissed else {
      if !pressing { hide() }
      return
    }
    if let found { shown = found } else if lookup == nil, let find {
      lookup = Task { [weak self] in
        let search = Task.detached(priority: .userInitiated) { find(folder) }
        let found = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        guard let self, !Task.isCancelled else { return }
        self.lookup = nil
        self.found = found
        if self.offering, !self.dismissed { self.shown = found }
      }
    }
  }

  func press(_ down: Bool) {
    pressing = down
    if !down, !focused { hide() }
  }

  /// Arrow keys. False when there is no list, so the field keeps the key.
  func move(_ step: Int) -> Bool {
    guard !shown.isEmpty else { return false }
    let at = selected.flatMap(shown.firstIndex(of:))
    selected = shown[at.map { min(max($0 + step, 0), shown.count - 1) } ?? (step > 0 ? 0 : shown.count - 1)]
    return true
  }

  /// Esc: stays closed until the field is focused again.
  func dismiss() -> Bool {
    guard !shown.isEmpty else { return false }
    dismissed = true
    hide()
    return true
  }

  func leave() {
    pressing = false
    forget()
    hide()
  }

  private func forget() {
    lookup?.cancel()
    lookup = nil
    found = nil
  }

  private func hide() {
    if !shown.isEmpty { shown = [] }
    if selected != nil { selected = nil }
  }
}

private struct LocalServerList: View {
  let servers: ServerSuggestions
  let open: (LocalServer) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Listening on this Mac")
        .font(Theme.ui(10.5)).foregroundStyle(Theme.textFaint)
        .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 3)
      ForEach(servers.shown) { server in
        Button { open(server) } label: {
          HStack(spacing: 8) {
            Text(server.address).font(Theme.mono(11)).foregroundStyle(Theme.text)
            Text(server.process).font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
            Spacer(minLength: 8)
            if server.inCheckout {
              Text("This checkout").font(Theme.ui(10.5, .medium)).foregroundStyle(Theme.accent)
            }
          }
          .padding(.horizontal, 10)
          .frame(height: 24)
          .background(server == servers.selected ? Theme.accent.opacity(0.18) : .clear)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
          .onChanged { _ in servers.press(true) }
          .onEnded { _ in servers.press(false) })
        .accessibilityLabel("Open \(server.address), \(server.process)" + (server.inCheckout ? ", started in this checkout" : ""))
        .accessibilityAddTraits(server == servers.selected ? .isSelected : [])
        .help(server.directory.map { "Started in \(($0 as NSString).abbreviatingWithTildeInPath)" } ?? "")
      }
    }
    .padding(.bottom, 5)
    .outlined(Theme.raised, radius: Theme.radius)
    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    .frame(maxWidth: 380)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 4)
    .padding(.leading, 84)  // under the address field
    .padding(.trailing, 8)
  }
}

/// ⌘R, ⌘L, ⌘[ and ⌘] while this is the active pane and the keyboard is in it (the page or the
/// address): a field elsewhere keeps its keys. A monitor rather than SwiftUI shortcuts, so it wins
/// over a subagent's ⌘[ in another pane.
struct BrowserKeys: NSViewRepresentable {
  enum Key: String { case reload = "r", address = "l", back = "[", forward = "]" }

  @Environment(AppModel.self) private var model
  let active: Bool
  let perform: (Key) -> Void

  func makeNSView(context: Context) -> Monitor { Monitor() }
  func updateNSView(_ view: Monitor, context: Context) {
    view.active = active
    view.model = model
    view.perform = perform
  }

  final class Monitor: EventMonitorView {
    var active = false
    weak var model: AppModel?
    var perform: (Key) -> Void = { _ in }
    override var observed: NSEvent.EventTypeMask { .keyDown }

    override func observe(_ event: NSEvent) -> NSEvent? {
      guard active, event.window === window, !isHiddenOrHasHiddenAncestor,
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
        let key = event.charactersIgnoringModifiers.flatMap({ Key(rawValue: $0.lowercased()) }),
        let window, let model, model.showingWorkspace, !model.codeHidesPanes, !model.showPalette, model.peek == nil,
        window.attachedSheet == nil, let focused = FocusedRect.of(window), FocusedRect.contains(self, focused)
      else { return event }
      perform(key)
      return nil
    }
  }
}

/// Captures pointer/Esc during element picking; forwards only scroll events to the page.
private struct PickerSurface: NSViewRepresentable {
  let page: BrowserPage
  let scale: CGFloat
  let pick: (CGPoint) -> Void

  func makeNSView(context: Context) -> BrowserPickerView { BrowserPickerView() }

  func updateNSView(_ view: BrowserPickerView, context: Context) {
    let page = page, pick = pick, scale = scale
    func inPage(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / scale, y: p.y / scale) }
    view.onMove = { page.pickHover(at: $0.map(inPage)) }
    view.onPick = { pick(inPage($0)) }
    view.onCancel = { page.setPicking(false) }
    view.onScroll = { page.webView.scrollWheel(with: $0) }
  }
}

final class BrowserPickerView: NSView {
  var onMove: (CGPoint?) -> Void = { _ in }
  var onPick: (CGPoint) -> Void = { _ in }
  var onCancel: () -> Void = {}
  var onScroll: (NSEvent) -> Void = { _ in }

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard let window else { return }
    window.makeFirstResponder(self)  // the user just pressed the toolbar's button: Esc is for this
    NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
      .announcement: Self.instructions, .priority: NSAccessibilityPriorityLevel.high.rawValue,
    ])
  }

  static let instructions = "Click an element to add it to the message. Esc cancels."
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .group }
  override func accessibilityLabel() -> String? { "Element picker" }
  override func accessibilityHelp() -> String? { Self.instructions }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
  }

  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

  private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

  override func mouseMoved(with event: NSEvent) { onMove(point(event)) }
  override func mouseDragged(with event: NSEvent) { onMove(point(event)) }
  override func mouseExited(with event: NSEvent) { onMove(nil) }
  override func mouseDown(with event: NSEvent) {}
  override func rightMouseDown(with event: NSEvent) {}
  override func otherMouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {
    let p = point(event)
    if bounds.contains(p) { onPick(p) }
  }
  override func scrollWheel(with event: NSEvent) {
    onScroll(event)
    onMove(point(event))
  }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { onCancel() } else { super.keyDown(with: event) }
  }
  override func cancelOperation(_ sender: Any?) { onCancel() }
}

private struct PagePlacement<Content: View>: View {
  let size: BrowserPageSize
  @ViewBuilder let content: (CGFloat) -> Content

  var body: some View {
    GeometryReader { pane in
      let placement = size.placement(in: pane.size)
      content(placement.scale)
        .frame(width: placement.frame.width, height: placement.frame.height)
        .offset(x: placement.frame.minX, y: placement.frame.minY)
    }
  }
}

private struct BrowserActionOverlay: View {
  let highlight: BrowserActionHighlight?
  /// The picker's outline follows the pointer, so it doesn't fade out behind it.
  var fades = true

  var body: some View {
    Color.clear.overlay(alignment: .topLeading) {
      switch highlight {
      case .click(let point):
        Circle()
          .fill(Theme.accent.opacity(0.22))
          .overlay(Circle().strokeBorder(.white, lineWidth: 4))
          .overlay(Circle().strokeBorder(Theme.accent, lineWidth: 2))
          .frame(width: 28, height: 28)
          .shadow(color: .black.opacity(0.35), radius: 2)
          .position(point)
      case .element(let rect):
        RoundedRectangle(cornerRadius: 4)
          .strokeBorder(Theme.accent, lineWidth: 2)
          .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
          .frame(width: rect.width, height: rect.height)
          .position(x: rect.midX, y: rect.midY)
      case nil:
        EmptyView()
      }
    }
    .animation(fades && highlight == nil ? .easeOut(duration: 0.35) : nil, value: highlight)
    .clipped()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

private struct BrowserBar: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let context: ScratchContext

  var body: some View {
    ScratchBar(
      id: page.id, symbol: "globe", title: page.title.isEmpty ? page.url?.host ?? "Browser" : page.title,
      context: context,
      actions: [
        PaneBarAction(symbol: "eye.slash", help: "Hide the pane and keep the browser open") {
          model.removeFromWorkspace(page.id)
        },
        PaneBarAction(symbol: "xmark", help: "Close the browser") { model.closeBrowser(page) },
      ]
    ) {
      HStack(spacing: 4) {
        AgentLogo(agent: page.thread.agent, size: 10).frame(width: 12, height: 12).opacity(0.85)
        Text(page.thread.title)
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.tail)
      }
      .help("The browser of “\(page.thread.title)”")
    } controls: {
    }
  }
}

private struct BrowserToolbar: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let servers: ServerSuggestions
  let open: (LocalServer) -> Void
  /// A typed address was opened.
  let submitted: () -> Void
  var editing: FocusState<Bool>.Binding
  @State private var address = ""
  /// Narrow-pane mode (<460pt): drops Take Over label and moves Open-in-Browser to size menu.
  @State private var compact = false

  var body: some View {
    HStack(spacing: 4) {
      let held = page.takeOverPending
      navButton("chevron.left", help: "Back (⌘[)", enabled: page.canGoBack && !held) { page.userBack() }
      navButton("chevron.right", help: "Forward (⌘])", enabled: page.canGoForward && !held) { page.userForward() }
      navButton(page.isLoading ? "xmark" : "arrow.clockwise", help: page.isLoading ? "Stop (⌘R)" : "Reload (⌘R)",
                enabled: (page.url != nil || page.failedURL != nil) && !held) { page.userReload() }
      HStack(spacing: 5) {
        // No lock for an address that never loaded.
        Image(systemName: page.failedURL == nil && page.url?.scheme == "https" ? "lock.fill" : "network")
          .font(.system(size: 9)).foregroundStyle(Theme.textFaint)
        TextField(page.allowExternal ? "Address or localhost:3000" : "Local address, e.g. localhost:3000", text: $address)
          .textFieldStyle(.plain)
          .font(Theme.mono(11))
          .foregroundStyle(shortAddress == nil ? Theme.text : .clear)
          .focused(editing)
          .disabled(held)
          .help("Address (⌘L)")
          // Drawn over the field, which keeps the full URL to edit and copy. A click focuses the
          // field from code, which selects the whole address, as browsers do.
          .overlay(alignment: .leading) {
            if let shortAddress {
              Text(shortAddress)
                .font(Theme.mono(11)).foregroundStyle(Theme.text).lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { if !held { editing.wrappedValue = true } }
                .help("Address (⌘L)")
                .accessibilityHidden(true)
            }
          }
          .onSubmit {
            if let server = servers.selected { return open(server) }
            guard !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            page.userOpen(address)
            editing.wrappedValue = false
            submitted()
          }
          .onKeyPress(.downArrow) { servers.move(1) ? .handled : .ignored }
          .onKeyPress(.upArrow) { servers.move(-1) ? .handled : .ignored }
          .onKeyPress(.escape) { servers.dismiss() ? .handled : .ignored }
        if page.isLoading { ProgressView().controlSize(.mini).scaleEffect(0.8) }
        if let url = page.browserURL, !compact {
          Button { NSWorkspace.shared.open(url) } label: {
            Image(systemName: "arrow.up.forward.square").font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
              .frame(width: 16, height: 20).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("Open in your default browser")
          .accessibilityLabel("Open in your default browser")
        }
      }
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity)  // an empty field would otherwise shrink to its placeholder
      .frame(height: 22)
      .outlined(Theme.raised, stroke: editing.wrappedValue ? Theme.accent.opacity(0.7) : Theme.border, radius: Theme.radius)

      PageSizeMenu(page: page, openInBrowser: compact)
      navButton("cursorarrow.rays", help: page.isPicking ? "Stop picking (Esc)" : "Pick an element to add to the thread's message",
                enabled: page.url != nil && !held, on: page.isPicking) { page.setPicking(!page.isPicking) }
      navButton("camera", help: "Attach a screenshot of this page to the thread's message", enabled: page.url != nil) {
        model.attachScreenshot(of: page)
      }
      TakeOverButton(page: page, compact: compact)
    }
    .padding(.horizontal, 6)
    .frame(height: 30)
    .background(Theme.sidebar)
    .onGeometryChange(for: Bool.self) { $0.size.width < 460 } action: { compact = $0 }
    .onAppear {
      address = shownAddress
      focusIfAsked()
    }
    .onChange(of: editing.wrappedValue) { _, _ in updateServers() }
    .onChange(of: address.isEmpty) { _, _ in updateServers() }
    .onChange(of: model.browserAddressFocus) { _, _ in focusIfAsked() }
    .onChange(of: shownAddress) { _, shown in if !editing.wrappedValue { address = shown } }
  }

  private var shownAddress: String { (page.failedURL ?? page.url)?.absoluteString ?? "" }

  /// Without `http://`, so a narrow pane still shows the port and path. Nil while the field is
  /// being edited or holds something typed.
  private var shortAddress: String? {
    guard !editing.wrappedValue, address == shownAddress, address.hasPrefix("http://") else { return nil }
    return String(address.dropFirst("http://".count))
  }

  /// A docking request can outlive its selection. Consume it only for the pane just opened.
  private func focusIfAsked() {
    guard model.browserAddressFocus == page.id else { return }
    // The text field isn't attached during onAppear. Give it a turn to mount, then
    // recheck the actual pane and responder so a newer click or shortcut wins.
    let previous = (page.webView.window ?? model.mainWindow)?.firstResponder
    DispatchQueue.main.async {
      guard model.browserAddressFocus == page.id else { return }
      model.browserAddressFocus = nil
      guard model.workspace.active == page.id, model.paneAcceptsInput(page.id),
        !page.takeOverPending, let window = page.webView.window, window.attachedSheet == nil
      else { return }
      if let responder = window.firstResponder, responder !== window, responder !== previous,
        responder !== page.webView { return }
      editing.wrappedValue = true
    }
  }

  private func updateServers() {
    servers.field(focused: editing.wrappedValue, empty: address.isEmpty, folder: page.thread.cwd)
  }

  private func navButton(_ symbol: String, help: String, enabled: Bool, on: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(on ? Theme.accent : enabled ? Theme.textDim : Theme.textFaint)
        .frame(width: 22, height: 22)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .help(help)
    .accessibilityLabel(help)
  }
}

/// Viewport size picker; includes any non-preset size set by `browser_resize` while active.
private struct PageSizeMenu: View {
  let page: BrowserPage
  let openInBrowser: Bool

  var body: some View {
    let current = page.pageSize
    Menu {
      Picker("Page Size", selection: Binding(get: { page.pageSize }, set: { page.setPageSize($0) })) {
        ForEach(BrowserPageSize.presets + (BrowserPageSize.presets.contains(current) ? [] : [current]), id: \.self) { size in
          Text(size.name.capitalized + (size.dimensions.map { "  \($0)" } ?? "")).tag(size)
        }
      }
      .pickerStyle(.inline)
      if openInBrowser, let url = page.browserURL {
        Button("Open in Default Browser") { NSWorkspace.shared.open(url) }
      }
    } label: {
      Image(systemName: Self.symbol(current))
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(current == .fit ? Theme.textDim : Theme.accent)
        .frame(width: 22, height: 22)
        .contentShape(Rectangle())
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .disabled(page.takeOverPending)
    .help("Page size: " + current.name.capitalized + (current.dimensions.map { ", \($0)" } ?? ""))
    .accessibilityLabel("Page size")
    .accessibilityValue(current.name.capitalized + (current.dimensions.map { ", \($0)" } ?? ""))
  }

  private static func symbol(_ size: BrowserPageSize) -> String {
    switch size {
    case .fit: return "macbook.and.iphone"
    case .phone: return "iphone"
    case .tablet: return "ipad"
    case .desktop: return "desktopcomputer"
    case .custom: return "aspectratio"
    }
  }
}

private struct TakeOverButton: View {
  let page: BrowserPage
  var compact = false

  var body: some View {
    Button {
      page.userInControl.toggle()
    } label: {
      HStack(spacing: 4) {
        Image(systemName: page.userInControl ? "hand.raised.slash" : "hand.raised")
          .font(.system(size: 9.5, weight: .semibold))
        if !compact { Text(title).font(Theme.ui(11, .medium)).fixedSize() }
      }
      .foregroundStyle(page.userInControl ? Theme.bg : Theme.textDim)
      .padding(.horizontal, 8)
      .frame(height: 22)
      .outlined(page.userInControl ? Theme.accent : Theme.raised, stroke: page.userInControl ? .clear : Theme.border, radius: Theme.radius)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(page.userInControl
      ? "Let the agent drive the browser again"
      : "Pause the agent's actions in this browser so you can use it yourself")
    .accessibilityLabel(title)
  }

  private var title: String { page.userInControl ? "Hand back" : "Take over" }
}

enum BrowserDrawer {
  case console, activity
}

private struct BrowserDrawerView: View {
  let page: BrowserPage
  let drawer: BrowserDrawer
  let close: () -> Void

  var body: some View {
    Group {
      switch drawer {
      case .console: BrowserConsoleList(page: page, close: close)
      case .activity: BrowserActivityList(page: page, close: close)
      }
    }
    .frame(height: 170)
    .background(Theme.bg)
  }
}

private struct BrowserDrawerHeader<Leading: View, Actions: View>: View {
  let close: () -> Void
  @ViewBuilder let leading: Leading
  @ViewBuilder let actions: Actions

  var body: some View {
    HStack(spacing: 8) {
      leading
      Spacer(minLength: 6)
      actions
        .lineLimit(1).fixedSize()
        .buttonStyle(.plain)
        .font(Theme.ui(11))
        .foregroundStyle(Theme.textDim)
      Button(action: close) {
        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
          .frame(width: 18, height: 18).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Close the list")
      .accessibilityLabel("Close the list")
    }
    .padding(.leading, 10).padding(.trailing, 6)
    .frame(height: 28)
    .background(Theme.sidebar)
  }
}

/// Fixed-height rows so `LazyVStack` is safe; full text is in the tooltip and Copy menu.
private struct BrowserConsoleList: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let close: () -> Void
  @State private var filter = BrowserLogFilter.all
  @State private var compact = false

  var body: some View {
    let lines = page.logBook.lines(filter)
    VStack(spacing: 0) {
      BrowserDrawerHeader(close: close) {
        Picker("Show", selection: $filter) {
          ForEach(BrowserLogFilter.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
      } actions: {
        if page.logBook.isIncomplete(filter) {
          Image(systemName: "ellipsis.circle").foregroundStyle(Theme.amber)
            .help("The page sent too many messages at once, so some are missing")
            .accessibilityLabel("Some messages are missing")
        }
        Button(compact ? "Insert" : "Insert into Chat") { model.sendConsole(of: page, filter: filter) }
          .disabled(lines.isEmpty)
          .help("Insert what is listed into the thread's message")
        Button("Clear") { page.clearLog(filter) }
          .disabled(lines.isEmpty)
          .help("Clear what is listed, for the agent too")
      }
      .onGeometryChange(for: Bool.self) { $0.size.width < 430 } action: { compact = $0 }
      if lines.isEmpty {
        Text(filter == .network ? "No requests" : filter == .errors ? "No errors" : "No messages")
          .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(lines) { line in
              BrowserDrawerRow(date: line.date, text: line.text) {
                Text(line.level)
                  .font(Theme.mono(10))
                  .foregroundStyle(line.isError ? Theme.red : line.level == "warn" ? Theme.amber : Theme.textFaint)
                  .frame(width: 66, alignment: .leading)
              }
            }
          }
          .padding(.vertical, 3)
        }
        .defaultScrollAnchor(.bottom)
      }
    }
  }
}

private struct BrowserActivityList: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let close: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      BrowserDrawerHeader(close: close) {
        Text("Recent actions by \(model.config.agent(page.thread.agent)?.name ?? page.thread.agent)")
          .font(Theme.ui(11, .medium)).foregroundStyle(Theme.textDim).lineLimit(1)
      } actions: {
      }
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(page.activityLog.entries) { entry in
            BrowserDrawerRow(date: entry.date, text: Self.text(entry)) {
              switch entry.state {
              case .running: Circle().fill(Theme.accent).frame(width: 6, height: 6).frame(width: 12).accessibilityLabel("Running")
              case .done: mark("checkmark", Theme.textFaint, "Done")
              case .failed: mark("xmark", Theme.red, "Failed")
              }
            }
          }
        }
        .padding(.vertical, 3)
      }
      .defaultScrollAnchor(.bottom)
    }
  }

  private func mark(_ symbol: String, _ color: Color, _ label: String) -> some View {
    Image(systemName: symbol).font(.system(size: 8.5, weight: .bold)).foregroundStyle(color).frame(width: 12)
      .accessibilityLabel(label)
  }

  private static func text(_ entry: BrowserActivity) -> String {
    if case .failed(let reason) = entry.state { return "\(entry.text): \(reason)" }
    return entry.text
  }
}

private struct BrowserDrawerRow<Mark: View>: View {
  let date: Date
  let text: String
  @ViewBuilder let mark: Mark

  var body: some View {
    HStack(spacing: 8) {
      Text(BrowserClock.time(date).prefix(8)).font(Theme.mono(10)).foregroundStyle(Theme.textFaint)
      mark
      Text(text.split(separator: "\n", maxSplits: 1).first ?? "")
        .font(Theme.mono(10.5)).foregroundStyle(Theme.textDim)
        .lineLimit(1).truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 10)
    .frame(height: 19)
    .contentShape(Rectangle())
    .help(text)
    .contextMenu {
      Button("Copy") { NSPasteboard.copyText(text) }
    }
  }
}

private struct BrowserStatusLine: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  @Binding var drawer: BrowserDrawer?

  var body: some View {
    let errors = page.logBook.errorCount, messages = page.logBook.lineCount
    HStack(spacing: 6) {
      if page.activityLog.entries.isEmpty || page.isPicking {
        doing
      } else {
        drawerButton(.activity, title: "recent actions") { doing }
          .accessibilityLabel("Recent actions. \(status())")
          .accessibilityHint("Lists the agent's recent actions")
      }
      Spacer(minLength: 6)
      if errors > 0 {
        Button { model.sendConsole(of: page) } label: {
          Image(systemName: "text.insert").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textDim)
            .frame(width: 18, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Insert the errors into the thread's message")
        .accessibilityLabel("Insert \(errors) console error\(errors == 1 ? "" : "s") into the thread's message")
      }
      if !page.logBook.isEmpty {
        drawerButton(.console, title: "the console") {
          HStack(spacing: 3) {
            if errors == 0 {
              Text(messages > 0 ? "\(messages) message\(messages == 1 ? "" : "s")" : "Console").font(Theme.ui(10.5))
            } else {
              Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
              Text("\(errors) console error\(errors == 1 ? "" : "s")").font(Theme.ui(10.5))
            }
          }
          .foregroundStyle(errors == 0 ? Theme.textMuted : Theme.amber)
          .fixedSize()
        }
        .accessibilityHint("Lists the page's console messages and requests")
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 24)
    .background(page.userInControl ? Theme.accent.opacity(0.12) : Theme.sidebar)
  }

  private func drawerButton(_ target: BrowserDrawer, title: String, @ViewBuilder label: () -> some View) -> some View {
    let open = drawer == target
    return Button { drawer = open ? nil : target } label: {
      HStack(spacing: 4) {
        label()
        Image(systemName: open ? "chevron.down" : "chevron.up")
          .font(.system(size: 8, weight: .semibold))
          .foregroundStyle(open ? Theme.accent : Theme.textMuted)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, 5).frame(height: 20)
      .background(open ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help((open ? "Hide " : "Show ") + title)
    .accessibilityValue(open ? "Expanded" : "Collapsed")
  }

  private func status(compact: Bool = false) -> String {
    if page.takeOverPending {
      return "Taking over once \(agentName) finishes \(page.activity?.text.lowercased() ?? "its current action")…"
    }
    if page.isPicking { return page.pickTarget?.description ?? BrowserPickerView.instructions }
    if page.userInControl { return "You're driving. The agent's actions are paused until you hand it back." }
    if let activity = page.activity {
      return (compact ? "" : agentName + ": ") + activity.text + (activity.failed ? " (failed)" : "")
    }
    return (model.config.browserEnabled ? "\(agentName) can drive this browser too." : "Agents' browser tools are off in Settings.")
      + (page.allowExternal ? "" : " Only local addresses open.")
  }

  private var doing: some View {
    HStack(spacing: 6) {
      if page.takeOverPending {
        ProgressView().controlSize(.mini).scaleEffect(0.7)
      } else if page.isPicking {
        Image(systemName: "cursorarrow.rays").font(.system(size: 9)).foregroundStyle(Theme.accent)
      } else if page.userInControl {
        Image(systemName: "hand.raised.fill").font(.system(size: 9)).foregroundStyle(Theme.accent)
      } else if let activity = page.activity {
        Circle()
          .fill(activity.failed ? Theme.red : page.busy ? Theme.accent : Theme.textFaint)
          .frame(width: 6, height: 6)
          .opacity(page.busy ? 1 : 0.8)
      }
      ViewThatFits(in: .horizontal) {
        Text(status()).fixedSize()
        Text(status(compact: true)).lineLimit(1)
      }
      .font(Theme.ui(11))
      .foregroundStyle(page.takeOverPending || page.isPicking || page.userInControl
        ? Theme.textDim : page.busy ? Theme.text : Theme.textMuted)
    }
  }

  private var agentName: String { model.config.agent(page.thread.agent)?.name ?? page.thread.agent }
}

private struct NoticeStrip: View {
  let text: String
  let dismiss: () -> Void

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10))
      Text(text).font(Theme.ui(11)).lineLimit(2)
      Spacer(minLength: 0)
      Button(action: dismiss) {
        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
          .frame(width: 18, height: 18).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Dismiss")
      .accessibilityLabel("Dismiss")
    }
    .foregroundStyle(Theme.text)
    .padding(.horizontal, 10).padding(.vertical, 6)
    .background(Theme.amber.opacity(0.22))
    .background(Theme.bg)
  }
}

/// Hosts the page's single `WKWebView`; dismantling detaches it so it keeps running offscreen.
private struct WebViewHost: NSViewRepresentable {
  let webView: WKWebView
  let pageSize: BrowserPageSize

  func makeNSView(context: Context) -> BrowserStage { BrowserStage() }

  func updateNSView(_ stage: BrowserStage, context: Context) { stage.show(webView, at: pageSize) }

  static func dismantleNSView(_ stage: BrowserStage, coordinator: ()) { stage.clear() }
}

/// Scales the web view via `bounds` so AppKit maps pointer events and WebKit popups to page
/// coordinates while screenshots still capture at full page size.
final class BrowserStage: NSView {
  private let scaler = NSView()
  private var pageSize = BrowserPageSize.fit

  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    addSubview(scaler)
  }

  required init?(coder: NSCoder) { nil }

  func show(_ webView: WKWebView, at size: BrowserPageSize) {
    pageSize = size
    if webView.superview !== scaler {
      clear()
      webView.removeFromSuperview()
      webView.autoresizingMask = [.width, .height]
      place()
      webView.frame = scaler.bounds
      scaler.addSubview(webView)
    } else {
      place()
    }
  }

  func clear() {
    for view in scaler.subviews { view.removeFromSuperview() }
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    place()
  }

  private func place() {
    let placement = pageSize.placement(in: bounds.size)
    scaler.frame = placement.frame
    scaler.setBoundsSize(pageSize.size ?? placement.frame.size)
    for view in scaler.subviews { view.frame = scaler.bounds }
  }
}
