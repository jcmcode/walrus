import AppKit
import CoreGraphics
import SwiftUI
import WalrusCore

/// Keeps a single panel alive independently of the main window. Passive updates only order it
/// front; a click is required before the panel can take keyboard focus.
@MainActor
@Observable
final class ActivityIslandController: NSObject, NSWindowDelegate {
  unowned let model: AppModel
  private(set) var activity = IslandActivity(threads: [], completions: [:], replyingTo: nil, now: Date()) { _ in nil }
  private(set) var expanded = false
  private(set) var replyTo: UUID?
  var drafts: [UUID: String] = [:]
  private(set) var layout = IslandLayout()
  @ObservationIgnored private var completions: [UUID: Date] = [:]
  @ObservationIgnored private var permissionArrivals: [UUID: Date] = [:]
  @ObservationIgnored private var seenPermissions: [UUID: String] = [:]
  @ObservationIgnored private var dismissedPeeks: Set<UUID> = []
  @ObservationIgnored private var hoveredPeek: (threadID: UUID, promptID: String?)?
  @ObservationIgnored private var suppressPeekUntilHoverExit = false
  @ObservationIgnored private var panel: IslandPanel?
  @ObservationIgnored private var hovered = false
  @ObservationIgnored private var observingSessions = false
  @ObservationIgnored private var stopped = false
  @ObservationIgnored private var lastDisplayID: UInt32?
  @ObservationIgnored private var cachedNotches: [UInt32: (frame: CGRect, safeTop: CGFloat, left: CGRect, right: CGRect)] = [:]
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  @ObservationIgnored private var settleTask: Task<Void, Never>?
  private let screenProvider: (() -> IslandScreen?)?

  init(model: AppModel, screen: (() -> IslandScreen?)? = nil) {
    self.model = model
    self.screenProvider = screen
    super.init()
    if screen == nil { installEnvironmentObservers() }
  }

  deinit {
    for token in observers {
      NotificationCenter.default.removeObserver(token)
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
  }

  /// Explicit turn ends are authoritative. An idle session may also be cancelled, stopped,
  /// prewarmed, or reattached, none of which should announce that a turn finished.
  func turnEnded(_ id: UUID, reason: String?) {
    if model.config.island.showCompletions && reason != "cancelled" {
      completions[id] = Date()
      dismissedPeeks.remove(id)
    } else {
      completions[id] = nil
    }
    refresh()
  }

  /// Session observation drives content changes. The clock expires announcements, tracks
  /// pointer display changes in active-display mode, and guards against frame drift.
  func tick(now: Date = Date()) {
    let shouldExpire: Bool
    if hovered && !expanded && hoveredPeek != nil {
      // Never retract a peek banner while the pointer is hovering over it.
      shouldExpire = false
    } else {
      let peekExpired: Bool
      switch activity.activePeek {
      case .permission(let row):
        peekExpired = permissionArrivals[row.id].map {
          now.timeIntervalSince($0) >= IslandActivity.permissionPeekDuration
        } ?? true
      case .completion(let row):
        peekExpired = completions[row.id].map {
          now.timeIntervalSince($0) >= IslandActivity.peekDuration
        } ?? true
      case nil:
        peekExpired = false
      }
      let recentExpired = completions.values.contains {
        now.timeIntervalSince($0) >= IslandActivity.recentDuration
      }
      shouldExpire = peekExpired || recentExpired
    }
    if shouldExpire {
      refresh(now: now)
    } else {
      updatePanel()
    }
  }

  func refresh(now: Date = Date()) {
    guard !stopped else { return }
    if model.config.island.showCompletions {
      completions = completions.filter { now.timeIntervalSince($0.value) < IslandActivity.recentDuration }
    } else {
      completions.removeAll()
    }

    // Track newly arrived permission prompts across both direct and hosted sessions.
    var activeNeedsInput: Set<UUID> = []
    var livePromptIDs: [UUID: String] = [:]
    func readStatusesAndSnapshot(pinnedID: UUID?, suppressNew: Bool) -> IslandActivity {
      var promptIDs: [UUID: String] = [:]
      let snap = IslandActivity(
        threads: model.threads,
        completions: completions,
        permissionArrivals: permissionArrivals,
        dismissedPeeks: dismissedPeeks,
        showPermissionPeek: model.config.island.showPermissionPeek,
        pinnedPeekID: pinnedID,
        suppressNewPeek: suppressNew,
        replyingTo: replyTo,
        now: now
      ) { id in
        guard let session = self.model.existingSession(id) else { return nil }
        let st = session.status
        if st == .needsInput {
          promptIDs[id] = session.permission?.id ?? "__pending__"
        }
        return st
      }
      livePromptIDs = promptIDs
      for (id, promptID) in promptIDs {
        activeNeedsInput.insert(id)
        if seenPermissions[id] != promptID {
          seenPermissions[id] = promptID
          permissionArrivals[id] = now
          dismissedPeeks.remove(id)
        }
      }
      return snap
    }

    var next: IslandActivity
    if observingSessions {
      next = readStatusesAndSnapshot(pinnedID: hoveredPeek?.threadID, suppressNew: suppressPeekUntilHoverExit)
    } else {
      observingSessions = true
      next = withObservationTracking {
        readStatusesAndSnapshot(pinnedID: hoveredPeek?.threadID, suppressNew: suppressPeekUntilHoverExit)
      } onChange: { [weak self] in
        Task { @MainActor [weak self] in
          guard let self else { return }
          observingSessions = false
          refresh()
        }
      }
    }

    // Prune permission tracking for threads that are no longer waiting on input.
    for id in Array(seenPermissions.keys) where !activeNeedsInput.contains(id) {
      seenPermissions[id] = nil
      permissionArrivals[id] = nil
    }
    // Prune dismissed IDs once neither a pending permission nor a recent completion exists.
    dismissedPeeks = dismissedPeeks.filter { activeNeedsInput.contains($0) || completions[$0] != nil }

    // If the pointer is hovering over a permission banner whose prompt resolved or changed
    // elsewhere, immediately release the pin and avoid swapping another prompt under the cursor.
    var hoverStateChanged = false
    if let pinned = hoveredPeek {
      if let expectedPromptID = pinned.promptID {
        if livePromptIDs[pinned.threadID] != expectedPromptID {
          hoveredPeek = nil
          suppressPeekUntilHoverExit = true
          hoverStateChanged = true
        }
      } else if completions[pinned.threadID] == nil || dismissedPeeks.contains(pinned.threadID) {
        hoveredPeek = nil
        hoverStateChanged = true
      }
    }

    let arrivalUpdated = activeNeedsInput.contains(where: { permissionArrivals[$0] == now })
    if arrivalUpdated || hoverStateChanged {
      next = IslandActivity(
        threads: model.threads,
        completions: completions,
        permissionArrivals: permissionArrivals,
        dismissedPeeks: dismissedPeeks,
        showPermissionPeek: model.config.island.showPermissionPeek,
        pinnedPeekID: hoveredPeek?.threadID,
        suppressNewPeek: suppressPeekUntilHoverExit,
        replyingTo: replyTo,
        now: now
      ) { self.model.existingSession($0)?.status }
    }

    for row in next.rows where row.phase != .finished { completions[row.id] = nil }
    // If a peek appeared while the pointer was already resting on the compact island,
    // immediately pin its thread + prompt ID so it cannot expire or swap under the cursor.
    if hovered && !expanded && hoveredPeek == nil && !suppressPeekUntilHoverExit,
      let appeared = next.activePeek
    {
      let promptID: String?
      switch appeared {
      case .permission(let row): promptID = livePromptIDs[row.id] ?? seenPermissions[row.id]
      case .completion: promptID = nil
      }
      hoveredPeek = (threadID: appeared.id, promptID: promptID)
    }
    if next != activity { activity = next }
    if let id = replyTo, !next.rows.contains(where: { $0.id == id }) { replyTo = nil }
    updatePanel()
  }

  func stop() {
    stopped = true
    settleTask?.cancel()
    settleTask = nil
    for token in observers {
      NotificationCenter.default.removeObserver(token)
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
    observers.removeAll()
    panel?.tearDown()
    panel = nil
  }

  func toggle() {
    if expanded { collapse(); return }
    hoveredPeek = nil
    suppressPeekUntilHoverExit = false
    expanded = true
    refresh()
    panel?.makeKey()
  }

  func expand() {
    guard !expanded else { return }
    toggle()
  }

  func collapse() {
    guard expanded else { return }
    expanded = false
    if let id = replyTo, drafts[id, default: ""].isEmpty { replyTo = nil }
    refresh()
  }

  func handleEscape() {
    if expanded && replyTo != nil {
      back()
    } else {
      collapse()
    }
  }

  func dismissPeek() {
    guard let id = activity.activePeek?.id else { return }
    dismissedPeeks.insert(id)
    hoveredPeek = nil
    // Keep suppression until hover exit so dismissing a hovered banner cannot immediately
    // slide another prompt's Allow button underneath the same cursor coordinates.
    suppressPeekUntilHoverExit = hovered && !expanded
    refresh()
  }

  func respond(rowID: UUID, promptID: String, optionID: String) {
    guard let session = model.existingSession(rowID) else { return }
    if hoveredPeek?.threadID == rowID {
      hoveredPeek = nil
      suppressPeekUntilHoverExit = hovered && !expanded
    }
    session.respond(promptID: promptID, optionID: optionID)
    refresh()
  }

  func cancel(_ rowID: UUID) {
    guard let session = model.existingSession(rowID) else { return }
    session.cancel()
    refresh()
  }

  func windowDidResignKey(_ notification: Notification) {
    collapse()
  }

  func windowDidMove(_ notification: Notification) {
    guard let panel, !panel.isApplyingFrame else { return }
    panel.reanchorIfDrifted()
  }

  func windowDidChangeScreen(_ notification: Notification) {
    guard let panel, !panel.isApplyingFrame else { return }
    updatePanel(forceSnap: true)
  }

  func compose(_ id: UUID) {
    if !expanded {
      hoveredPeek = nil
      suppressPeekUntilHoverExit = false
      expanded = true
      replyTo = id
      refresh()
      panel?.makeKey()
      return
    }
    replyTo = id
    refresh()
  }

  /// AppKit keeps the field editor's original caret color while it owns the selection.
  func updateInsertionPoint(_ color: Color) {
    guard let editor = panel?.firstResponder as? NSTextView, editor.isFieldEditor else { return }
    editor.insertionPointColor = NSColor(color)
  }

  func back() {
    guard expanded else { return }
    replyTo = nil
    refresh()
  }

  func send() {
    guard expanded, let id = replyTo, let text = drafts[id],
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    refresh()
    guard let row = activity.rows.first(where: { $0.id == id }), canMessage(row),
      let session = model.existingSession(id) else { return }
    session.send(text)
    if session.status == .error { refresh(); return }
    drafts[id] = nil
    back()
  }

  func canMessage(_ row: IslandActivity.Row) -> Bool {
    row.phase != .needsInput && model.unavailableAgentMessage(for: row.thread) == nil
  }

  func open(_ row: IslandActivity.Row) {
    guard expanded || activity.activePeek?.id == row.id, let current = model.threadInfo(for: row.id),
      let owner = IslandActivity.owner(of: current, in: model.threads) else { return }
    collapse()
    SubagentNavigator.shared.close()
    model.select(owner)
    if owner != current.id {
      SubagentNavigator.shared.open(.session(threadID: current.id), owner: owner)
    }
  }

  func newThread() {
    guard expanded, let project = model.newThreadTarget else { return }
    collapse()
    model.showMainWindow()
    model.newThreadProject = project
  }

  func setHovered(_ inside: Bool) {
    guard hovered != inside else { return }
    hovered = inside
    if inside {
      if !expanded, let peek = activity.activePeek {
        let promptID: String?
        switch peek {
        case .permission(let row): promptID = seenPermissions[row.id]
        case .completion: promptID = nil
        }
        hoveredPeek = (threadID: peek.id, promptID: promptID)
      }
      if !expanded { updatePanel() }
    } else {
      let hadPin = hoveredPeek != nil || suppressPeekUntilHoverExit
      hoveredPeek = nil
      suppressPeekUntilHoverExit = false
      if !expanded {
        if hadPin { refresh() } else { updatePanel() }
      }
    }
  }

  private func installEnvironmentObservers() {
    let screenToken = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.cachedNotches.removeAll()
        self?.repositionAfterEnvironmentChange()
      }
    }
    let spaceToken = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.repositionAfterEnvironmentChange()
      }
    }
    let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.cachedNotches.removeAll()
        self?.repositionAfterEnvironmentChange()
      }
    }
    observers = [screenToken, spaceToken, wakeToken]
  }

  /// Snap immediately on Space/display changes, then re-verify once macOS finishes
  /// settling Space transitions so the island never stays displaced.
  private func repositionAfterEnvironmentChange() {
    guard !stopped else { return }
    updatePanel(forceSnap: true)
    settleTask?.cancel()
    settleTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 160_000_000)
      guard let self, !self.stopped, !Task.isCancelled else { return }
      self.updatePanel(forceSnap: true)
    }
  }

  private func resolveScreen() -> IslandScreen? {
    if let screenProvider { return screenProvider() }
    let screens = NSScreen.screens
    guard !screens.isEmpty else { return nil }
    let primary = screens.first
    let pointer = NSEvent.mouseLocation
    let candidates: [IslandScreen] = screens.enumerated().map { idx, screen in
      let id = Self.displayID(for: screen) ?? UInt32(idx + 1)
      let frame = screen.frame
      let safeTop = screen.safeAreaInsets.top
      var left = screen.auxiliaryTopLeftArea
      var right = screen.auxiliaryTopRightArea

      // Remember valid notch coordinates per display so a transient nil auxiliary area
      // during a macOS Space transition never detaches the island from the camera bezel.
      if safeTop > 0, let l = left, let r = right, !l.isEmpty, !r.isEmpty, r.minX > l.maxX {
        cachedNotches[id] = (frame: frame, safeTop: safeTop, left: l, right: r)
      } else if safeTop > 0, let cached = cachedNotches[id], cached.frame == frame, cached.safeTop == safeTop {
        left = cached.left
        right = cached.right
      }

      let isBuiltIn = Self.displayID(for: screen).map { CGDisplayIsBuiltin($0) != 0 } ?? false
      return IslandScreen(
        id: id,
        frame: frame,
        visibleFrame: screen.visibleFrame,
        safeTop: safeTop,
        left: left,
        right: right,
        isBuiltIn: isBuiltIn,
        isPrimary: screen === primary,
        hasPointer: frame.contains(pointer)
      )
    }

    // While the user is hovering or interacting with the expanded island, keep it pinned
    // to its current display so moving the pointer near an edge doesn't yank it away.
    if (expanded || hovered), let pinnedID = lastDisplayID,
      let pinned = candidates.first(where: { $0.id == pinnedID })
    {
      return pinned
    }
    return IslandLayout.pickScreen(from: candidates, mode: model.config.island.display, previousID: lastDisplayID)
  }

  private static func displayID(for screen: NSScreen) -> UInt32? {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }

  private func updatePanel(forceSnap: Bool = false) {
    guard !stopped else { return }
    let visible = activity.visible(expanded: expanded, showWhenIdle: model.config.island.showWhenIdle)
    guard visible || panel?.isVisible == true else { return }
    guard let screen = resolveScreen() else {
      panel?.tearDown()
      panel = nil
      lastDisplayID = nil
      return
    }
    lastDisplayID = screen.id
    if !visible {
      hovered = false
      hoveredPeek = nil
      suppressPeekUntilHoverExit = false
    }
    let next = IslandLayout(
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      safeTop: screen.safeTop,
      left: screen.left,
      right: screen.right,
      activity: activity,
      expanded: expanded,
      composing: replyTo != nil,
      hovered: hovered
    )
    if next != layout { layout = next }
    if panel == nil {
      panel = IslandPanel(layout: next, island: self)
      panel?.delegate = self
    }
    panel?.present(
      next,
      displayID: screen.id,
      visible: visible,
      expanded: expanded,
      peeking: activity.activePeek != nil,
      animated: !forceSnap && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      forceSnap: forceSnap
    )
  }
}
