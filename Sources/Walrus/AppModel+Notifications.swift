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
  private(set) var state: NotificationState
  @ObservationIgnored private let url: URL
  /// Set once the launch hooks (categories, banner clearing) are installed.
  @ObservationIgnored fileprivate var hooksStarted = false
  /// The selection whose banners were last cleared, so unrelated layout changes don't ask
  /// Notification Center again.
  @ObservationIgnored fileprivate var clearedSelection: UUID?

  init(url: URL) {
    self.url = url
    state = NotificationState.load(from: url)
  }

  func isMuted(_ thread: UUID) -> Bool { state.isMuted(thread) }

  /// `change` returns whether it changed anything; only then is the file rewritten.
  func update(_ change: (inout NotificationState) -> Bool) {
    var next = state
    guard change(&next) else { return }
    state = next
    next.save(to: url)
  }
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
    // Hidden helpers (Ramble planner, Status) answer their own prompts; they never notify.
    guard !info.isHidden, info.isRamblePlanner != true, info.isStatusAgent != true else { return }
    let prompt = existingSession(info.id)?.permission
    let agent = agentName(info.agent)
    if info.isSubagent {
      guard let ownerID = IslandActivity.owner(of: info, in: threads), ownerID != info.id,
        let owner = threadInfo(for: ownerID), !isWatching(info.id)
      else { return }
      notifyThread(
        owner, kind: .needsInput,
        body: NotificationText.needsInput(agent: agent, permission: prompt, subagent: true),
        session: info.id, prompt: prompt, evenIfWatching: true)
    } else {
      notifyThread(
        info, kind: .needsInput, body: NotificationText.needsInput(agent: agent, permission: prompt),
        session: info.id, prompt: prompt)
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

  /// Whether the user is looking at this very thread right now.
  private func isWatching(_ thread: UUID) -> Bool {
    NSApp.isActive && kanbanProject == nil && gitGraphProject == nil && selection == thread
      && isMainWindowVisible && mainWindow?.isKeyWindow == true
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
      AppNotification(kind: kind, title: thread.title, body: body, threadID: thread.id, agent: thread.agent))
    guard !Snapshots.isIsolatedRun, bannersEnabled(for: kind), !notificationPrefs.isMuted(thread.id)
    else { return }
    NSApp.requestUserAttention(.informationalRequest)
    let payload = BannerPayload.thread(thread.id, session: session, prompt: prompt)
    let source = session ?? thread.id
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
    BannerCenter.post(UNNotificationRequest(identifier: banner.identifier, content: content, trigger: nil))
  }

  /// Take a thread's banners out of Notification Center: it has been opened, so they have
  /// nothing left to say. Matches on the group, which also covers its subagents' prompts.
  func clearBanners(thread: UUID) {
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil else { return }
    BannerCenter.clear(group: thread.uuidString)
  }

  /// Install the launch-time pieces: the Allow / Deny category, and clearing a thread's
  /// banners when it is opened. Opening is watched at the source (`selection` changing, or
  /// the app coming forward on a thread) so every route counts, whichever code selected it.
  func startNotificationHooks() {
    guard !Snapshots.isIsolatedRun, Bundle.main.bundleIdentifier != nil, !notificationPrefs.hooksStarted
    else { return }
    notificationPrefs.hooksStarted = true
    // No `.foreground`: answering from a banner must not bring Walrus forward.
    let allow = UNNotificationAction(identifier: BannerPayload.allowAction, title: "Allow Once", options: [])
    let deny = UNNotificationAction(identifier: BannerPayload.denyAction, title: "Deny", options: [])
    UNUserNotificationCenter.current().setNotificationCategories([
      UNNotificationCategory(
        identifier: BannerPayload.permissionCategory, actions: [allow, deny], intentIdentifiers: [])
    ])
    notificationPrefs.update { $0.prune(keeping: Set(threads.map(\.id))) }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.clearBannersForOpenThread(force: true) }
    }
    watchSelectionForBanners()
  }

  private func watchSelectionForBanners() {
    withObservationTracking {
      _ = selection
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.clearBannersForOpenThread()
        self?.watchSelectionForBanners()
      }
    }
  }

  /// A selection that changes while Walrus is in the background (a new thread started by a
  /// Ramble) is not the user opening it; that waits for the app to come forward.
  private func clearBannersForOpenThread(force: Bool = false) {
    guard NSApp.isActive, let id = selection, force || notificationPrefs.clearedSelection != id else { return }
    notificationPrefs.clearedSelection = id
    clearBanners(thread: id)
  }

  /// A click on a banner or one of its buttons.
  func handleBanner(action: String?, userInfo: [AnyHashable: Any]) {
    switch BannerPayload.response(action: action, userInfo: userInfo) {
    case .open(let id):
      select(id)
      clearBanners(thread: id)
    case .openURL(let url):
      if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    case .showApp:
      showMainWindow()
    case .answer(let sessionID, let threadID, let promptID, let optionID):
      answerFromBanner(session: sessionID, thread: threadID, promptID: promptID, optionID: optionID)
    }
  }

  /// Runs in the background: nothing here may select a thread or show a window.
  private func answerFromBanner(session sessionID: UUID, thread threadID: UUID, promptID: String, optionID: String) {
    // Never for hidden helpers, even if a banner for one somehow existed: their prompts are
    // answered by the read-only policy, not by the user.
    guard let info = threadInfo(for: sessionID), !info.isHidden, info.isRamblePlanner != true,
      info.isStatusAgent != true, let session = existingSession(sessionID)
    else { return }
    guard let current = session.permission else { return }  // answered elsewhere already
    guard current.id == promptID, current.options.contains(where: { $0.id == optionID }) else {
      // The banner was for an earlier prompt. Its answer does not carry over to the one
      // pending now: say so with a fresh banner for that prompt.
      notifyNeedsInput(info)
      return
    }
    // Always the prompt-id form: a hosted session forwards it to the host as-is, and both
    // ends ignore an id that is no longer pending.
    session.respond(promptID: promptID, optionID: optionID)
    // The feed's "needs input" entry is settled unless something filed under the same
    // thread is still waiting (this session's next prompt, or another subagent's).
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
  static func post(_ req: UNNotificationRequest) {
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
      switch settings.authorizationStatus {
      case .notDetermined:
        center.requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
          if ok { center.add(req) }
        }
      case .authorized, .provisional:
        center.add(req)
      default: break
      }
    }
  }

  static func clear(group: String) {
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

/// A small bell-slash on a muted thread's sidebar row. Reads only the mute set, so rows are
/// not tied to anything else in the model.
struct ThreadMutedGlyph: View {
  @Environment(AppModel.self) private var model
  let thread: UUID

  var body: some View {
    if model.notificationPrefs.isMuted(thread) {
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
