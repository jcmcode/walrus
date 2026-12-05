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
  private var currentDisplayID: UInt32?
  private var size = CGSize.zero
  private var velocity = CGSize.zero
  private var link: CADisplayLink?
  private var lastFrameTime: CFTimeInterval = 0
  private(set) var isApplyingFrame = false

  // Asymmetric springs: opening blooms with a subtle organic bounce; collapsing tucks cleanly.
  private let horizontalOpen = Spring(duration: 0.30, bounce: 0.14)
  private let verticalOpen = Spring(duration: 0.36, bounce: 0.11)
  private let horizontalClose = Spring(duration: 0.24, bounce: 0.05)
  private let verticalClose = Spring(duration: 0.26, bounce: 0.04)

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
    let desiredShadow = visible && (!layout.hasNotch || expanded || peeking)
    if hasShadow != desiredShadow { hasShadow = desiredShadow }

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
    // A click, hover exit, or newer activity can reverse a spring in flight. Keep its
    // current size and velocity; only the destination changes.
    if link == nil {
      lastFrameTime = CACurrentMediaTime()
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
    let rawDT = max(0, clock.targetTimestamp - lastFrameTime)
    lastFrameTime = clock.targetTimestamp
    if rawDT > 0.5 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      settle()
      return
    }
    // Clamp per-frame delta so a transient hitch never blows up spring velocity.
    let dt = min(rawDT, 1.0 / 30.0)
    let hSpring = destination.width >= size.width ? horizontalOpen : horizontalClose
    let vSpring = destination.height >= size.height ? verticalOpen : verticalClose
    hSpring.update(value: &size.width, velocity: &velocity.width, target: destination.width, deltaTime: dt)
    vSpring.update(value: &size.height, velocity: &velocity.height, target: destination.height, deltaTime: dt)
    size.width = max(1, size.width)
    size.height = max(1, size.height)
    alphaValue = showing ? min(1, alphaValue + dt * 10) : max(0, alphaValue - dt * 8)

    if abs(size.width - destination.width) < 0.25,
      abs(size.height - destination.height) < 0.25,
      abs(velocity.width) < 8,
      abs(velocity.height) < 8,
      alphaValue == (showing ? 1 : 0)
    {
      settle()
      return
    }
    let next = anchored(size, to: destination)
    if !IslandPanelAction.framesMatch(frame, next) { applyFrame(next) }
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
    if !IslandPanelAction.framesMatch(frame, destination) { applyFrame(destination) }
    alphaValue = showing ? 1 : 0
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
