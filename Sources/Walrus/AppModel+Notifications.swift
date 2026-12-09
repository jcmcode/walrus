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
  @ObservationIgnored private let url: URL
  /// Set once the launch hooks (categories, the visible-thread watcher) are installed.
  @ObservationIgnored fileprivate var hooksStarted = false
  /// The thread last handled as visible, so layout changes that leave the same thread in
  /// front (a split being resized) don't mark it read or ask Notification Center again.
  @ObservationIgnored fileprivate var visibleThread: UUID?
  /// Which permission banner may still answer, per session. In memory only: banners from
  /// an earlier run can open their thread but never answer.
  @ObservationIgnored fileprivate var tickets = BannerTickets()
  /// For headless checks, which have no main window: treat it as holding the keyboard.
  @ObservationIgnored var assumesKeyWindow = false

  init(url: URL) {
    self.url = url
    state = NotificationState.load(from: url)
  }

  /// Whether `id` is muted. Each reader observes only its own thread, like the unread dot.
  subscript(muted id: UUID) -> Bool {
    access(keyPath: \Self.[muted: id])
    return state.isMuted(id)
  }

  func isMuted(_ thread: UUID) -> Bool { self[muted: thread] }

  /// `change` returns whether it changed anything; only then is the file rewritten.
  func update(_ change: (inout NotificationState) -> Bool) {
    var next = state
    guard change(&next) else { return }
    // Publish only the threads whose mute actually flipped.
    var flipped = Array(next.muted.symmetricDifference(state.muted))
    func apply() {
      guard let id = flipped.popLast() else { return state = next }
      withMutation(keyPath: \Self.[muted: id]) { apply() }
    }
    apply()
    next.save(to: url)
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
  /// A later banner with the same identifier replaces this one instead of stacking.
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
    // Whatever banner this session had was for an earlier prompt: it can no longer answer.
    notificationPrefs.tickets.revoke(session: info.id)
    // Hidden helpers (Ramble planner, Status) answer their own prompts; they never notify.
    guard !info.isHidden, info.isRamblePlanner != true, info.isStatusAgent != true else { return }
    let prompt = existingSession(info.id)?.permission
    let agent = agentName(info.agent)
    let summary = NotificationText.permission(agent: agent, permission: prompt, subagent: info.isSubagent)
    // Buttons only beside a banner that shows the whole request (see `PermissionSummary`).
    let answerable = summary.complete ? prompt : nil
    if info.isSubagent {
      guard let ownerID = IslandActivity.owner(of: info, in: threads), ownerID != info.id,
        let owner = threadInfo(for: ownerID), !isWatching(info.id)
      else { return }
      notifyThread(
        owner, kind: .needsInput, body: summary.body, session: info.id, prompt: answerable,
        evenIfWatching: true)
    } else {
      notifyThread(info, kind: .needsInput, body: summary.body, session: info.id, prompt: answerable)
    }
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

  /// The thread the user is looking at: the active pane, when the panes are what the main
  /// window shows and that window has the keyboard. Not while the Session Board, GitHub,
  /// the branch graph or a Ramble covers the workspace, and not while another window (a
  /// note, Settings) or another app is in front. This one answer decides whether an event
  /// is news (`notifyThread`) and what `threadBecameVisible` marks read and clears.
  var watchedThread: UUID? {
    guard showingWorkspace, let id = workspace.active, mainWindowHasKeyboard else { return nil }
    return id
  }

  /// A window is key only while its app is active, so this covers "Walrus is in front" too.
  var mainWindowHasKeyboard: Bool {
    if notificationPrefs.assumesKeyWindow { return true }
    guard let window = mainWindow else { return false }
    return window.isKeyWindow && window.isVisible && !window.isMiniaturized
  }

  private func isWatching(_ thread: UUID) -> Bool { watchedThread == thread }

  /// The one place a thread counts as seen: its unread entries are marked read and its
  /// banners leave Notification Center. Called when the active pane or the view over the
  /// workspace changes (every route: sidebar, pane click, project switch, keyboard), when
  /// the main window takes the keyboard, and when something asks for a thread by name
  /// (`select`). `force` handles it again even if it was already the visible thread: news
  /// can arrive for it while the window is not key.
  func threadBecameVisible(force: Bool = false) {
    // "Next thread needing attention" only continues its walk while the thread it landed
    // on stays in front.
    if let jump = attentionJump, jump.thread != workspace.active { attentionJump = nil }
    let prefs = notificationPrefs
    guard let id = watchedThread else {
      prefs.visibleThread = nil
      return
    }
    guard force || prefs.visibleThread != id else { return }
    prefs.visibleThread = id
    markThreadRead(id)
    clearBanners(thread: id)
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
        threadEvent: true))
    guard !Snapshots.isIsolatedRun, bannersEnabled(for: kind), !notificationPrefs.isMuted(thread.id)
    else { return }
    NSApp.requestUserAttention(.informationalRequest)
    let source = session ?? thread.id
    // A fresh ticket per banner: it, not the prompt's reusable id, is what a button sends back.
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
        identifier: source == thread.id
          ? "thread.\(thread.id.uuidString)" : "thread.\(thread.id.uuidString).\(source.uuidString)",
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
    BannerCenter.post(
      UNNotificationRequest(identifier: banner.identifier, content: content, trigger: nil), group: banner.group)
  }

  /// Take a thread's banners out of Notification Center: it has been opened (or muted), so
  /// they have nothing left to say. Matches on the group, which also covers its subagents'
  /// prompts, and stops any banner for it that is still on its way.
  func clearBanners(thread: UUID) {
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil else { return }
    BannerCenter.clear(group: thread.uuidString)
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
    notificationPrefs.update { $0.prune(keeping: Set(threads.map(\.id))) }
  }

  /// Some window took or lost the keyboard. Only the main window's own state matters, and
  /// it taking the keyboard is the user looking at its thread again. App activation alone
  /// is not: a note or terminal window may be the one in front.
  private func mainWindowKeyChanged() {
    let key = mainWindowHasKeyboard
    guard MainWindowFocus.shared.isKey != key else { return }
    MainWindowFocus.shared.isKey = key
    if key { threadBecameVisible(force: true) }
  }

  private func watchVisibleThread() {
    withObservationTracking {
      _ = workspace.active
      _ = showingWorkspace
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.threadBecameVisible()
        self?.watchVisibleThread()
      }
    }
  }

  /// A click on a banner or one of its buttons.
  func handleBanner(action: String?, userInfo: [AnyHashable: Any]) {
    switch BannerPayload.response(action: action, userInfo: userInfo) {
    case .open(let id):
      select(id)
    case .openURL(let url):
      if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    case .showApp:
      showMainWindow()
    case .answer(let sessionID, let threadID, let ticket, let optionID):
      answerFromBanner(session: sessionID, thread: threadID, ticket: ticket, optionID: optionID)
    case .ignore:
      break
    }
  }

  /// Runs in the background: nothing here may select a thread or show a window.
  private func answerFromBanner(session sessionID: UUID, thread threadID: UUID, ticket: String, optionID: String) {
    // Never for hidden helpers, even if a banner for one somehow existed: their prompts are
    // answered by the read-only policy, not by the user.
    guard let info = threadInfo(for: sessionID), !info.isHidden, info.isRamblePlanner != true,
      info.isStatusAgent != true, let session = existingSession(sessionID),
      // The banner must be filed where this session's banners are: under itself or its owner.
      threadID == sessionID || IslandActivity.owner(of: info, in: threads) == threadID
    else { return }
    let current = session.permission
    guard
      let option = notificationPrefs.tickets.redeem(
        session: sessionID, ticket: ticket, optionID: optionID, current: current),
      let current
    else {
      // Not the live banner for the prompt pending now (an earlier prompt's banner, one
      // from before a reconnect or relaunch). It answers nothing. If something is waiting,
      // say so with a fresh banner for that prompt.
      if current != nil { notifyNeedsInput(info) }
      return
    }
    // Always the prompt-id form: a hosted session forwards it to the host as-is, and both
    // ends ignore an id that is no longer pending.
    session.respond(promptID: current.id, optionID: option.id)
    settleBannerAnswer(session, prompt: current, thread: threadID)
    refreshActivity()
  }

  /// The feed's "needs input" entry is settled once the answer has been taken, not when it
  /// is sent: a hosted session only queues it for the session host, and puts the prompt
  /// back if the host never got it. Until one or the other shows, this waits.
  private func settleBannerAnswer(_ session: ThreadSession, prompt: PermissionPrompt, thread threadID: UUID) {
    if session.permission == prompt {
      // The answer did not arrive and the question is back. The banner is gone (its
      // button was pressed), so raise it again; the entry was never marked read.
      notifyNeedsInput(session.thread)
      refreshActivity()
      return
    }
    guard session.permission != nil || session.status != .needsInput else {
      // Sent, the prompt hidden, the host yet to confirm: look again when either changes.
      withObservationTracking {
        _ = session.permission
        _ = session.status
      } onChange: { [weak self, weak session] in
        Task { @MainActor in
          guard let self, let session else { return }
          self.settleBannerAnswer(session, prompt: prompt, thread: threadID)
        }
      }
      return
    }
    // Taken. The entry stays unread while something filed under the same thread is still
    // waiting (this session's next prompt, or another subagent's).
    let stillWaiting = threads.contains {
      ($0.id == threadID || IslandActivity.owner(of: $0, in: threads) == threadID)
        && existingSession($0.id)?.permission != nil
    }
    if !stillWaiting { markNeedsInputRead(thread: threadID) }
    refreshActivity()
  }

  private func markNeedsInputRead(thread: UUID) {
    for n in notifications.items where n.threadID == thread && n.kind == .needsInput && !n.read {
      markNotificationRead(n.id)
    }
  }

  // MARK: - Usage and GitHub

  /// Raise an alert when a usage window first crosses 90% (re-arms below 75%, or once the
  /// window has reset). The state is saved, so a relaunch does not repeat it.
  func checkUsageNotifications() {
    guard config.notifyUsage else { return }
    let snapshots = usageMonitor.snapshots
    var alerts: [UsageAlerts.Alert] = []
    notificationPrefs.update { state in
      let before = state.usage
      alerts = state.usage.check(snapshots)
      return state.usage != before
    }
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
private enum BannerCenter {
  private static let generations = BannerGenerations()

  static func post(_ req: UNNotificationRequest, group: String) {
    let center = UNUserNotificationCenter.current()
    let generation = generations.current(group)
    // Asked again at the last moment: the group may have been cleared while this waited.
    let add = {
      if generations.isCurrent(generation, for: group) { center.add(req) }
    }
    center.getNotificationSettings { settings in
      switch settings.authorizationStatus {
      case .notDetermined:
        center.requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
          if ok { add() }
        }
      case .authorized, .provisional:
        add()
      default: break
      }
    }
  }

  static func clear(group: String) {
    generations.invalidate(group)
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { delivered in
      let ids = delivered.filter { $0.request.content.threadIdentifier == group }.map(\.request.identifier)
      if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }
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
