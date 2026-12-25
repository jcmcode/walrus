import AppKit
import SwiftUI
import WalrusCore

/// Square icon button used across the top bar, activity rail and status bar:
/// flat, 4pt radius, hover fill, accent tint when active, optional count badge.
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

/// Tiny count badge (mono, square-ish, no capsule).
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

/// Flat metadata chip: symbol, mono or UI text, hairline border.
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

/// A menu item label that shows a checkmark when selected.
struct CheckMenuLabel: View {
  let title: String
  let checked: Bool

  init(_ title: String, checked: Bool) {
    self.title = title
    self.checked = checked
  }

  var body: some View {
    if checked { Label(title, systemImage: "checkmark") } else { Text(title) }
  }
}

/// A rounded content sheet set into a flat window's frame (main window and Settings).
/// Glass themes leave the background open because their chrome floats instead.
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
  /// Replaces the general pasteboard with plain text, for the panels' copy buttons and menus.
  @MainActor static func copyText(_ s: String) {
    general.clearContents()
    general.setString(s, forType: .string)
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

/// Configures the hosting NSWindow: hidden transparent title bar with full-size content,
/// no system toolbar, the theme's window background, and the traffic lights vertically
/// centered in our top bar. Reports full-screen state so the bar can drop the traffic-light
/// inset. Flat themes get an opaque `Theme.bg` window; glass themes a non-opaque, clear one
/// so `WindowBackdrop`'s behind-window blur shows the desktop. Pass the theme values in from
/// a view body so a theme switch re-runs `updateNSView`.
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
    /// Notices a full-screen exit that never finishes and cleans up after it.
    private var exitGuard: FullScreenExitGuard?

    /// Opaque palette color for flat themes; clear + non-opaque for glass.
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
