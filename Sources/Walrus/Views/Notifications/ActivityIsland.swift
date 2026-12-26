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

  /// Expires peeks/completions, tracks active display changes, and guards against frame drift.
  func tick(now: Date = Date()) {
    // Never retract a peek banner while the pointer is hovering over it.
    guard !(hovered && !expanded && hoveredPeek != nil) else { return updatePanel() }
    /// A peek whose arrival is no longer on record has expired too.
    func expired(_ since: Date?, after limit: TimeInterval) -> Bool {
      since.map { now.timeIntervalSince($0) >= limit } ?? true
    }
    let peekExpired = switch activity.activePeek {
    case .permission(let row): expired(permissionArrivals[row.id], after: IslandActivity.permissionPeekDuration)
    case .completion(let row): expired(completions[row.id], after: IslandActivity.peekDuration)
    case nil: false
    }
    if peekExpired || completions.values.contains(where: { expired($0, after: IslandActivity.recentDuration) }) {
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

    var livePromptIDs: [UUID: String] = [:]
    func snapshot(_ status: (UUID) -> ThreadStatus?) -> IslandActivity {
      IslandActivity(
        threads: model.threads,
        completions: completions,
        permissionArrivals: permissionArrivals,
        dismissedPeeks: dismissedPeeks,
        showPermissionPeek: model.config.island.showPermissionPeek,
        pinnedPeekID: hoveredPeek?.threadID,
        suppressNewPeek: suppressPeekUntilHoverExit,
        replyingTo: replyTo,
        now: now,
        status: status)
    }
    func readStatusesAndSnapshot() -> IslandActivity {
      let snap = snapshot { id in
        guard let session = self.model.existingSession(id) else { return nil }
        let st = session.status
        if st == .needsInput {
          livePromptIDs[id] = session.permission?.id ?? "__pending__"
        }
        return st
      }
      for (id, promptID) in livePromptIDs where seenPermissions[id] != promptID {
        permissionArrivals[id] = now
        dismissedPeeks.remove(id)
      }
      return snap
    }

    var next: IslandActivity
    if observingSessions {
      next = readStatusesAndSnapshot()
    } else {
      observingSessions = true
      next = withObservationTracking {
        readStatusesAndSnapshot()
      } onChange: { [weak self] in
        Task { @MainActor [weak self] in
          guard let self else { return }
          observingSessions = false
          refresh()
        }
      }
    }

    seenPermissions = livePromptIDs
    permissionArrivals = permissionArrivals.filter { livePromptIDs[$0.key] != nil }
    dismissedPeeks = dismissedPeeks.filter { livePromptIDs[$0] != nil || completions[$0] != nil }

    // Release pin and suppress new peeks if the hovered prompt changed, avoiding accidental clicks.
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

    let arrivalUpdated = permissionArrivals.values.contains(now)
    if arrivalUpdated || hoverStateChanged {
      next = snapshot { self.model.existingSession($0)?.status }
    }

    for row in next.rows where row.phase != .finished { completions[row.id] = nil }
    // Pin a peek that appears under a resting pointer so it can't expire or swap mid-click.
    if hovered && !expanded && hoveredPeek == nil && !suppressPeekUntilHoverExit,
      let appeared = next.activePeek
    {
      pin(appeared)
    }
    if next != activity { activity = next }
    // A reply whose row has left the island could no longer be seen or sent.
    for id in drafts.keys where !next.rows.contains(where: { $0.id == id }) { handOffDrafts(only: id) }
    if let id = replyTo, !next.rows.contains(where: { $0.id == id }) { replyTo = nil }
    updatePanel()
  }

  func stop() {
    handOffDrafts()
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
    // Suppress new peeks until hover exit so another Allow button can't slide under the cursor.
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
    let opening = !expanded
    if opening {
      hoveredPeek = nil
      suppressPeekUntilHoverExit = false
      expanded = true
    }
    replyTo = id
    refresh()
    if opening { panel?.makeKey() }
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
      let session = model.existingSession(id), session.acceptsSends else { return }
    // A send that fails returns the text to the message box, so it never stays here as well.
    drafts[id] = nil
    session.send(text)
    back()
  }

  func canMessage(_ row: IslandActivity.Row) -> Bool {
    row.phase != .needsInput && model.unavailableAgentMessage(for: row.thread) == nil
  }

  func open(_ row: IslandActivity.Row) {
    guard expanded || activity.activePeek?.id == row.id, let current = model.threadInfo(for: row.id),
      let owner = IslandActivity.owner(of: current, in: model.threads) else { return }
    // Before collapsing, which keeps a reply open while it has text. Editing ends first so the field
    // can't write the text back.
    panel?.makeFirstResponder(nil)
    handOffDrafts(only: row.id)
    collapse()
    SubagentNavigator.shared.close()
    model.select(owner)
    if owner != current.id {
      SubagentNavigator.shared.open(.session(threadID: current.id), owner: owner)
    }
  }

  /// Moves typed replies into their threads' message boxes, which keep them. Nothing is sent.
  func handOffDrafts(only id: UUID? = nil) {
    for (thread, text) in drafts where id == nil || id == thread {
      drafts[thread] = nil
      if replyTo == thread { replyTo = nil }
      guard model.threadInfo(for: thread) != nil,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      model.insertIntoComposer(text, thread: thread, focus: false)
    }
  }

  func newThread() {
    guard expanded, let project = model.newThreadTarget else { return }
    collapse()
    model.showMainWindow()
    model.newThreadProject = project
  }

  private func pin(_ peek: IslandActivity.Peek) {
    let promptID: String? = if case .permission(let row) = peek { seenPermissions[row.id] } else { nil }
    hoveredPeek = (threadID: peek.id, promptID: promptID)
  }

  func setHovered(_ inside: Bool) {
    guard hovered != inside else { return }
    hovered = inside
    if inside {
      if !expanded, let peek = activity.activePeek {
        pin(peek)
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
    /// Display changes and wake can move the notch, so they also drop its cached geometry.
    func reposition(on name: Notification.Name, in center: NotificationCenter, forgetNotches: Bool) -> NSObjectProtocol {
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        Task { @MainActor [weak self] in
          if forgetNotches { self?.cachedNotches.removeAll() }
          self?.repositionAfterEnvironmentChange()
        }
      }
    }
    let workspace = NSWorkspace.shared.notificationCenter
    observers = [
      reposition(on: NSApplication.didChangeScreenParametersNotification, in: .default, forgetNotches: true),
      reposition(on: NSWorkspace.activeSpaceDidChangeNotification, in: workspace, forgetNotches: false),
      reposition(on: NSWorkspace.didWakeNotification, in: workspace, forgetNotches: true),
    ]
  }

  /// Snap immediately on Space/display changes, then re-verify after 160ms once macOS settles.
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
      let display = Self.displayID(for: screen)
      let id = display ?? UInt32(idx + 1)
      let frame = screen.frame
      let safeTop = screen.safeAreaInsets.top
      var left = screen.auxiliaryTopLeftArea
      var right = screen.auxiliaryTopRightArea

      // Cache valid notch bounds per display; Space transitions transiently report nil auxiliary areas.
      if safeTop > 0, let l = left, let r = right, !l.isEmpty, !r.isEmpty, r.minX > l.maxX {
        cachedNotches[id] = (frame: frame, safeTop: safeTop, left: l, right: r)
      } else if safeTop > 0, let cached = cachedNotches[id], cached.frame == frame, cached.safeTop == safeTop {
        left = cached.left
        right = cached.right
      }

      let isBuiltIn = display.map { CGDisplayIsBuiltin($0) != 0 } ?? false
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

    // Pin to the current display while hovered or expanded so edge pointer moves don't yank it.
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
