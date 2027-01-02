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
  private(set) var unsavedReplies: Set<UUID> = []
  private(set) var layout = IslandLayout()
  @ObservationIgnored private var completions: [UUID: Date] = [:]
  @ObservationIgnored private var permissionArrivals: [UUID: Date] = [:]
  /// Older hosts can reuse a prompt id on reconnect. Compare the request the user saw.
  @ObservationIgnored private var seenPermissions: [UUID: PermissionPrompt] = [:]
  @ObservationIgnored private var dismissedPeeks: Set<UUID> = []
  @ObservationIgnored private var hoveredPeek: (threadID: UUID, prompt: PermissionPrompt?)?
  /// Shrinking a banner can report a hover exit even when the pointer hasn't moved. Keep the
  /// next request away from the original button area until the pointer really leaves it.
  @ObservationIgnored private var suppressedArea: CGRect?
  @ObservationIgnored private var panel: IslandPanel?
  @ObservationIgnored private var hovered = false
  @ObservationIgnored private var observingSessions = false
  @ObservationIgnored private var refreshQueued = false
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
    scheduleRefresh()
  }

  /// A host delivery can finish many turns and change many statuses in one run-loop turn.
  /// Record each event immediately and project them together, unless a click needs them sooner.
  func scheduleRefresh() {
    guard !stopped, !refreshQueued else { return }
    refreshQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self, self.refreshQueued else { return }
      self.refresh()
    }
  }

  /// Expires peeks/completions, tracks active display changes, and guards against frame drift.
  func tick(now: Date = Date()) {
    if let panel {
      let pointer = NSEvent.mouseLocation
      if hovered, !panel.frame.contains(pointer) { setHovered(false) }
      if let area = suppressedArea, !area.contains(pointer) {
        suppressedArea = nil
        return refresh(now: now)
      }
    }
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
    refreshQueued = false
    if model.config.island.showCompletions {
      completions = completions.filter { now.timeIntervalSince($0.value) < IslandActivity.recentDuration }
    } else {
      completions.removeAll()
    }

    func readStatusesAndSnapshot() -> IslandActivity {
      let sessions = model.islandSessions
      var livePrompts: [UUID: PermissionPrompt] = [:]
      let threads = sessions.compactMap { id, session -> ThreadInfo? in
        guard let thread = model.threadInfo(for: id), !thread.isHidden, !thread.archived, thread.terminalHandoff != true,
          session.isBusy || completions[id] != nil || replyTo == id else { return nil }
        // A hosted answer hides its prompt before the status catches up. That gap isn't another
        // request and must never open a blank banner or reset the timer.
        if session.status == .needsInput, let prompt = session.permission {
          livePrompts[id] = prompt
          if seenPermissions[id] != prompt {
            permissionArrivals[id] = now
            dismissedPeeks.remove(id)
          }
        }
        return thread
      }
      seenPermissions = livePrompts
      permissionArrivals = permissionArrivals.filter { livePrompts[$0.key] != nil }
      dismissedPeeks = dismissedPeeks.filter { livePrompts[$0] != nil || completions[$0] != nil }

      func snapshot() -> IslandActivity {
        IslandActivity(
          threads: threads,
          completions: completions,
          permissionArrivals: permissionArrivals,
          dismissedPeeks: dismissedPeeks,
          showPermissionPeek: model.config.island.showPermissionPeek,
          pinnedPeekID: hoveredPeek?.threadID,
          suppressNewPeek: suppressedArea != nil,
          replyingTo: replyTo,
          now: now,
          lookup: model.threadInfo(for:),
          status: { sessions[$0]?.status })
      }
      let next = snapshot()
      // A finish can turn into a permission on the same thread, even before the prompt arrives.
      if let pinned = hoveredPeek,
        next.activePeek?.id != pinned.threadID || (next.permissionPeek != nil) != (pinned.prompt != nil)
          || livePrompts[pinned.threadID] != pinned.prompt
      {
        retirePeek()
        return snapshot()
      }
      return next
    }

    let next: IslandActivity
    if observingSessions {
      next = readStatusesAndSnapshot()
    } else {
      observingSessions = true
      next = withObservationTracking {
        readStatusesAndSnapshot()
      } onChange: { [weak self] in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.observingSessions = false
          self.scheduleRefresh()
        }
      }
    }

    for row in next.rows where row.phase != .finished { completions[row.id] = nil }
    // Pin a peek that appears under a resting pointer so it can't expire or swap mid-click.
    if hovered && !expanded && hoveredPeek == nil && suppressedArea == nil,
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
    panel?.makeFirstResponder(nil)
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
    suppressedArea = nil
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
    panel?.makeFirstResponder(nil)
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
    retirePeek()
    refresh()
  }

  private func retirePeek() {
    hoveredPeek = nil
    if hovered && !expanded { suppressedArea = panel?.frame.union(layout.frame) ?? .null }
  }

  func respond(rowID: UUID, prompt: PermissionPrompt, optionID: String) {
    guard let session = model.existingSession(rowID), session.permission == prompt,
      seenPermissions[rowID] == prompt, expanded || activity.permissionPeek?.id == rowID else { return }
    if hoveredPeek?.threadID == rowID { retirePeek() }
    session.respond(promptID: prompt.id, optionID: optionID)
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
      suppressedArea = nil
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
    guard let send = model.prepareSubmission(session, text: text, attachments: [], preservingComposer: true) else {
      unsavedReplies.insert(id)
      return
    }
    // A send that fails returns the text to the message box, so it never stays here as well.
    unsavedReplies.remove(id)
    drafts[id] = nil
    send()
    back()
  }

  func canMessage(_ row: IslandActivity.Row) -> Bool {
    row.phase != .needsInput && model.unavailableAgentMessage(for: row.thread) == nil
  }

  func open(_ row: IslandActivity.Row) {
    guard expanded || activity.activePeek?.id == row.id, let current = model.threadInfo(for: row.id),
      let owner = IslandActivity.owner(of: current, lookup: model.threadInfo(for:)) else { return }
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
      unsavedReplies.remove(thread)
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
    let prompt: PermissionPrompt? = if case .permission(let row) = peek { seenPermissions[row.id] } else { nil }
    hoveredPeek = (threadID: peek.id, prompt: prompt)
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
      let hadPin = hoveredPeek != nil || suppressedArea != nil
      hoveredPeek = nil
      if let area = suppressedArea, !area.contains(NSEvent.mouseLocation) { suppressedArea = nil }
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
