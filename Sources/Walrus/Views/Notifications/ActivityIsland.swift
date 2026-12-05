import AppKit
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
  @ObservationIgnored private var panel: IslandPanel?
  @ObservationIgnored private var hovered = false
  @ObservationIgnored private var observingSessions = false
  @ObservationIgnored private var stopped = false
  private let screen: () -> NSScreen?

  init(model: AppModel, screen: @escaping () -> NSScreen? = { NSScreen.screens.first }) {
    self.model = model
    self.screen = screen
  }

  /// Explicit turn ends are authoritative. An idle session may also be cancelled, stopped,
  /// prewarmed, or reattached, none of which should announce that a turn finished.
  func turnEnded(_ id: UUID, reason: String?) {
    completions[id] = model.config.island.showCompletions && reason != "cancelled" ? Date() : nil
    refresh()
  }

  /// Session observation drives content changes. The clock only expires finished
  /// announcements and keeps the panel positioned when the display changes.
  func tick(now: Date = Date()) {
    let peekFinished = activity.peek.flatMap { completions[$0.id] }.map {
      now.timeIntervalSince($0) >= IslandActivity.peekDuration
    } ?? false
    if peekFinished || completions.values.contains(where: { now.timeIntervalSince($0) >= IslandActivity.recentDuration }) {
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
    // React as soon as a direct or hosted session changes. The existing activity timer
    // still expires completion notices and picks up display changes while the app is idle.
    let finishes = completions, reply = replyTo
    func snapshot() -> IslandActivity {
      IslandActivity(threads: model.threads, completions: finishes, replyingTo: reply, now: now) {
        self.model.existingSession($0)?.status
      }
    }
    let next: IslandActivity
    if observingSessions {
      next = snapshot()
    } else {
      observingSessions = true
      next = withObservationTracking { snapshot() } onChange: { [weak self] in
        Task { @MainActor [weak self] in
          guard let self else { return }
          observingSessions = false
          refresh()
        }
      }
    }
    for row in next.rows where row.phase != .finished { completions[row.id] = nil }
    if next != activity { activity = next }
    if let id = replyTo, !next.rows.contains(where: { $0.id == id }) { replyTo = nil }
    updatePanel()
  }

  func stop() {
    stopped = true
    panel?.tearDown()
    panel = nil
  }

  func toggle() {
    if expanded { collapse(); return }
    expanded = true
    refresh()
    panel?.makeKey()
  }

  func collapse() {
    guard expanded else { return }
    expanded = false
    if let id = replyTo, drafts[id, default: ""].isEmpty { replyTo = nil }
    refresh()
  }

  func windowDidResignKey(_ notification: Notification) {
    collapse()
  }

  func compose(_ id: UUID) {
    guard expanded else { return }
    replyTo = id
    refresh()
  }

  /// AppKit keeps the field editor's original caret color while it owns the selection.
  /// Recolor it in place so a theme switch preserves the current draft and selection.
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
    guard expanded || activity.peek?.id == row.id, let current = model.threadInfo(for: row.id),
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
    if !expanded { updatePanel() }
  }

  private func updatePanel() {
    guard !stopped else { return }
    let visible = activity.visible(expanded: expanded, showWhenIdle: model.config.island.showWhenIdle)
    guard visible || panel?.isVisible == true else { return }
    guard let screen = screen() else {
      panel?.tearDown()
      panel = nil
      return
    }
    if !visible { hovered = false }
    let next = IslandLayout(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, safeTop: screen.safeAreaInsets.top,
      left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea,
      activity: activity, expanded: expanded, composing: replyTo != nil, hovered: hovered)
    if next != layout { layout = next }
    if panel == nil {
      panel = IslandPanel(layout: next, island: self)
      panel?.delegate = self
    }
    panel?.present(next, on: screen, visible: visible, expanded: expanded,
      animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
  }
}
