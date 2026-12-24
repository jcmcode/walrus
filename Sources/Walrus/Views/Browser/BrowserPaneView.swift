import AppKit
import SwiftUI
import WalrusBrowser
import WalrusCore
import WebKit

/// An agent's Walrus browser docked in the workspace: the live page, what the agent is doing
/// to it, and controls to navigate, take over (pausing the agent's actions) or close it.
struct BrowserPaneView: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let context: ScratchContext
  /// Design snapshots can't capture a live WKWebView, so they show a rendered image instead.
  var preview: NSImage? = nil
  /// Images for panes the snapshot workspace builds itself, by page id.
  static var snapshotPreviews: [UUID: NSImage] = [:]
  @State private var drawer: BrowserDrawer?
  /// Local servers to offer while the address field is focused and empty; nil when it isn't.
  @State private var servers: [LocalServer]?
  @FocusState private var editingAddress: Bool

  init(
    page: BrowserPage, context: ScratchContext, preview: NSImage? = nil, drawer: BrowserDrawer? = nil,
    servers: [LocalServer]? = nil
  ) {
    self.page = page
    self.context = context
    self.preview = preview
    _drawer = State(initialValue: drawer)
    _servers = State(initialValue: servers)
  }

  var body: some View {
    VStack(spacing: 0) {
      BrowserBar(page: page, context: context)
      BrowserToolbar(page: page, servers: $servers, editing: $editingAddress)
        .onChange(of: page.takeOverPending) { _, pending in
          // Keys must not reach the page while the agent's last action finishes.
          guard pending, let window = page.webView.window, let responder = window.firstResponder as? NSView,
            responder.isDescendant(of: page.webView) else { return }
          window.makeFirstResponder(nil)
        }
      Hairline()
      ZStack(alignment: .top) {
        if let preview = preview ?? Self.snapshotPreviews[page.id] {
          // An overlay so the image can never size the pane; an empty web view is white too.
          PagePlacement(size: page.pageSize) { _ in
            Color.white.overlay(alignment: .top) { Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit) }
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
        if page.url == nil && !page.isLoading && preview == nil && Self.snapshotPreviews[page.id] == nil {
          VStack(spacing: 6) {
            Image(systemName: "globe").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.textFaint)
            Text("Type an address above, or ask the agent to open a page")
              .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Theme.bg)
        }
        if let notice = page.notice {
          NoticeStrip(text: notice)
        }
        if let servers, !servers.isEmpty {
          LocalServerList(servers: servers) {
            page.userOpen($0.address)
            editingAddress = false
            self.servers = nil
          }
        }
      }
      .overlay {
        // While the user drives, an accent frame marks the page as theirs. Until the agent's
        // running action ends, the page holds their input so the two never act at once.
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
    .onDisappear { page.setPicking(false) }
  }
}

/// Local ports that are listening, under the empty address field. The chat's own come first.
private struct LocalServerList: View {
  let servers: [LocalServer]
  let open: (LocalServer) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Listening on this Mac")
        .font(Theme.ui(10.5)).foregroundStyle(Theme.textFaint)
        .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 3)
      ForEach(servers) { server in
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
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(server.directory.map { "Started in \(($0 as NSString).abbreviatingWithTildeInPath)" } ?? "")
      }
    }
    .padding(.bottom, 5)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    .frame(maxWidth: 380)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 4)
    .padding(.leading, 84)  // under the address field
    .padding(.trailing, 8)
  }
}

/// Takes the pointer and Esc while the user picks an element. Nothing goes on to the page but
/// scrolling, so they can reach what is off screen.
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
    window?.makeFirstResponder(self)  // the user just pressed the toolbar's button: Esc is for this
  }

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

/// Puts `content` exactly over the page as the pane shows it, telling it the page's scale.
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

/// Title bar: a scratch pane's, naming the page's thread and hiding the pane instead of popping it out.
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

/// Back, forward, reload, the address, and the take-over toggle.
private struct BrowserToolbar: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  @Binding var servers: [LocalServer]?
  var editing: FocusState<Bool>.Binding
  @State private var address = ""
  @State private var lookup: Task<Void, Never>?

  var body: some View {
    HStack(spacing: 4) {
      let held = page.takeOverPending  // the agent's last action is still finishing
      navButton("chevron.left", help: "Back", enabled: page.canGoBack && !held) { page.userBack() }
      navButton("chevron.right", help: "Forward", enabled: page.canGoForward && !held) { page.userForward() }
      navButton(page.isLoading ? "xmark" : "arrow.clockwise", help: page.isLoading ? "Stop" : "Reload",
                enabled: page.url != nil && !held) { page.userReload() }
      HStack(spacing: 5) {
        Image(systemName: page.url?.scheme == "https" ? "lock.fill" : "network")
          .font(.system(size: 9)).foregroundStyle(Theme.textFaint)
        TextField(page.allowExternal ? "Address or localhost:3000" : "Local address, e.g. localhost:3000", text: $address)
          .textFieldStyle(.plain)
          .font(Theme.mono(11))
          .foregroundStyle(Theme.text)
          .focused(editing)
          .disabled(held)
          .onSubmit { page.userOpen(address); editing.wrappedValue = false }
        if page.isLoading { ProgressView().controlSize(.mini).scaleEffect(0.8) }
        if let url = page.url, url.scheme == "http" || url.scheme == "https" {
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
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(editing.wrappedValue ? Theme.accent.opacity(0.7) : Theme.border))

      PageSizeMenu(page: page)
      navButton("cursorarrow.rays", help: page.isPicking ? "Stop picking (Esc)" : "Pick an element to add to the thread's message",
                enabled: page.url != nil && !held, on: page.isPicking) { page.setPicking(!page.isPicking) }
      navButton("camera", help: "Attach a screenshot of this page to the thread's message", enabled: page.url != nil) {
        model.attachScreenshot(of: page)
      }
      TakeOverButton(page: page)
    }
    .padding(.horizontal, 6)
    .frame(height: 30)
    .background(Theme.sidebar)
    .onAppear {
      address = page.url?.absoluteString ?? ""
      focusIfAsked()
    }
    .onChange(of: editing.wrappedValue && address.isEmpty) { _, offering in offerServers(offering) }
    .onChange(of: model.browserAddressFocus) { _, _ in focusIfAsked() }
    .onChange(of: page.url) { _, url in if !editing.wrappedValue { address = url?.absoluteString ?? "" } }
  }

  /// The user opened this browser themselves: put them straight into the address field. The
  /// pane may appear a moment after the request (docking, then layout), hence the short delay.
  private func focusIfAsked() {
    guard model.browserAddressFocus == page.id else { return }
    model.browserAddressFocus = nil
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { editing.wrappedValue = true }
  }

  /// Looked up once when the empty field gets the focus, never on a timer, and dropped as soon
  /// as the user types or leaves.
  private func offerServers(_ offering: Bool) {
    lookup?.cancel()
    lookup = nil
    guard offering, !Snapshots.isIsolatedRun else {
      servers = nil
      return
    }
    let folder = page.thread.cwd
    lookup = Task {
      let found = await Task.detached(priority: .userInitiated) { LocalServers.find(for: folder) }.value
      if !Task.isCancelled { servers = found }
    }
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

/// The size the page is laid out at. The agent's `browser_resize` sets the same one, so a size
/// that isn't a preset is listed while it applies.
private struct PageSizeMenu: View {
  let page: BrowserPage

  var body: some View {
    let current = page.pageSize
    Menu {
      Picker("Page Size", selection: Binding(get: { page.pageSize }, set: { page.setPageSize($0) })) {
        ForEach(BrowserPageSize.presets + (BrowserPageSize.presets.contains(current) ? [] : [current]), id: \.self) { size in
          Text(size.name.capitalized + (size.dimensions.map { "  \($0)" } ?? "")).tag(size)
        }
      }
      .pickerStyle(.inline)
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

  var body: some View {
    Button {
      page.userInControl.toggle()
    } label: {
      HStack(spacing: 4) {
        Image(systemName: page.userInControl ? "hand.raised.slash" : "hand.raised")
          .font(.system(size: 9.5, weight: .semibold))
        Text(page.userInControl ? "Hand back" : "Take over").font(Theme.ui(11, .medium))
      }
      .foregroundStyle(page.userInControl ? Theme.bg : Theme.textDim)
      .padding(.horizontal, 8)
      .frame(height: 22)
      .background(page.userInControl ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(page.userInControl ? .clear : Theme.border))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(page.userInControl
      ? "Let the agent drive the browser again"
      : "Pause the agent's actions in this browser so you can use it yourself")
  }
}

/// The list the status line opens at the bottom of the pane.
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

/// A drawer's header: what it shows on the left, its actions and ✕ on the right.
private struct BrowserDrawerHeader<Leading: View, Actions: View>: View {
  let close: () -> Void
  @ViewBuilder let leading: Leading
  @ViewBuilder let actions: Actions

  var body: some View {
    HStack(spacing: 10) {
      leading
      Spacer(minLength: 6)
      actions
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

/// The page's console messages and requests. Rows have one fixed height, so the list can be
/// lazy; the whole text is in the tooltip and the copy menu.
private struct BrowserConsoleList: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let close: () -> Void
  @State private var filter = BrowserLogFilter.all

  var body: some View {
    let lines = page.logLines(filter)
    VStack(spacing: 0) {
      BrowserDrawerHeader(close: close) {
        Picker("Show", selection: $filter) {
          ForEach(BrowserLogFilter.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
      } actions: {
        Button("Insert into Chat") { model.sendConsole(of: page, filter: filter) }
          .disabled(lines.isEmpty)
          .help("Insert what is listed into the thread's message")
        Button("Clear") { page.clearLog() }
          .disabled(page.console.isEmpty && page.requests.isEmpty)
          .help("Clear the console and requests, for the agent too")
      }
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

/// What the agent did in this browser lately, and whether it worked.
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
      Button("Copy") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
      }
    }
  }
}

/// What the agent is doing (or that the user has the wheel), and the console at a glance.
private struct BrowserStatusLine: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  @Binding var drawer: BrowserDrawer?

  var body: some View {
    let errors = page.logLines(.errors)
    let messages = errors.isEmpty ? page.logLines(.all).count : 0
    HStack(spacing: 6) {
      if page.activityLog.entries.isEmpty || page.isPicking {
        doing
      } else {
        Button { drawer = drawer == .activity ? nil : .activity } label: { doing.contentShape(Rectangle()) }
          .buttonStyle(.plain)
          .help(drawer == .activity ? "Hide recent actions" : "Show recent actions")
      }
      Spacer(minLength: 6)
      if !errors.isEmpty {
        Button { model.sendConsole(of: page) } label: {
          Image(systemName: "text.insert").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textDim)
            .frame(width: 18, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Insert into the thread's message:\n" + errors.suffix(5).map(\.text).joined(separator: "\n"))
        .accessibilityLabel("Insert \(errors.count) console error\(errors.count == 1 ? "" : "s") into the thread's message")
      }
      if !errors.isEmpty || messages > 0 || !page.requests.isEmpty {
        Button { drawer = drawer == .console ? nil : .console } label: {
          HStack(spacing: 3) {
            if errors.isEmpty {
              Text(messages > 0 ? "\(messages) message\(messages == 1 ? "" : "s")" : "Console").font(Theme.ui(10.5))
            } else {
              Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
              Text("\(errors.count) console error\(errors.count == 1 ? "" : "s")").font(Theme.ui(10.5))
            }
          }
          .foregroundStyle(errors.isEmpty ? Theme.textMuted : Theme.amber)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(drawer == .console ? "Hide the console" : "Show the console")
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 24)
    .background(page.userInControl ? Theme.accent.opacity(0.12) : Theme.sidebar)
  }

  @ViewBuilder private var doing: some View {
    HStack(spacing: 6) {
      if page.takeOverPending {
        ProgressView().controlSize(.mini).scaleEffect(0.7)
        Text("Taking over once \(agentName) finishes \(page.activity?.text.lowercased() ?? "its current action")…")
          .font(Theme.ui(11)).foregroundStyle(Theme.textDim).lineLimit(1).truncationMode(.tail)
      } else if page.isPicking {
        Image(systemName: "cursorarrow.rays").font(.system(size: 9)).foregroundStyle(Theme.accent)
        Text(page.pickTarget?.description ?? "Click an element to add it to the message. Esc cancels.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textDim).lineLimit(1).truncationMode(.tail)
      } else if page.userInControl {
        Image(systemName: "hand.raised.fill").font(.system(size: 9)).foregroundStyle(Theme.accent)
        Text("You're driving. The agent's actions are paused until you hand it back.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textDim).lineLimit(1)
      } else if let activity = page.activity {
        Circle()
          .fill(activity.failed ? Theme.red : page.busy ? Theme.accent : Theme.textFaint)
          .frame(width: 6, height: 6)
          .opacity(page.busy ? 1 : 0.8)
        Text(agentName + ": " + activity.text + (activity.failed ? " (failed)" : ""))
          .font(Theme.ui(11)).foregroundStyle(page.busy ? Theme.text : Theme.textMuted)
          .lineLimit(1).truncationMode(.tail)
      } else {
        Text((model.config.browserEnabled ? "\(agentName) can drive this browser too." : "Agents' browser tools are off in Settings.")
          + (page.allowExternal ? "" : " Only local addresses open."))
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
    }
  }

  private var agentName: String { model.config.agent(page.thread.agent)?.name ?? page.thread.agent }
}

private struct NoticeStrip: View {
  let text: String

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10))
      Text(text).font(Theme.ui(11)).lineLimit(2)
      Spacer(minLength: 0)
    }
    .foregroundStyle(Theme.text)
    .padding(.horizontal, 10).padding(.vertical, 6)
    .background(Theme.amber.opacity(0.22))
    .background(Theme.bg)
  }
}

/// Hosts the page's one WKWebView. A pane that goes away (project switch, close) hands it
/// back to offscreen life, where it keeps loading and answering the agent.
private struct WebViewHost: NSViewRepresentable {
  let webView: WKWebView
  let pageSize: BrowserPageSize

  func makeNSView(context: Context) -> BrowserStage { BrowserStage() }

  func updateNSView(_ stage: BrowserStage, context: Context) { stage.show(webView, at: pageSize) }

  static func dismantleNSView(_ stage: BrowserStage, coordinator: ()) { stage.clear() }
}

/// Lays the web view out at the page's size and scales it down to fit. The scaling is a view's
/// bounds, so AppKit converts pointer events and WebKit's own popups to page coordinates, and
/// the web view still captures at full size.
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
