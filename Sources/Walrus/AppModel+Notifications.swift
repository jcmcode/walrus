import AppKit
import Observation
import SwiftUI
@preconcurrency import UserNotifications
import WalrusCore

/// The GUI's own notification state (muted threads, usage alerts already raised), saved beside
/// `state.json`. Observable on its own so views that show a mute don't observe `AppModel`.
@MainActor
@Observable
final class NotificationPrefs {
  /// Not observed as a whole: views ask about one thread, so a change leaves other rows alone.
  @ObservationIgnored private(set) var state: NotificationState
  @ObservationIgnored private let store: NotificationStateStore
  /// Bumped on every local write, so an earlier reply never overwrites newer optimistic state.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored fileprivate var hooksStarted = false
  /// The sessions last handled as visible, so layout changes don't repeat the work.
  @ObservationIgnored fileprivate var visible: Set<UUID> = []
  /// Keeps a manual unread mark from immediately clearing while its chat remains selected.
  @ObservationIgnored var manualUnreadHold = ManualUnreadHold()
  /// Called whenever `state.manualUnread` changes so `AppModel` can update its per-row unread set.
  @ObservationIgnored var onManualUnreadChanged: (@MainActor () -> Void)?
  /// Memory only: banners from an earlier run can open their thread but never answer.
  @ObservationIgnored fileprivate var tickets = BannerTickets()
  /// For headless checks, which have no windows: treat the main window or viewer sheet as key.
  @ObservationIgnored var assumesKeyWindow = false
  @ObservationIgnored var assumesViewerSheet = false
  /// So each new sample is compared once with what is on disk, not only this process's copy.
  @ObservationIgnored fileprivate var usageSamplesChecked: [UsageSnapshot] = []
  /// When to retry after a usage write failed: the check runs every second.
  @ObservationIgnored fileprivate var usageRetryAfter: Date?

  init(url: URL) {
    store = NotificationStateStore(url: url)
    state = Snapshots.isIsolatedRun ? NotificationState() : store.load()
  }

  /// Each reader observes only its own thread.
  subscript(muted id: UUID) -> Bool {
    access(keyPath: \Self.[muted: id])
    return state.isMuted(id)
  }

  /// Invalidates only the threads whose mute flipped, and notifies `AppModel` if manual unread changed.
  private func publish(_ next: NotificationState) {
    let unreadChanged = next.manualUnread != state.manualUnread
    var flipped = Array(next.muted.symmetricDifference(state.muted))
    func apply() {
      guard let id = flipped.popLast() else { return state = next }
      withMutation(keyPath: \Self.[muted: id]) { apply() }
    }
    apply()
    if unreadChanged { onManualUnreadChanged?() }
  }

  /// Applies `change` in memory, then as a locked read-modify-write of the latest file off the main
  /// thread, so two Walrus processes don't overwrite each other. `completion` gets the disk result.
  func update<T: Sendable>(
    _ change: @escaping @Sendable (inout NotificationState) -> (changed: Bool, value: T),
    completion: (@MainActor (T) -> Void)? = nil, failed: (@MainActor () -> Void)? = nil
  ) {
    var optimistic = state
    let local = change(&optimistic)
    if local.changed { publish(optimistic) }
    guard !Snapshots.isIsolatedRun else {
      completion?(local.value)
      return
    }
    generation += 1
    let gen = generation
    store.modifyAsync(change) { [weak self] outcome in
      Task { @MainActor [weak self] in
        guard let self else { return }
        switch outcome {
        case .saved(let latest, let value):
          if self.generation == gen { self.publish(latest) }
          completion?(value)
        case .failed(let onDisk):
          if self.generation == gen { self.publish(onDisk) }
          failed?()
        }
      }
    }
  }

  /// `change` returns whether it changed anything; only then is the file rewritten.
  func update(_ change: @escaping @Sendable (inout NotificationState) -> Bool) {
    update { state in (change(&state), ()) }
  }

  /// Waits for queued writes before termination.
  func flush() {
    guard !Snapshots.isIsolatedRun else { return }
    store.flush()
  }

  /// Re-reads the file off the main thread for changes another Walrus process saved.
  func reload() {
    guard !Snapshots.isIsolatedRun else { return }
    let gen = generation
    store.loadAsync { [weak self] latest in
      Task { @MainActor [weak self] in
        guard let self, self.generation == gen else { return }
        self.publish(latest)
      }
    }
  }
}

/// Whether the main window holds the keyboard, observable (AppKit's `isKeyWindow` is not).
@MainActor
@Observable
final class MainWindowFocus {
  static let shared = MainWindowFocus()
  fileprivate(set) var isKey = false
}

struct Banner {
  /// A later banner with the same identifier replaces this one (see `BannerCenter`).
  var identifier: String
  var title: String
  var body: String
  /// Groups banners in Notification Center, and is what clearing a thread matches on.
  var group: String
  var userInfo: [String: String] = [:]
  var category: String?
}

extension AppModel {
  // MARK: - Thread events

  /// A subagent's prompt is filed under its owner, so it reaches the user even with the island off;
  /// the buttons still answer the subagent's own session.
  func notifyNeedsInput(_ reported: ThreadInfo) {
    let session = existingSession(reported.id)
    let prompt = session?.permission
    // An earlier prompt's banner can no longer answer; this very prompt's keeps its ticket.
    notificationPrefs.tickets.sync(session: reported.id, current: prompt)
    // On reattach the host can replay notices against a newer state. Only a
    // request that still needs an answer may raise a banner or mark a chat unread.
    guard let prompt, let info = threadForNotification(reported.id) else { return }
    let target: ThreadInfo
    if info.isSubagent {
      guard let ownerID = IslandActivity.owner(of: info, lookup: threadInfo(for:)), ownerID != info.id,
        let owner = threadInfo(for: ownerID), !isWatching(info.id)
      else { return }
      target = owner
    } else {
      target = info
    }
    let agent = agentName(info.agent)
    let summary = NotificationText.permission(
      agent: agent, permission: prompt, subagent: info.isSubagent, device: deviceLabel(info),
      threadCWD: folder(of: target), sessionCWD: folder(of: info))
    // Buttons only when the banner shows the whole command (`PermissionSummary`) and the answer is
    // sure to reach its prompt: an older host can reuse a prompt's id for a different request.
    let answerable = summary.complete && session?.hasUniquePromptIDs == true ? prompt : nil
    notifyThread(
      target, kind: .needsInput, body: summary.body, session: info.id, prompt: answerable,
      evenIfWatching: info.isSubagent)
  }

  /// Forgets tickets whose prompt was answered some other way or whose session is gone.
  func pruneBannerTickets() {
    guard !notificationPrefs.tickets.isEmpty else { return }
    notificationPrefs.tickets.prune { existingSession($0)?.permission }
  }

  /// The chat can change while a host reply or a system banner is waiting to be delivered.
  func threadForNotification(_ id: UUID) -> ThreadInfo? {
    guard let info = threadInfo(for: id), !info.isHidden, !info.archived, info.terminalHandoff != true else { return nil }
    return info
  }

  /// Keep the whole prompt for this check, including when the banner only
  /// offers Review. An old host may reuse its id for a different command.
  func permissionForBanner(_ prompt: PermissionPrompt?, session id: UUID, owner: UUID) -> Bool {
    guard let prompt, existingSession(id)?.permission == prompt,
      let current = threadForNotification(id) else { return false }
    return IslandActivity.owner(of: current, lookup: threadInfo(for:)) == owner
  }

  func notifyFinished(_ info: ThreadInfo) {
    let items = existingSession(info.id)?.items ?? []
    notifyThread(
      info, kind: .finished,
      body: NotificationText.finished(agent: agentName(info.agent), device: deviceLabel(info), items: items))
  }

  func notifyError(_ reported: ThreadInfo, _ message: String) {
    guard let info = threadForNotification(reported.id), !info.isSubagent else { return }
    notifyThread(
      info, kind: .error,
      body: NotificationText.error(agent: agentName(info.agent), device: deviceLabel(info), message: message))
  }

  /// The sessions the user is looking at: the active pane or the chat owning that terminal or
  /// browser (`WorkspaceLayout.watchedPane`), or the subagent in the viewer sheet. None while a
  /// board, the palette, or another window or app is in front. Decides whether an event is news
  /// (`notifyThread`) and what `threadBecameVisible` marks read and clears.
  var watchedSessions: Set<UUID> {
    guard showingWorkspace, !showPalette else { return [] }
    if mainWindowHasKeyboard {
      return watchedPane.map { [$0] } ?? []
    }
    if viewerSheetHasKeyboard, case .session(let child)? = SubagentNavigator.shared.path.last { return [child] }
    return []
  }

  /// The thread in the active pane, while it is being watched.
  var watchedThread: UUID? { mainWindowHasKeyboard ? watchedSessions.first : nil }

  /// A window is key only while its app is active, so this covers "Walrus is in front" too.
  var mainWindowHasKeyboard: Bool {
    if notificationPrefs.assumesViewerSheet { return false }
    if notificationPrefs.assumesKeyWindow { return true }
    guard let window = mainWindow else { return false }
    return window.isKeyWindow && window.isVisible && !window.isMiniaturized
  }

  private var viewerSheetHasKeyboard: Bool {
    if notificationPrefs.assumesViewerSheet { return true }
    guard let key = NSApp.keyWindow, let main = mainWindow else { return false }
    return key.sheetParent === main && main.isVisible && !main.isMiniaturized
  }

  private func isWatching(_ session: UUID) -> Bool { watchedSessions.contains(session) }

  /// The one place a session counts as seen. `force` repeats that for what was already in view:
  /// news can arrive while the window is not key.
  func threadBecameVisible(force: Bool = false) {
    // The walk continues only while its thread stays in front (or its own terminal or browser is).
    if let jump = attentionJump {
      let active = workspace.active
      if jump.thread != active, jump.thread != active.flatMap({ workspace.owner(of: $0) }) { attentionJump = nil }
    }
    let prefs = notificationPrefs
    prefs.manualUnreadHold.sync(currentChat: activeChat?.id)
    let watched = watchedSessions
    let seen = force ? watched : watched.subtracting(prefs.visible)
    prefs.visible = watched
    for id in seen { sessionSeen(id) }
  }

  private func sessionSeen(_ id: UUID) {
    guard let info = threadInfo(for: id), info.isSubagent,
      let owner = IslandActivity.owner(of: info, lookup: threadInfo(for:)), owner != id
    else {
      // Still settle real news for a held chat while keeping only its manual unread mark.
      markThreadRead(id, keepingManual: notificationPrefs.manualUnreadHold.shouldSkipClear(for: id))
      clearBanners(thread: id)
      return
    }
    // A subagent's events are filed under its owner. Seeing the subagent settles only its own.
    for n in notifications.items where n.threadID == owner && n.sessionID == id && !n.read {
      markNotificationRead(n.id)
    }
    clearBanners(thread: owner, session: id)
  }

  private func bannersEnabled(for kind: AppNotification.Kind) -> Bool {
    guard config.notifications else { return false }
    switch kind {
    case .needsInput: return config.notifyNeedsInput
    case .finished: return config.notifyFinished
    case .error: return config.notifyErrors
    case .ci, .review, .github: return config.notifyGitHub
    case .usage: return config.notifyUsage
    }
  }

  /// `thread` is where the event is filed (title, feed entry, mute, what a click opens); `session`
  /// is the one a permission prompt belongs to when that differs.
  private func notifyThread(
    _ thread: ThreadInfo, kind: AppNotification.Kind, body: String, session: UUID? = nil,
    prompt: PermissionPrompt? = nil, evenIfWatching: Bool = false
  ) {
    scheduleActivityRefresh()
    let watching = !evenIfWatching && isWatching(thread.id)
    // The feed records everything not being looked at: a mute only silences banners.
    guard !watching else { return }
    postNotification(
      AppNotification(
        kind: kind, title: thread.title, body: body, threadID: thread.id, agent: thread.agent,
        threadEvent: true, sessionID: session.flatMap { $0 == thread.id ? nil : $0 }))
    guard !Snapshots.isIsolatedRun, bannersEnabled(for: kind), !notificationPrefs[muted: thread.id]
    else { return }
    NSApp.requestUserAttention(.informationalRequest)
    let source = session ?? thread.id
    let pending = kind == .needsInput ? existingSession(source)?.permission : nil
    // A ticket, not the prompt's reusable id, is what a button sends back.
    let ticket = prompt.flatMap { prompt in
      BannerPayload.quickAnswers(for: prompt).map { _ in
        notificationPrefs.tickets.issue(session: source, prompt: prompt)
      }
    }
    let payload = BannerPayload.thread(thread.id, session: session, prompt: prompt, ticket: ticket)
    deliverBanner(
      Banner(
        // One per session: a subagent's prompt sits beside its owner's banner in the group.
        identifier: Self.bannerIdentifier(thread: thread.id, session: source),
        title: thread.title, body: body, group: thread.id.uuidString, userInfo: payload.userInfo,
        category: payload.actionable ? BannerPayload.permissionCategory : nil)
    ) { [weak self, id = thread.id] in
      if kind == .needsInput { return self?.permissionForBanner(pending, session: source, owner: id) == true }
      return self?.threadForNotification(id)?.isSubagent == false
    }
  }

  // MARK: - System banners

  /// Callers decide whether a banner is wanted.
  func deliverBanner(_ banner: Banner, stillWanted: @escaping @MainActor () -> Bool = { true }) {
    // UNUserNotificationCenter only works inside a .app bundle (not `swift run`).
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = banner.title
    content.body = banner.body
    content.threadIdentifier = banner.group
    if config.notifySound { content.sound = .default }
    content.userInfo = banner.userInfo
    if let category = banner.category { content.categoryIdentifier = category }
    BannerCenter.post(content, identifier: banner.identifier, group: banner.group, stillWanted: stillWanted)
  }

  private static func bannerIdentifier(thread: UUID, session: UUID) -> String {
    session == thread ? "thread.\(thread.uuidString)" : "thread.\(thread.uuidString).\(session.uuidString)"
  }

  /// Matches on the group, which covers subagents' prompts, and stops any banner still on its way.
  /// With `session`, only the banner that subagent raised.
  func clearBanners(thread: UUID, session: UUID? = nil) {
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil else { return }
    BannerCenter.clear(
      group: thread.uuidString, identifier: session.map { Self.bannerIdentifier(thread: thread, session: $0) })
  }

  /// The watcher runs unbundled too: it marks threads read. The banner category needs a bundle.
  func startNotificationHooks() {
    guard !Snapshots.isIsolatedRun, !notificationPrefs.hooksStarted else { return }
    notificationPrefs.hooksStarted = true
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.mainWindowKeyChanged() }
      }
    }
    // Another Walrus process sharing this store may have changed mutes or usage alerts.
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.notificationPrefs.reload()
        self?.retryWorktreeRecovery()
        self?.refreshMissingWorktrees()
        self?.projectSkills.refresh()
      }
    }
    // Keep a manually marked open chat unread across a relaunch until the user leaves and reopens it.
    if let active = activeChat, notificationPrefs.state.isManuallyUnread(active.id) {
      notificationPrefs.manualUnreadHold.hold(active.id, currentChat: active.id)
    }
    mainWindowKeyChanged()
    watchVisibleThread()
    // UNUserNotificationCenter only works inside a .app bundle (not `swift run`).
    guard Bundle.main.bundleIdentifier != nil else { return }
    // No `.foreground`: answering from a banner must not bring Walrus forward.
    let allow = UNNotificationAction(identifier: BannerPayload.allowAction, title: "Allow Once", options: [])
    let deny = UNNotificationAction(identifier: BannerPayload.denyAction, title: "Deny", options: [])
    UNUserNotificationCenter.current().setNotificationCategories([
      UNNotificationCategory(
        identifier: BannerPayload.permissionCategory, actions: [allow, deny], intentIdentifiers: [])
    ])
  }

  /// The main window taking the keyboard is the user looking at its thread; the viewer's sheet, at
  /// that subagent. App activation alone is neither: a note or terminal window may be in front.
  private func mainWindowKeyChanged() {
    let key = mainWindowHasKeyboard
    let gained = key && !MainWindowFocus.shared.isKey
    if MainWindowFocus.shared.isKey != key { MainWindowFocus.shared.isKey = key }
    threadBecameVisible(force: gained)
  }

  private func watchVisibleThread() {
    withObservationTracking {
      _ = workspace.active
      _ = workspace.zoomed
      _ = markdownCoveredPanes
      _ = showingWorkspace
      _ = showPalette
      _ = SubagentNavigator.shared.path
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.threadBecameVisible()
        self?.watchVisibleThread()
      }
    }
  }

  /// A saved notification can outlive its session: show it only if it still belongs to this chat.
  func openNotification(thread: UUID, session: UUID?) {
    guard isAvailable(thread) else { showMainWindow(); return }
    SubagentNavigator.shared.close()
    select(thread)
    if let session, session != thread, let child = threadInfo(for: session),
      IslandActivity.owner(of: child, lookup: threadInfo(for:)) == thread
    {
      SubagentNavigator.shared.open(.session(threadID: session), owner: thread)
    }
  }

  /// `completion` runs once the session has taken the answer or handed it back.
  func handleBanner(action: String?, userInfo: [AnyHashable: Any], completion: @escaping @MainActor () -> Void = {}) {
    switch BannerPayload.response(action: action, userInfo: userInfo) {
    case .open(let id, let session):
      openNotification(thread: id, session: session)
    case .openURL(let url):
      if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    case .showApp:
      showMainWindow()
    case .answer(let sessionID, let threadID, let ticket, let optionID):
      return answerFromBanner(
        session: sessionID, thread: threadID, ticket: ticket, optionID: optionID, completion: completion)
    case .ignore:
      break
    }
    completion()
  }

  /// Runs in the background: nothing here may select a thread or show a window.
  private func answerFromBanner(
    session sessionID: UUID, thread threadID: UUID, ticket: String, optionID: String,
    completion: @escaping @MainActor () -> Void
  ) {
    // Never for hidden helpers: the read-only policy answers their prompts, not the user.
    guard let info = threadInfo(for: sessionID), !info.isHidden, let session = existingSession(sessionID),
      session.hasUniquePromptIDs,
      // The banner must be filed where this session's banners are: under itself or its owner.
      threadID == sessionID || IslandActivity.owner(of: info, lookup: threadInfo(for:)) == threadID
    else { return completion() }
    let current = session.permission
    guard
      let option = notificationPrefs.tickets.redeem(
        session: sessionID, ticket: ticket, optionID: optionID, current: current),
      let current
    else {
      // Not the live banner for the pending prompt: it answers nothing and leaves the live one
      // alone. A new banner is raised only if none out there can answer what is waiting.
      if let current, !notificationPrefs.tickets.isLive(session: sessionID, prompt: current) {
        notifyNeedsInput(info)
      }
      return completion()
    }
    // The system waits on `completion` only so long: don't hold it past a slow answer.
    let done = BannerCompletion(completion)
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(8))
      done.fire()
    }
    session.respond(promptID: current.id, optionID: option.id)
    settleBannerAnswer(session, prompt: current, thread: threadID, done: done)
  }

  /// Settles the feed's "needs input" entry by what became of the answer, not by its having been
  /// sent. Taken: the session moved on. Handed back: the same prompt is pending, so its banner is
  /// raised again. A hidden prompt on a session still marked as needing input, or in error, is
  /// neither yet: the answer may be on its way to the host, or failing.
  private func settleBannerAnswer(
    _ session: ThreadSession, prompt: PermissionPrompt, thread threadID: UUID, done: BannerCompletion
  ) {
    if session.permission == prompt {
      // The banner is gone and its ticket used; the entry was never marked read.
      notifyNeedsInput(session.thread)
    } else if session.permission == nil, session.status == .needsInput || session.status == .error {
      withObservationTracking {
        _ = session.permission
        _ = session.status
      } onChange: { [weak self, weak session] in
        Task { @MainActor in
          guard let self, let session else { return done.fire() }
          self.settleBannerAnswer(session, prompt: prompt, thread: threadID, done: done)
        }
      }
      return
    } else if session.permission == nil {
      // Each session has its own entry, so another waiting subagent keeps its unread.
      markNeedsInputRead(thread: threadID, session: session.thread.id)
    }
    refreshActivity()
    done.fire()
  }

  private func markNeedsInputRead(thread: UUID, session: UUID) {
    let source = session == thread ? nil : session
    for n in notifications.items
    where n.threadID == thread && n.sessionID == source && n.kind == .needsInput && !n.read {
      markNotificationRead(n.id)
    }
  }

  // MARK: - Usage and GitHub

  /// Fires when a window first crosses 90%; re-arms below 75% or on reset. Saved across launches.
  func checkUsageNotifications() {
    guard config.notifyUsage else { return }
    let snapshots = usageMonitor.snapshots
    guard !snapshots.isEmpty else { return }
    let now = Date()
    if let retry = notificationPrefs.usageRetryAfter, now < retry { return }
    // Runs on every activity tick: skip disk I/O unless the samples are new or change our state. A
    // new sample always goes to the file: another Walrus process may have latched the window.
    let fresh = snapshots != notificationPrefs.usageSamplesChecked
    var probe = notificationPrefs.state.usage
    _ = probe.check(snapshots, now: now)
    guard fresh || probe != notificationPrefs.state.usage else { return }
    notificationPrefs.usageSamplesChecked = snapshots
    notificationPrefs.update { state in
      let before = state.usage
      let alerts = state.usage.check(snapshots, now: now)
      return (state.usage != before, alerts)
    } completion: { [weak self] alerts in
      guard let self else { return }
      notificationPrefs.usageRetryAfter = nil
      for alert in alerts {
        let name = agentName(alert.agent)
        let n = AppNotification(
          kind: .usage, title: "\(name) usage at \(Int(alert.percent.rounded()))%",
          body: NotificationText.usage(label: alert.label, resetsAt: alert.resetsAt), agent: alert.agent)
        postNotification(n)
        guard bannersEnabled(for: .usage) else { continue }
        deliverBanner(
          Banner(
            identifier: "usage.\(alert.agent).\(alert.label)", title: n.title, body: n.body, group: "usage"))
      }
    } failed: { [weak self] in
      // Try this sample again after a minute.
      guard let prefs = self?.notificationPrefs else { return }
      prefs.usageSamplesChecked = []
      prefs.usageRetryAfter = Date().addingTimeInterval(60)
    }
  }

  /// A pull request's CI or review state changed: feed entry plus a banner that opens it.
  func notifyGitHub(_ change: GitHubChanges.Change, project: String) {
    let body = "\(project): \(change.body)"
    postNotification(AppNotification(kind: change.kind, title: change.title, body: body, url: change.url))
    guard bannersEnabled(for: change.kind) else { return }
    deliverBanner(
      Banner(
        // A CI flip replaces the earlier CI banner.
        identifier: "github.\(change.kind.rawValue).\(change.url)", title: change.title, body: body,
        group: "github", userInfo: BannerPayload.link(change.url)))
  }

  // MARK: - Mute

  /// Muting silences a thread's system banners (and clears the ones showing); the in-app
  /// feed still records its events.
  func setMuted(_ on: Bool, thread: UUID) {
    notificationPrefs.update { $0.setMuted(on, thread: thread) }
    if on { clearBanners(thread: thread) }
  }

  // MARK: - Manual Unread

  var hasManualUnread: Bool { !notificationPrefs.state.manualUnread.isEmpty }

  /// Marks a thread unread (holding it while it stays the selected chat) or explicitly marks it
  /// read (clearing both manual unread and any unread feed items for that thread).
  func setManualUnread(_ on: Bool, thread: UUID) {
    if on {
      notificationPrefs.manualUnreadHold.hold(thread, currentChat: activeChat?.id)
      notificationPrefs.update { $0.setManuallyUnread(true, thread: thread) }
    } else {
      notificationPrefs.manualUnreadHold.release(thread)
      markThreadRead(thread)
      clearBanners(thread: thread)
    }
  }
}

/// The UserNotifications calls, one at a time per group and in order: a clear could otherwise run
/// between a post's last check and its add. Every posting has its own request id, so removing an
/// older one never takes a newer one with it.
@MainActor
private enum BannerCenter {
  /// A post asked for before a clear is not shown (`BannerGenerations`).
  private nonisolated static let generations = BannerGenerations()
  private static var tails: [String: (id: Int, task: Task<Void, Never>)] = [:]
  /// group → banner identifier → request ids. Notification Center's own list can lag behind an add.
  private static var posted: [String: [String: Set<String>]] = [:]
  /// The first posting also removes what an earlier run left showing, which `posted` doesn't know.
  private static var reconciled: Set<String> = []
  private static var sequence = 0

  private static func enqueue(_ group: String, _ work: @escaping @MainActor () async -> Void) {
    sequence += 1
    let id = sequence
    let previous = tails[group]?.task
    let task = Task { @MainActor in
      await previous?.value
      await work()
      if tails[group]?.id == id { tails[group] = nil }
    }
    tails[group] = (id, task)
  }

  static func post(
    _ content: UNNotificationContent, identifier: String, group: String, stillWanted: @escaping @MainActor () -> Bool
  ) {
    // A replacement arriving during an authorization or delivery lookup makes
    // the older post obsolete. Other sessions in the group are independent.
    let asked = (group: generations.current(group), banner: generations.invalidate(identifier))
    sequence += 1
    let requestID = BannerRequestID.make(identifier, sequence: sequence)
    enqueue(group) {
      let center = UNUserNotificationCenter.current()
      @MainActor func wanted() -> Bool {
        generations.isCurrent(asked.group, for: group) && generations.isCurrent(asked.banner, for: identifier) && stillWanted()
      }
      guard wanted(), await authorized(center), wanted() else { return }
      var earlier = posted[group]?[identifier] ?? []
      if !reconciled.contains(identifier) {
        // One from an earlier run may still be showing.
        for delivered in await center.deliveredNotifications()
        where delivered.request.content.threadIdentifier == group
          && BannerRequestID.belongs(delivered.request.identifier, to: identifier) {
          earlier.insert(delivered.request.identifier)
        }
        guard wanted() else { return }
        reconciled.insert(identifier)
      }
      remove(earlier, from: center)
      posted[group, default: [:]][identifier] = [requestID]
      try? await center.add(UNNotificationRequest(identifier: requestID, content: content, trigger: nil))
    }
  }

  /// Clears a group, or with `identifier` one banner in it.
  static func clear(group: String, identifier: String? = nil) {
    generations.invalidate(identifier ?? group)
    enqueue(group) {
      let center = UNUserNotificationCenter.current()
      var ids: Set<String>
      if let identifier {
        ids = posted[group]?[identifier] ?? []
        posted[group]?[identifier] = nil
      } else {
        ids = Set((posted[group] ?? [:]).values.joined())
        posted[group] = nil
      }
      // Banners from an earlier run are known only to Notification Center.
      for delivered in await center.deliveredNotifications()
      where delivered.request.content.threadIdentifier == group {
        let id = delivered.request.identifier
        if identifier.map({ BannerRequestID.belongs(id, to: $0) }) ?? true { ids.insert(id) }
      }
      remove(ids, from: center)
    }
  }

  private static func authorized(_ center: UNUserNotificationCenter) async -> Bool {
    switch await center.notificationSettings().authorizationStatus {
    case .notDetermined: return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    case .authorized, .provisional: return true
    default: return false
    }
  }

  private static func remove(_ ids: Set<String>, from center: UNUserNotificationCenter) {
    guard !ids.isEmpty else { return }
    center.removePendingNotificationRequests(withIdentifiers: Array(ids))
    center.removeDeliveredNotifications(withIdentifiers: Array(ids))
  }
}

/// Called once: when the answer settles, or after a few seconds.
@MainActor
private final class BannerCompletion {
  private var completion: (@MainActor () -> Void)?
  init(_ completion: @escaping @MainActor () -> Void) { self.completion = completion }

  func fire() {
    completion?()
    completion = nil
  }
}

// MARK: - Views

struct ThreadMuteMenuItem: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    let muted = model.notificationPrefs[muted: thread.id]
    Button(muted ? "Unmute Notifications" : "Mute Notifications") {
      model.setMuted(!muted, thread: thread.id)
    }
  }
}

struct ThreadUnreadMenuItem: View {
  let model: AppModel
  let thread: ThreadInfo

  var body: some View {
    let unread = model[unread: thread.id]
    Button(unread ? "Mark as Read" : "Mark as Unread") {
      model.setManualUnread(!unread, thread: thread.id)
    }
  }
}

/// Reads only its own thread's mute, so rows aren't tied to each other's.
struct ThreadMutedGlyph: View {
  @Environment(AppModel.self) private var model
  let thread: UUID

  var body: some View {
    if model.notificationPrefs[muted: thread] {
      Image(systemName: "bell.slash")
        .font(.system(size: 9))
        .foregroundStyle(Theme.textFaint)
        .padding(.trailing, 7)
        .help("Notifications muted")
        .accessibilityLabel("Notifications muted")
    }
  }
}

struct NotificationEventToggles: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Group {
      Toggle("When an agent needs input", isOn: $model.config.notifyNeedsInput)
      Toggle("When an agent finishes", isOn: $model.config.notifyFinished)
      Toggle("When an agent hits an error", isOn: $model.config.notifyErrors)
    }
    .padding(.leading, 18)
    .disabled(!model.config.notifications)
  }
}
