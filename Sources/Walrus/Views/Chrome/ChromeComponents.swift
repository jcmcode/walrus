import AppKit
import SwiftUI
import WalrusCore

struct ChromeIconButton: View {
  let symbol: String
  let help: String
  var active = false
  var badge: String = ""
  var badgeColor: Color = Theme.accent
  var size: CGFloat = 26
  var iconSize: CGFloat = 12.5
  var busy = false
  let action: () -> Void
  @State private var hover = false
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let springy = Theme.palette.springyIcons && enabled && !reduceMotion
    Button(action: action) {
      ZStack {
        if busy {
          ProgressView().controlSize(.mini).scaleEffect(0.8)
        } else {
          Image(systemName: symbol)
            .font(.system(size: iconSize, weight: .regular))
            .foregroundStyle(foreground)
            .scaleEffect(springy && hover ? 1.06 : 1)
            .animation(springy ? .spring(duration: 0.18, bounce: 0.18) : nil, value: hover)
        }
      }
      .frame(width: size, height: size)
      .background(
        active ? Theme.selected : (hover && enabled ? Theme.raised : .clear),
        in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
      )
      .overlay(alignment: .topTrailing) {
        if !badge.isEmpty { ChromeBadge(text: badge, color: badgeColor).offset(x: 3, y: -2) }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(help)
    .accessibilityLabel(help)
  }

  private var foreground: Color {
    if !enabled { return Theme.textFaint }
    if active { return Theme.accent }
    return hover ? Theme.text : Theme.textDim
  }
}

struct ChromeBadge: View {
  let text: String
  let color: Color

  var body: some View {
    Text(text)
      .font(Theme.mono(8.5, .semibold))
      .foregroundStyle(color.contrastingInk)
      .padding(.horizontal, 3).frame(minWidth: 13, minHeight: 12)
      .background(color, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
      .fixedSize()
  }
}

struct ChromeChip: View {
  let text: String
  let symbol: String
  var mono = false
  var color: Color = Theme.textDim

  var body: some View {
    HStack(spacing: 5) {
      Image(systemName: symbol).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
      Text(text)
        .font(mono ? Theme.mono(11) : Theme.ui(11.5, .medium))
        .foregroundStyle(color)
        .lineLimit(1).truncationMode(.middle)
    }
    .padding(.horizontal, 6).frame(height: 20)
    .outlined(Theme.raised)
  }
}

struct CheckMenuLabel: View {
  let title: String
  let symbol: String?
  let detail: String?

  init(_ title: String, checked: Bool, symbol: String? = nil, detail: String? = nil) {
    self.title = title
    self.symbol = checked ? "checkmark" : symbol
    self.detail = detail
  }

  var body: some View {
    if let symbol {
      Label { text } icon: { Image(systemName: symbol) }
    } else {
      text
    }
  }

  @ViewBuilder private var text: some View {
    Text(title)
    if let detail { Text(detail) }
  }
}

/// Focus and key handling stay on the caller's text field. The sidebar's close button
/// dismisses the whole filter, so it remains visible even with an empty query.
struct FilterBar<Field: View>: View {
  enum Style { case sidebar, git, settings }
  let style: Style
  let focused: Bool
  let clear: (() -> Void)?
  @ViewBuilder let field: Field

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    let stroke = focused ? Theme.accent.opacity(0.7) : Theme.border
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: style == .sidebar ? 10.5 : 11))
        .foregroundStyle(Theme.textMuted)
      field
        .textFieldStyle(.plain)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
      if let clear {
        Button(action: clear) {
          Image(systemName: style == .settings ? "xmark.circle.fill" : "xmark")
            .font(style == .settings ? .system(size: 11) : .system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style == .settings ? "Clear search" : style == .git ? "Clear filter" : "Close filter")
      }
    }
    .padding(.leading, 8).padding(.trailing, 5)
    .frame(height: style == .git ? 26 : 28)
    .themedSurface(.field, in: shape)
    .overlay {
      if style == .settings { shape.strokeBorder(stroke, lineWidth: 1) }
      else { shape.stroke(stroke, lineWidth: 1) }
    }
  }
}

struct SheetForm<Header: View, Content: View, Footer: View>: View {
  let width: CGFloat
  let working: Bool
  @ViewBuilder let header: Header
  @ViewBuilder let content: Content
  @ViewBuilder let footer: Footer

  var body: some View {
    VStack(spacing: 0) {
      header.sheetBar(vertical: 13)
      Hairline()
      content.padding(18)
      Hairline()
      footer.sheetBar(vertical: 12)
    }
    .background(Theme.bg)
    .frame(width: width)
    .disabled(working)
    .interactiveDismissDisabled(working)
  }
}

extension View {
  @MainActor func sheetBar(vertical: CGFloat, horizontal: CGFloat = 18) -> some View {
    padding(.horizontal, horizontal).padding(.vertical, vertical).background(Theme.sidebar)
  }

  @MainActor func sheetSecondary(_ weight: Font.Weight = .medium) -> some View {
    buttonStyle(.plain)
      .font(Theme.ui(12, weight))
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 12).padding(.vertical, 6)
      .outlined(Theme.raised, radius: Theme.radius)
  }
}

/// Rounded content frame for flat themes; disabled on glass themes where chrome floats.
struct ContentSheet: ViewModifier {
  let enabled: Bool

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: enabled ? Theme.radiusLarge : 0, style: .continuous)
    content
      .background(enabled ? Theme.bg : .clear)
      .clipShape(shape)
      .overlay { shape.strokeBorder(enabled ? Theme.border : .clear, lineWidth: 1).allowsHitTesting(false) }
  }
}

extension NSPasteboard {
  @MainActor static func copyText(_ s: String) {
    general.clearContents()
    general.setString(s, forType: .string)
  }
}

/// The enclosing message keeps its actions visible while the checkmark is showing.
struct CopyTextButton<Label: View>: View {
  let text: String
  @Binding var copied: Bool
  var duration = 1.5
  @ViewBuilder let label: (Image) -> Label

  var body: some View {
    Button {
      NSPasteboard.copyText(text)
      copied = true
      DispatchQueue.main.asyncAfter(deadline: .now() + duration) { copied = false }
    } label: {
      label(Image(systemName: copied ? "checkmark" : "doc.on.doc"))
        .foregroundStyle(copied ? Theme.green : Theme.textMuted)
    }
    .buttonStyle(.plain)
  }
}

/// Makes a region drag the window (the system title bar is hidden); double-click zooms.
struct ChromeDragArea: NSViewRepresentable {
  final class DragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
      if event.clickCount == 2 {
        window?.performZoom(nil)
      } else {
        window?.performDrag(with: event)
      }
    }
  }
  func makeNSView(context: Context) -> NSView { DragView() }
  func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Configures the hosting `NSWindow` for our custom top bar, centered traffic lights, and theme
/// opacity (clear/non-opaque on glass so `WindowBackdrop` shows the desktop). Pass theme values
/// from a view body so theme switches re-run `updateNSView`.
struct WindowChrome: NSViewRepresentable {
  @Binding var fullScreen: Bool
  let glass: Bool
  let background: Color

  func makeNSView(context: Context) -> ChromeView {
    let v = ChromeView()
    v.onFullScreen = { fs in DispatchQueue.main.async { fullScreen = fs } }
    v.glass = glass
    v.background = background
    return v
  }
  func updateNSView(_ nsView: ChromeView, context: Context) {
    guard nsView.glass != glass || nsView.background != background else { return }
    nsView.glass = glass
    nsView.background = background
    nsView.applyBackground()
  }

  final class ChromeView: NSView {
    var onFullScreen: ((Bool) -> Void)?
    var glass = false
    var background = Theme.bg
    private var observers: [NSObjectProtocol] = []
    private var exitGuard: FullScreenExitGuard?

    func applyBackground() {
      guard let w = window else { return }
      let wasOpaque = w.isOpaque
      if glass {
        w.isOpaque = false
        w.backgroundColor = .clear
      } else {
        w.isOpaque = true
        w.backgroundColor = NSColor(background)
      }
      // The window shadow is computed from content; refresh it after opacity changes.
      if wasOpaque != w.isOpaque { w.invalidateShadow() }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      exitGuard = nil
      guard let w = window else { return }
      exitGuard = FullScreenExitGuard(window: w)
      w.titlebarAppearsTransparent = true
      w.titleVisibility = .hidden
      w.styleMask.insert(.fullSizeContentView)
      w.isMovableByWindowBackground = false
      applyBackground()
      w.titlebarSeparatorStyle = .none
      w.toolbar = nil
      let names: [Notification.Name] = [
        NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
        NSWindow.didExitFullScreenNotification, NSWindow.didEnterFullScreenNotification,
        NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
      ]
      for n in names {
        observers.append(
          NotificationCenter.default.addObserver(forName: n, object: w, queue: .main) {
            [weak self, weak w] _ in
            MainActor.assumeIsolated {
              guard let w else { return }
              Self.positionTrafficLights(w)
              self?.onFullScreen?(w.styleMask.contains(.fullScreen))
            }
          })
      }
      onFullScreen?(w.styleMask.contains(.fullScreen))
      DispatchQueue.main.async { Self.positionTrafficLights(w) }
    }

    /// Grow the title-bar container to the top bar's height and center the buttons in it.
    @MainActor static func positionTrafficLights(_ w: NSWindow) {
      guard !w.styleMask.contains(.fullScreen),
        let close = w.standardWindowButton(.closeButton),
        let titlebar = close.superview, let container = titlebar.superview
      else { return }
      let height = Theme.topBarHeight
      var f = container.frame
      f.size.height = height
      f.origin.y = w.frame.height - height
      if container.frame != f { container.frame = f }
      if titlebar.frame != container.bounds { titlebar.frame = container.bounds }
      let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
      for (i, type) in buttons.enumerated() {
        guard let b = w.standardWindowButton(type) else { continue }
        let y = (height - b.frame.height) / 2
        let origin = NSPoint(x: 13 + CGFloat(i) * 20, y: y)
        if b.frame.origin != origin { b.setFrameOrigin(origin) }
      }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
  }
}
