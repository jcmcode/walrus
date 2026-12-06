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
  private var desiredShadow = false
  private var expandingWidth = true
  private var expandingHeight = true
  private var currentDisplayID: UInt32?
  private var size = CGSize.zero
  private var velocity = CGSize.zero
  private var link: CADisplayLink?
  private var lastFrameTime: CFTimeInterval = 0
  private(set) var isApplyingFrame = false

  // Asymmetric springs: opening blooms smoothly out of the bezel with a gentle cushion;
  // collapsing tucks vertically first and glides horizontally back in without snapping.
  private let horizontalOpen = Spring(duration: 0.46, bounce: 0.10)
  private let verticalOpen = Spring(duration: 0.54, bounce: 0.08)
  private let horizontalClose = Spring(duration: 0.46, bounce: 0.02)
  private let verticalClose = Spring(duration: 0.40, bounce: 0.02)

  init(layout: IslandLayout, island: ActivityIslandController) {
    super.init(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    isFloatingPanel = true
    level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = !layout.hasNotch
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    isRestorable = false
    isMovable = false
    isMovableByWindowBackground = false
    animationBehavior = .none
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
    (delegate as? ActivityIslandController)?.handleEscape()
  }

  func present(
    _ layout: IslandLayout,
    displayID: UInt32?,
    visible: Bool,
    expanded: Bool,
    peeking: Bool,
    animated: Bool,
    forceSnap: Bool = false
  ) {
    acceptsFocus = visible && expanded
    ignoresMouseEvents = !visible
    desiredShadow = visible && (!layout.hasNotch || expanded || peeking)
    // Show shadow immediately when opening, but hold it until settle() on animated collapse
    // so it never pops off on frame 0 while the panel is still shrinking.
    if desiredShadow && !hasShadow { hasShadow = true }

    let frame = layout.frame
    let tuckedSize = layout.hasNotch
      ? CGSize(width: layout.cutout, height: layout.headerHeight)
      : CGSize(width: min(48, frame.width), height: min(10, frame.height))
    let tucked = anchored(tuckedSize, to: frame)
    let target = visible ? frame : tucked
    let entering = visible && !isVisible
    let displayChanged = currentDisplayID != nil && displayID != nil && currentDisplayID != displayID
    let anchorShifted = !destination.isEmpty
      && (abs(target.midX - destination.midX) > 1 || abs(target.maxY - destination.maxY) > 1)
    let movedDisplay = displayChanged || anchorShifted

    let action = IslandPanelAction.decide(
      entering: entering,
      isVisible: isVisible,
      wasShowing: showing,
      visible: visible,
      previousDestination: destination,
      target: target,
      actualFrame: self.frame,
      hasActiveLink: link != nil,
      movedDisplay: movedDisplay,
      animated: animated,
      forceSnap: forceSnap
    )

    switch action {
    case .noop:
      return
    case .snapDrift:
      applyFrame(destination)
      return
    case .settleImmediately, .animate:
      break
    }

    currentDisplayID = displayID ?? currentDisplayID
    showing = visible
    destination = target

    if entering {
      stopLink()
      size = animated ? tuckedSize : target.size
      velocity = .zero
      let initial = anchored(size, to: target)
      applyFrame(initial)
      alphaValue = animated ? 0 : 1
      orderFrontRegardless()
      if !IslandPanelAction.framesMatch(self.frame, initial) { applyFrame(initial) }
    }
    if action == .settleImmediately {
      settle()
      return
    }
    // Capture transition direction once per target change so an underdamped opening spring
    // never swaps to the stiffer closing spring mid-overshoot.
    expandingWidth = target.width >= size.width
    expandingHeight = target.height >= size.height
    // A click, hover exit, or newer activity can reverse a spring in flight. Keep its
    // current size and velocity; only the destination changes.
    if link == nil {
      lastFrameTime = 0
      let clock = displayLink(target: self, selector: #selector(tick(_:)))
      link = clock
      clock.add(to: .main, forMode: .common)
    }
  }

  /// Re-pin immediately if macOS shifted the window outside our own frame updates.
  func reanchorIfDrifted() {
    guard isVisible, !isApplyingFrame, link == nil, !destination.isEmpty else { return }
    if !IslandPanelAction.framesMatch(frame, destination) {
      applyFrame(destination)
    }
  }

  @objc private func tick(_ clock: CADisplayLink) {
    let rawDT: CFTimeInterval
    if lastFrameTime == 0 {
      rawDT = max(0, clock.targetTimestamp - clock.timestamp)
    } else {
      rawDT = max(0, clock.targetTimestamp - lastFrameTime)
    }
    lastFrameTime = clock.targetTimestamp
    if rawDT > 0.5 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      settle()
      return
    }
    // Clamp per-frame delta so a transient hitch never blows up spring velocity.
    let dt = min(rawDT, 1.0 / 30.0)
    let hSpring = expandingWidth ? horizontalOpen : horizontalClose
    let vSpring = expandingHeight ? verticalOpen : verticalClose
    hSpring.update(value: &size.width, velocity: &velocity.width, target: destination.width, deltaTime: dt)
    vSpring.update(value: &size.height, velocity: &velocity.height, target: destination.height, deltaTime: dt)
    size.width = max(1, size.width)
    size.height = max(1, size.height)
    alphaValue = showing ? min(1, alphaValue + dt * 5.5) : max(0, alphaValue - dt * 4.0)

    if abs(size.width - destination.width) < 0.15,
      abs(size.height - destination.height) < 0.15,
      abs(velocity.width) < 3,
      abs(velocity.height) < 3,
      alphaValue == (showing ? 1 : 0)
    {
      settle()
      return
    }
    let next = anchored(size, to: destination)
    if abs(frame.origin.x - next.origin.x) >= 0.05
      || abs(frame.origin.y - next.origin.y) >= 0.05
      || abs(frame.size.width - next.size.width) >= 0.05
      || abs(frame.size.height - next.size.height) >= 0.05
    {
      applyFrame(next)
    }
  }

  private func anchored(_ size: CGSize, to target: CGRect) -> CGRect {
    CGRect(x: target.midX - size.width / 2, y: target.maxY - size.height,
      width: size.width, height: size.height)
  }

  private func applyFrame(_ rect: CGRect) {
    isApplyingFrame = true
    defer { isApplyingFrame = false }
    setFrame(rect, display: false)
  }

  private func settle() {
    stopLink()
    size = destination.size
    velocity = .zero
    if frame != destination { applyFrame(destination) }
    alphaValue = showing ? 1 : 0
    if hasShadow != desiredShadow { hasShadow = desiredShadow }
    if !showing {
      orderOut(nil)
    } else {
      if !acceptsFocus && isKeyWindow {
        // A nonactivating panel hands keyboard input back to the previously active app
        // when ordered out. Re-pin afterward in case WindowServer adjusts the frame.
        orderOut(nil)
        orderFrontRegardless()
        if !IslandPanelAction.framesMatch(frame, destination) { applyFrame(destination) }
      }
      if hasShadow { invalidateShadow() }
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
