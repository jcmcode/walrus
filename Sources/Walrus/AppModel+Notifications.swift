import AppKit
import Observation
import SwiftUI
@preconcurrency import UserNotifications
import WalrusCore

/// The GUI's own notification state (`NotificationState`: muted threads, usage alerts already
/// raised), saved beside `state.json`. Observable on its own so the few views that show a
/// mute read it without observing `AppModel`.
@MainActor
@Observable
final class NotificationPrefs {
  /// Not observed as a whole: a view asks about one thread (`[muted:]`), so muting a thread
  /// or saving a usage alert doesn't invalidate every sidebar row's glyph.
  @ObservationIgnored private(set) var state: NotificationState
  @ObservationIgnored private let store: NotificationStateStore
  /// Bumped on every local write so an earlier write's or reload's reply never overwrites a
  /// newer optimistic state.
  @ObservationIgnored private var generation = 0
  /// Set once the launch hooks (categories, the visible-thread watcher) are installed.
  @ObservationIgnored fileprivate var hooksStarted = false
  /// The sessions last handled as visible, so layout changes that leave the same thread in
  /// front (a split being resized) don't mark it read or ask Notification Center again.
  @ObservationIgnored fileprivate var visible: Set<UUID> = []
  /// A forced settle asked for while the markdown panel's coverage was pending, for when
  /// it reports (`threadBecameVisible`).
  @ObservationIgnored fileprivate var forceWhenCovered = false
  /// Which permission banner may still answer, per session. In memory only: banners from
  /// an earlier run can open their thread but never answer.
  @ObservationIgnored fileprivate var tickets = BannerTickets()
  /// For headless checks, which have no windows: treat the main window, or the subagent
  /// viewer sheet over it, as holding the keyboard.
  @ObservationIgnored var assumesKeyWindow = false
  @ObservationIgnored var assumesViewerSheet = false
  /// The usage samples last checked against the file (`checkUsageNotifications`), so each
  /// new sample is checked once against what is on disk, not only against this process's copy.
  @ObservationIgnored fileprivate var usageSamplesChecked: [UsageSnapshot] = []
  /// After a usage write failed (the lock or the file), when to try again: the check runs
  /// every second and would otherwise retry the failing write each time.
  @ObservationIgnored fileprivate var usageRetryAfter: Date?

  init(url: URL) {
    store = NotificationStateStore(url: url)
    state = Snapshots.isIsolatedRun ? NotificationState() : store.load()
  }

  /// Whether `id` is muted. Each reader observes only its own thread, like the unread dot.
  subscript(muted id: UUID) -> Bool {
    access(keyPath: \Self.[muted: id])
    return state.isMuted(id)
  }

  func isMuted(_ thread: UUID) -> Bool { self[muted: thread] }

  /// Publish `next`, invalidating only the threads whose mute actually flipped.
  private func publish(_ next: NotificationState) {
    var flipped = Array(next.muted.symmetricDifference(state.muted))
    func apply() {
      guard let id = flipped.popLast() else { return state = next }
      withMutation(keyPath: \Self.[muted: id]) { apply() }
    }
    apply()
  }

  /// Apply `change` optimistically in memory, then run it as a locked read-modify-write
  /// against the latest file off the main thread so two Walrus processes don't overwrite
  /// each other. `completion` receives the value computed against the on-disk state.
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

  /// Wait for queued writes to finish before termination.
  func flush() {
    guard !Snapshots.isIsolatedRun else { return }
    store.flush()
  }

  /// Re-read the file off the main thread to pick up changes another Walrus process saved.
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

/// Whether the main window holds the keyboard, as something views and menus can observe
/// (AppKit's `isKeyWindow` is not). Kept current by `AppModel.startNotificationHooks`.
@MainActor
@Observable
final class MainWindowFocus {
  static let shared = MainWindowFocus()
  fileprivate(set) var isKey = false
}

/// One system banner, whatever raised it.
struct Banner {
  /// A later banner with the same identifier replaces this one instead of stacking. Each
  /// posting gets its own request id under it (see `BannerCenter`).
  var identifier: String
  var title: String
  var body: String
  /// Groups banners in Notification Center, and is what clearing a thread matches on.
  var group: String
  var userInfo: [String: String] = [:]
  var category: String?
}

extension AppModel {
  static func notificationStateURL(_ store: Store) -> URL {
    store.stateURL.deletingLastPathComponent().appendingPathComponent("notification-state.json")
  }

  // MARK: - Thread events

  /// A session is blocked on a permission prompt. A subagent's prompt is filed under the
  /// thread that owns it (the one in the sidebar), so it reaches the user even with the
  /// island off; the banner's buttons still answer the subagent's own session.
  func notifyNeedsInput(_ info: ThreadInfo) {
    let session = existingSession(info.id)
    let prompt = session?.permission
    // A banner for an earlier prompt can no longer answer. One for this very prompt (the
    // notice replayed, or raised again after a stale click) keeps its ticket, so the
    // banner already on screen still works.
    notificationPrefs.tickets.sync(session: info.id, current: prompt)
    // Hidden helpers (Ramble planner, Status) answer their own prompts; they never notify.
    guard !info.isHidden, info.isRamblePlanner != true, info.isStatusAgent != true else { return }
    let target: ThreadInfo
    if info.isSubagent {
      guard let ownerID = IslandActivity.owner(of: info, in: threads), ownerID != info.id,
        let owner = threadInfo(for: ownerID), !isWatching(info.id)
      else { return }
      target = owner
    } else {
      target = info
    }
    let agent = agentName(info.agent)
    let summary = NotificationText.permission(
      agent: agent, permission: prompt, subagent: info.isSubagent,
      threadCWD: target.cwd, sessionCWD: info.cwd)
    // Buttons only beside a banner that shows the whole command (see `PermissionSummary`),
    // and only where an answer is sure to reach the prompt it was shown for.
    let answerable = summary.complete && session.map(sessionSupportsBannerAnswers) == true ? prompt : nil
    notifyThread(
      target, kind: .needsInput, body: summary.body, session: info.id, prompt: answerable,
      evenIfWatching: info.isSubagent)
  }

  /// Whether Allow Once / Deny may be offered for this session's prompts. A direct session
  /// answers the exact pending request. A hosted one sends the session host only a prompt
  /// id. An older host uses the adapter's request id, which a reconnected adapter can reuse
  /// for a different request, so its banners open the thread instead; a host that lists
  /// `uniquePromptIDs` mints an id per prompt, which a stale answer can never match.
  func sessionSupportsBannerAnswers(_ session: ThreadSession) -> Bool {
    session.hasUniquePromptIDs
  }

  /// Forget tickets whose prompt was answered some other way or whose session is gone.
  /// Runs with the activity refresh; nothing to do while no banner with buttons is out.
  func pruneBannerTickets() {
    guard !notificationPrefs.tickets.isEmpty else { return }
    notificationPrefs.tickets.prune { existingSession($0)?.permission }
  }

  func notifyFinished(_ info: ThreadInfo) {
    let agent = agentName(info.agent)
    let items = existingSession(info.id)?.items ?? []
    notifyThread(info, kind: .finished, body: NotificationText.finished(agent: agent, items: items))
  }

  func notifyError(_ info: ThreadInfo, _ message: String) {
    let agent = agentName(info.agent)
    notifyThread(info, kind: .error, body: NotificationText.error(agent: agent, message: message))
  }

  /// The sessions the user is looking at. With the main window holding the keyboard that
  /// is the active pane (a thread, or a subagent docked as a pane), or the chat the active
  /// pane belongs to when it is that chat's own terminal or browser beside it
  /// (`WorkspaceLayout.watchedPane`). Wherever in the window the keyboard is (the sidebar,
  /// the inspector, the markdown panel), that pane counts while it is in view: not when the
  /// markdown panel lies over it, nor behind another zoomed pane. With the subagent
  /// viewer sheet holding the keyboard, the subagent the sheet shows. Nothing while the Session
  /// Board, GitHub, the branch graph or a Ramble covers the workspace, while the command
  /// palette is open over it, or while another window (a note, Settings) or another app
  /// is in front. This one answer decides whether an event is news (`notifyThread`) and
  /// what `threadBecameVisible` marks read and clears.
  var watchedSessions: Set<UUID> {
    guard showingWorkspace, !showPalette else { return [] }
    if mainWindowHasKeyboard {
      // Until the markdown panel has measured this layout, nothing is known to be in view.
      guard !markdownCoveragePending else { return [] }
      return workspace.watchedPane(covered: markdownCoveredPanes).map { [$0] } ?? []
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

  /// The key window is a sheet on the main window (the subagent viewer is one).
  private var viewerSheetHasKeyboard: Bool {
    if notificationPrefs.assumesViewerSheet { return true }
    guard let key = NSApp.keyWindow, let main = mainWindow else { return false }
    return key.sheetParent === main && main.isVisible && !main.isMiniaturized
  }

  private func isWatching(_ session: UUID) -> Bool { watchedSessions.contains(session) }

  /// The one place a session counts as seen: its unread entries are marked read and its
  /// banners leave Notification Center. Called when the active pane, the view over the
  /// workspace, the palette or the subagent viewer changes (every route: sidebar, pane
  /// click, project switch, keyboard), when a window takes or loses the keyboard, and when
  /// something asks for a thread by name (`select`). `force` handles what is in view again
  /// even if it already was: news can arrive for it while the window is not key.
  func threadBecameVisible(force: Bool = false) {
    // "Next thread needing attention" only continues its walk while the thread it landed
    // on stays in front. (Its own terminal or browser taking the focus is not leaving it.)
    if let jump = attentionJump {
      let active = workspace.active
      if jump.thread != active, jump.thread != active.flatMap({ workspace.owner(of: $0) }) { attentionJump = nil }
    }
    let prefs = notificationPrefs
    // The markdown panel hasn't reported what it covers in this layout yet (a project
    // switch, say): settle nothing until it has. Its report runs this again, once, and
    // then with the force a call made meanwhile asked for (`select` of the thread in front).
    if mainWindowHasKeyboard, markdownCoveragePending {
      prefs.forceWhenCovered = prefs.forceWhenCovered || force
      return
    }
    let forced = force || prefs.forceWhenCovered
    prefs.forceWhenCovered = false
    let watched = watchedSessions
    let seen = forced ? watched : watched.subtracting(prefs.visible)
    prefs.visible = watched
    for id in seen { sessionSeen(id) }
  }

  private func sessionSeen(_ id: UUID) {
    guard let info = threadInfo(for: id), info.isSubagent,
      let owner = IslandActivity.owner(of: info, in: threads), owner != id
    else {
      markThreadRead(id)
      clearBanners(thread: id)
      return
    }
    // A subagent's events are filed under its owner. Seeing the subagent settles its own,
    // and only its own: the owner's entries and its other subagents' stay.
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

  /// `thread` is where the event is filed (title, feed entry, mute, what a click opens);
  /// `session` is the session a permission prompt belongs to when that differs.
  private func notifyThread(
    _ thread: ThreadInfo, kind: AppNotification.Kind, body: String, session: UUID? = nil,
    prompt: PermissionPrompt? = nil, evenIfWatching: Bool = false
  ) {
    refreshActivity()
    let watching = !evenIfWatching && isWatching(thread.id)
    // The in-app feed records everything except what you're looking at right now, muted
    // threads included: a mute silences banners, it doesn't hide what happened.
    guard !watching else { return }
    postNotification(
      AppNotification(
        kind: kind, title: thread.title, body: body, threadID: thread.id, agent: thread.agent,
        threadEvent: true, sessionID: session.flatMap { $0 == thread.id ? nil : $0 }))
    guard !Snapshots.isIsolatedRun, bannersEnabled(for: kind), !notificationPrefs.isMuted(thread.id)
    else { return }
    NSApp.requestUserAttention(.informationalRequest)
    let source = session ?? thread.id
    // A ticket, not the prompt's reusable id, is what a button sends back.
    let ticket = prompt.flatMap { prompt in
      BannerPayload.quickAnswers(for: prompt).map { _ in
        notificationPrefs.tickets.issue(session: source, prompt: prompt)
      }
    }
    let payload = BannerPayload.thread(thread.id, session: session, prompt: prompt, ticket: ticket)
    deliverBanner(
      Banner(
        // One banner per session: a finished turn replaces its own "needs input", and a
        // subagent's prompt sits beside its owner's banner in the same group.
        identifier: Self.bannerIdentifier(thread: thread.id, session: source),
        title: thread.title, body: body, group: thread.id.uuidString, userInfo: payload.userInfo,
        category: payload.actionable ? BannerPayload.permissionCategory : nil))
  }

  // MARK: - System banners

  /// Post a system banner. Callers decide whether one is wanted; this only knows how.
  func deliverBanner(_ banner: Banner) {
    // UNUserNotificationCenter only works inside a .app bundle (not `swift run`).
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = banner.title
    content.body = banner.body
    content.threadIdentifier = banner.group
    if config.notifySound { content.sound = .default }
    content.userInfo = banner.userInfo
    if let category = banner.category { content.categoryIdentifier = category }
    BannerCenter.post(content, identifier: banner.identifier, group: banner.group)
  }

  private static func bannerIdentifier(thread: UUID, session: UUID) -> String {
    session == thread ? "thread.\(thread.uuidString)" : "thread.\(thread.uuidString).\(session.uuidString)"
  }

  /// Take a thread's banners out of Notification Center: it has been opened (or muted), so
  /// they have nothing left to say. Matches on the group, which also covers its subagents'
  /// prompts, and stops any banner for it that is still on its way. With `session`, only
  /// the banner one of its subagents raised (that subagent was seen, the thread was not).
  func clearBanners(thread: UUID, session: UUID? = nil) {
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil else { return }
    BannerCenter.clear(
      group: thread.uuidString, identifier: session.map { Self.bannerIdentifier(thread: thread, session: $0) })
  }

  /// Install the launch-time pieces: watching which thread is in front (in every real
  /// run, bundled or not: it is what marks threads read), and for a bundle the Allow /
  /// Deny banner category.
  func startNotificationHooks() {
    guard !Snapshots.isIsolatedRun, !notificationPrefs.hooksStarted else { return }
    notificationPrefs.hooksStarted = true
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.mainWindowKeyChanged() }
      }
    }
    // Another Walrus process sharing this store (e.g. installed + dev build) may have
    // updated mutes or usage alerts while this window was in the background.
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.notificationPrefs.reload()
        self?.refreshMissingWorktrees()
      }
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

  /// Some window took or lost the keyboard. The main window taking it is the user looking
  /// at its thread again; the subagent viewer's sheet taking it is them looking at that
  /// subagent. App activation alone is neither: a note or terminal window may be in front.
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
      _ = markdownCoveragePending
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

  /// A click on a banner or one of its buttons. `completion` runs once the click has been
  /// dealt with: for an answer, when the session has taken it or handed it back.
  func handleBanner(action: String?, userInfo: [AnyHashable: Any], completion: @escaping @MainActor () -> Void = {}) {
    switch BannerPayload.response(action: action, userInfo: userInfo) {
    case .open(let id):
      select(id)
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
    // Never for hidden helpers, even if a banner for one somehow existed: their prompts are
    // answered by the read-only policy, not by the user.
    guard let info = threadInfo(for: sessionID), !info.isHidden, info.isRamblePlanner != true,
      info.isStatusAgent != true, let session = existingSession(sessionID),
      sessionSupportsBannerAnswers(session),
      // The banner must be filed where this session's banners are: under itself or its owner.
      threadID == sessionID || IslandActivity.owner(of: info, in: threads) == threadID
    else { return completion() }
    let current = session.permission
    guard
      let option = notificationPrefs.tickets.redeem(
        session: sessionID, ticket: ticket, optionID: optionID, current: current),
      let current
    else {
      // Not the live banner for the prompt pending now (an earlier prompt's banner, one
      // from before a reconnect or relaunch). It answers nothing, and it leaves the live
      // banner alone. Only if nothing out there can answer what is waiting is a banner
      // raised for it.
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

  /// Settle the feed's "needs input" entry by what became of the answer, not by its having
  /// been sent. Taken: the session moved on (to work, or to its next prompt). Handed back:
  /// the same prompt is pending again, so a banner is raised for it again. A hidden prompt
  /// on a session still marked as needing input, or in error, is neither yet: that is what
  /// an answer on its way to the session host looks like, and also one that is failing.
  private func settleBannerAnswer(
    _ session: ThreadSession, prompt: PermissionPrompt, thread threadID: UUID, done: BannerCompletion
  ) {
    if session.permission == prompt {
      // The banner is gone (its button was pressed) and its ticket used; the entry was
      // never marked read.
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
      // Each session has its own entry under the thread, so another subagent still
      // waiting keeps its own unread.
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

  /// Raise an alert when a usage window first crosses 90% (re-arms below 75%, or once the
  /// window has reset). The state is saved, so a relaunch does not repeat it.
  func checkUsageNotifications() {
    guard config.notifyUsage else { return }
    let snapshots = usageMonitor.snapshots
    guard !snapshots.isEmpty else { return }
    let now = Date()
    if let retry = notificationPrefs.usageRetryAfter, now < retry { return }
    // Runs on every activity tick: skip disk I/O unless the samples are new or would change
    // our usage state. A new sample goes to the file even when this process's copy says
    // nothing changes: another Walrus process may have latched the window since, and the
    // sample may be what re-arms it there.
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
      // Try this sample again, but not before a minute is up.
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
        // One banner per pull request and kind: a CI flip replaces the earlier CI banner.
        identifier: "github.\(change.kind.rawValue).\(change.url)", title: change.title, body: body,
        group: "github", userInfo: BannerPayload.link(change.url)))
  }

  // MARK: - Mute

  func isMuted(_ thread: UUID) -> Bool { notificationPrefs.isMuted(thread) }

  /// Muting silences a thread's system banners (and clears the ones showing); the in-app
  /// feed still records its events.
  func setMuted(_ on: Bool, thread: UUID) {
    notificationPrefs.update { $0.setMuted(on, thread: thread) }
    if on { clearBanners(thread: thread) }
  }
}

/// The UserNotifications calls. Their completion handlers run on arbitrary queues, so they
/// live outside the main-actor model and touch nothing but the notification center.
/// The UserNotifications calls, one at a time per group (a thread's banners, "usage",
/// "github"). Posting waits on Notification Center (settings, perhaps the permission
/// dialog), so without an order a clear could run between a post's last check and its
/// add and find nothing to remove, or remove a newer banner than the one it was for. Each
/// group runs its posts and clears strictly in the order they were asked for, a post
/// finishing its add before the next step starts. Every posting has its own request id,
/// so removing an older one can never take a newer one with it.
@MainActor
private enum BannerCenter {
  /// A post asked for before a clear is not worth showing at all (`BannerGenerations`).
  private nonisolated static let generations = BannerGenerations()
  private static var tails: [String: (id: Int, task: Task<Void, Never>)] = [:]
  /// Request ids posted this run: group → banner identifier → ids. Clearing removes these
  /// as well as what Notification Center lists, which can lag behind an add.
  private static var posted: [String: [String: Set<String>]] = [:]
  /// Banner identifiers already posted this run. The first posting of one also removes what
  /// Notification Center still shows for it from an earlier run, which `posted` doesn't know.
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

  static func post(_ content: UNNotificationContent, identifier: String, group: String) {
    let asked = (group: generations.current(group), banner: generations.current(identifier))
    sequence += 1
    let requestID = BannerRequestID.make(identifier, sequence: sequence)
    enqueue(group) {
      let center = UNUserNotificationCenter.current()
      func wanted() -> Bool {
        generations.isCurrent(asked.group, for: group) && generations.isCurrent(asked.banner, for: identifier)
      }
      guard wanted(), await authorized(center), wanted() else { return }
      // Replace this banner's earlier posting, as one shared request id used to.
      var earlier = posted[group]?[identifier] ?? []
      if reconciled.insert(identifier).inserted {
        // The first posting this run: one from an earlier run may still be showing.
        for delivered in await center.deliveredNotifications()
        where delivered.request.content.threadIdentifier == group
          && BannerRequestID.belongs(delivered.request.identifier, to: identifier) {
          earlier.insert(delivered.request.identifier)
        }
        // Cleared while Notification Center answered: this post is no longer wanted (the
        // clear, queued behind it, removes what was delivered).
        guard wanted() else { return }
      }
      remove(earlier, from: center)
      posted[group, default: [:]][identifier] = [requestID]
      try? await center.add(UNNotificationRequest(identifier: requestID, content: content, trigger: nil))
    }
  }

  /// Clear a group, or with `identifier` one banner in it.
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
      // Also banners from an earlier run, which only Notification Center knows about.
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

/// A banner response's completion handler, called once: when the answer settles, or after
/// a few seconds if it has not.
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

/// "Mute Notifications" / "Unmute Notifications" for a thread's context menu.
struct ThreadMuteMenuItem: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    let muted = model.isMuted(thread.id)
    Button(muted ? "Unmute Notifications" : "Mute Notifications") {
      model.setMuted(!muted, thread: thread.id)
    }
  }
}

/// A small bell-slash on a muted thread's sidebar row. Reads only its own thread's mute, so
/// rows are not tied to anything else in the model, nor to each other's mutes.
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

/// The per-event switches under the master notifications toggle in Settings.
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
