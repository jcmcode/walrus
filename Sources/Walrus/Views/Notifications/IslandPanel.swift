import AppKit
import QuartzCore
import SwiftUI
import WalrusCore

/// The window follows the visible silhouette. Transparent space around the island would
/// intercept clicks intended for the menu bar or the app underneath it.
@MainActor
final class IslandPanel: NSPanel {
  private var acceptsFocus = false
  private var destination = CGRect.zero
  private var showing = false
  private var size = CGSize.zero
  private var velocity = CGSize.zero
  private var link: CADisplayLink?
  private var lastFrameTime: CFTimeInterval = 0
  // The wings lead slightly, leaving room for the content as the lower edge unfurls.
  private let horizontal = Spring(duration: 0.27, bounce: 0.10)
  private let vertical = Spring(duration: 0.35, bounce: 0.09)

  init(layout: IslandLayout, island: ActivityIslandController) {
    super.init(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    isFloatingPanel = true
    level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    isRestorable = false
    title = "Walrus Dynamic Island"
    let host = IslandHostingView(rootView: IslandView(island: island))
    host.sizingOptions = []
    contentView = host
  }

  override var canBecomeKey: Bool { acceptsFocus }
  override var canBecomeMain: Bool { false }
  // AppKit normally constrains windows to the area below the menu bar.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
  override func cancelOperation(_ sender: Any?) {
    (delegate as? ActivityIslandController)?.collapse()
  }

  func present(_ layout: IslandLayout, on screen: NSScreen, visible: Bool, expanded: Bool, animated: Bool) {
    acceptsFocus = visible && expanded
    ignoresMouseEvents = !visible
    let frame = layout.frame
    let tuckedSize = layout.cutout > 0
      ? CGSize(width: layout.cutout, height: screen.safeAreaInsets.top)
      : CGSize(width: min(48, frame.width), height: min(9, frame.height))
    let tucked = anchored(tuckedSize, to: frame)
    let target = visible ? frame : tucked
    let entering = visible && !isVisible
    let movedDisplay = !destination.isEmpty &&
      (abs(target.midX - destination.midX) > 1 || abs(target.maxY - destination.maxY) > 1)
    if !entering && showing == visible && destination == target && (animated || link == nil) { return }
    showing = visible
    destination = target

    if entering {
      stopLink()
      size = animated ? tuckedSize : target.size
      velocity = .zero
      setFrame(anchored(size, to: target), display: false)
      alphaValue = animated ? 0 : 1
      orderFrontRegardless()
    }
    if !animated || movedDisplay {
      settle()
      return
    }
    // A click, hover exit, or newer activity can reverse a spring in flight. Keep its
    // current size and velocity; only the destination changes.
    if link == nil {
      lastFrameTime = CACurrentMediaTime()
      let clock = displayLink(target: self, selector: #selector(tick(_:)))
      link = clock
      clock.add(to: .main, forMode: .common)
    }
  }

  @objc private func tick(_ clock: CADisplayLink) {
    let dt = max(0, clock.targetTimestamp - lastFrameTime)
    lastFrameTime = clock.targetTimestamp
    if dt > 0.5 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      settle()
      return
    }
    horizontal.update(value: &size.width, velocity: &velocity.width, target: destination.width, deltaTime: dt)
    vertical.update(value: &size.height, velocity: &velocity.height, target: destination.height, deltaTime: dt)
    alphaValue = showing ? min(1, alphaValue + dt * 9) : max(0, alphaValue - dt * 7)
    if abs(size.width - destination.width) < 0.25, abs(size.height - destination.height) < 0.25,
      abs(velocity.width) < 8, abs(velocity.height) < 8, alphaValue == (showing ? 1 : 0)
    {
      settle()
      return
    }
    let next = anchored(size, to: destination)
    if frame != next { setFrame(next, display: false) }
  }

  private func anchored(_ size: CGSize, to target: CGRect) -> CGRect {
    CGRect(x: target.midX - size.width / 2, y: target.maxY - size.height,
      width: size.width, height: size.height)
  }

  private func settle() {
    stopLink()
    size = destination.size
    velocity = .zero
    if frame != destination { setFrame(destination, display: false) }
    alphaValue = showing ? 1 : 0
    if !showing {
      orderOut(nil)
    } else if !acceptsFocus && isKeyWindow {
      // A nonactivating panel hands keyboard input back when ordered out. Do this at
      // the compact size so collapsing a key panel can finish its visible transition.
      orderOut(nil)
      orderFrontRegardless()
    }
  }

  private func stopLink() {
    link?.invalidate()
    link = nil
  }

  func tearDown() {
    stopLink()
    delegate = nil
    contentView = nil
    close()
  }
}

private final class IslandHostingView: NSHostingView<IslandView> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
