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

  private var active: Bool {
    if case .pane(let a, _, _) = context { return a }
    return true
  }

  var body: some View {
    VStack(spacing: 0) {
      BrowserBar(page: page, context: context, active: active)
      BrowserToolbar(page: page)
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
          Color.white.overlay(alignment: .top) { Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit) }
            .clipped()
        } else {
          WebViewHost(webView: page.webView)
        }
        BrowserActionOverlay(highlight: page.actionHighlight)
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
      Hairline()
      BrowserStatusLine(page: page)
    }
    .background(Theme.bg)
  }
}

private struct BrowserActionOverlay: View {
  let highlight: BrowserActionHighlight?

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
    .animation(highlight == nil ? .easeOut(duration: 0.35) : nil, value: highlight)
    .clipped()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// Title bar, like a scratch pane's: drag handle for splitting, zoom and close.
private struct BrowserBar: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  let context: ScratchContext
  let active: Bool
  @State private var hovered = false

  private var title: String {
    if !page.title.isEmpty { return page.title }
    return page.url?.host ?? "Browser"
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        HStack(spacing: 7) {
          Image(systemName: "globe")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(active ? Theme.accent : Theme.textMuted)
            .frame(width: 14)
          Text(title)
            .font(Theme.ui(12, active ? .semibold : .medium))
            .foregroundStyle(active ? Theme.text : Theme.textDim)
            .lineLimit(1).truncationMode(.tail)
            .layoutPriority(1)
          HStack(spacing: 4) {
            AgentLogo(agent: page.thread.agent, size: 10).frame(width: 12, height: 12).opacity(0.85)
            Text(page.thread.title)
              .font(Theme.ui(10.5))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1).truncationMode(.tail)
          }
          .help("The browser of “\(page.thread.title)”")
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .modifier(PaneDragAndZoom(id: page.id, title: title, context: context))
        .layoutPriority(1)
        PaneBarDragFill(id: page.id, title: title, context: context)

        if case .pane(_, let multiple, let zoomed) = context, multiple || zoomed {
          barButton(zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: zoomed ? "Restore split (⇧⌘↩)" : "Zoom pane (⇧⌘↩)") { model.toggleZoom(page.id) }
        }
        barButton("eye.slash", help: "Hide the pane and keep the browser open") { model.removeFromWorkspace(page.id) }
        barButton("xmark", help: "Close the browser") { model.closeBrowser(page) }
      }
      .padding(.leading, 10).padding(.trailing, 5)
      .frame(height: 29)
      .background(active ? Theme.panel : Theme.sidebar)
      .background(PaneBarMarker())
      .overlay(alignment: .top) {
        if active { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      Hairline()
    }
    .onHover { hovered = $0 }
    .contextMenu {
      if case .pane(_, let multiple, let zoomed) = context {
        PaneBarMenu(id: page.id, multiple: multiple, zoomed: zoomed)
      }
    }
  }

  private func barButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 22, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(hovered || active ? 1 : 0.45)
    .help(help)
    .accessibilityLabel(help)
  }
}

/// Back, forward, reload, the address, and the take-over toggle.
private struct BrowserToolbar: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  @State private var address = ""
  @FocusState private var editing: Bool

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
          .focused($editing)
          .disabled(held)
          .onSubmit { page.userOpen(address); editing = false }
        if page.isLoading { ProgressView().controlSize(.mini).scaleEffect(0.8) }
      }
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity)  // an empty field would otherwise shrink to its placeholder
      .frame(height: 22)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(editing ? Theme.accent.opacity(0.7) : Theme.border))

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
    .onChange(of: model.browserAddressFocus) { _, _ in focusIfAsked() }
    .onChange(of: page.url) { _, url in if !editing { address = url?.absoluteString ?? "" } }
  }

  /// The user opened this browser themselves: put them straight into the address field. The
  /// pane may appear a moment after the request (docking, then layout), hence the short delay.
  private func focusIfAsked() {
    guard model.browserAddressFocus == page.id else { return }
    model.browserAddressFocus = nil
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { editing = true }
  }

  private func navButton(_ symbol: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(enabled ? Theme.textDim : Theme.textFaint)
        .frame(width: 22, height: 22)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .help(help)
    .accessibilityLabel(help)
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

/// What the agent is doing (or that the user has the wheel), and console errors at a glance.
private struct BrowserStatusLine: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage

  var body: some View {
    let errors = page.console.lazy.filter { $0.level == "error" }.count
    HStack(spacing: 6) {
      if page.takeOverPending {
        ProgressView().controlSize(.mini).scaleEffect(0.7)
        Text("Taking over once \(agentName) finishes \(page.activity?.text.lowercased() ?? "its current action")…")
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
      Spacer(minLength: 6)
      if errors > 0 {
        Button {
          model.sendConsoleErrors(of: page)
        } label: {
          HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
            Text("\(errors) console error\(errors == 1 ? "" : "s")").font(Theme.ui(10.5))
          }
          .foregroundStyle(Theme.amber)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Insert into the thread's message:\n"
          + page.console.filter { $0.level == "error" }.suffix(5).map(\.text).joined(separator: "\n"))
        .accessibilityLabel("Insert \(errors) console error\(errors == 1 ? "" : "s") into the thread's message")
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 24)
    .background(page.userInControl ? Theme.accent.opacity(0.12) : Theme.sidebar)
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

  func makeNSView(context: Context) -> NSView {
    let container = NSView()
    attach(to: container)
    return container
  }

  func updateNSView(_ container: NSView, context: Context) {
    if webView.superview !== container { attach(to: container) }
  }

  static func dismantleNSView(_ container: NSView, coordinator: ()) {
    for view in container.subviews { view.removeFromSuperview() }
  }

  private func attach(to container: NSView) {
    webView.removeFromSuperview()
    webView.frame = container.bounds
    webView.autoresizingMask = [.width, .height]
    container.addSubview(webView)
  }
}
