import Foundation
import Observation
import WalrusCore

/// The pages, one per agent thread, and the `BrowserDriver` that runs `browser_*` calls on
/// them. The app owns one (its panes show the pages); `acp-smoke` owns a headless one.
@MainActor
@Observable
public final class BrowserManager: BrowserDriver {
  public private(set) var pages: [BrowserPage] = []
  /// A page was created for a thread: the app docks a pane for it.
  @ObservationIgnored public var onOpen: ((BrowserPage) -> Void)?
  /// A page closed (agent, user or thread removal): the app removes its pane.
  @ObservationIgnored public var onClose: ((BrowserPage) -> Void)?
  /// An agent is about to act on an existing page: the app re-docks it if its pane was replaced.
  @ObservationIgnored public var onUse: ((BrowserPage) -> Void)?
  /// The app's own view of the calling thread's lineage: nil to proceed, or why not (archived,
  /// deleted). It may wait briefly for a subagent the session host made a moment ago.
  @ObservationIgnored public var admit: ((ThreadInfo) async -> BrowserAdmission)?
  /// The app's own setting, which wins over what a request carries and reaches open pages at
  /// once. Nil (acp-smoke) uses each request's value.
  public var allowExternal: Bool? {
    didSet {
      guard let allowExternal, allowExternal != oldValue else { return }
      for page in pages { page.applyPolicy(allowExternal: allowExternal) }
    }
  }

  /// Threads archived or deleted in the app. A call the host admitted just before that can
  /// still arrive; it mustn't bring a pane back.
  private var retired: Set<UUID> = []

  static let takenOverMessage =
    "The user has taken over the Walrus browser. Your actions are paused until they hand it back (snapshots, viewport screenshots and the console still work); ask them if you need it."

  public init() {}

  public func page(thread id: UUID) -> BrowserPage? { pages.first { $0.thread.id == id } }
  public func page(pane id: UUID) -> BrowserPage? { pages.first { $0.id == id } }

  public func perform(_ request: BrowserRequest) async -> BrowserReply {
    let thread = request.thread
    guard !retired.contains(thread.id) else { return .error("This session was archived or deleted.") }
    // Nothing awaits between this answer and opening or docking a page, so it can't go stale.
    if let admit, case .refuse(let reason) = await admit(thread) { return .error(reason) }
    // Expired before anything happens: no pane is opened, closed or moved for it.
    if let deadline = request.deadline, Date() > deadline {
      return .error("This call arrived after its caller stopped waiting and was dropped without running.")
    }
    let existing = page(thread: thread.id)
    if case .close = request.command {
      guard let existing else { return BrowserReply(text: "No browser was open.") }
      guard !existing.userInControl else { return .error(Self.takenOverMessage) }
      close(existing)
      return BrowserReply(text: "Closed the browser.")
    }
    let allow = allowExternal ?? request.allowExternal
    let page: BrowserPage
    if let existing {
      page = existing
      onUse?(page)
    } else {
      guard case .navigate(let raw) = request.command else {
        return .error("No browser is open for this session. Open a page with browser_navigate first.")
      }
      // Don't open a pane for an address the policy refuses.
      do { _ = try BrowserURLPolicy.resolve(raw, allowExternal: allow) } catch {
        return .error(error.localizedDescription)
      }
      page = BrowserPage(thread: thread, allowExternal: allow)
      open(page)
    }
    page.thread = thread
    page.applyPolicy(allowExternal: allow)
    return await page.run(request.command, deadline: request.deadline)
  }

  /// Track a new page and let the app dock it. Design snapshots open staged pages this way.
  package func open(_ page: BrowserPage) {
    guard !pages.contains(where: { $0 === page }) else { return }
    pages.append(page)
    onOpen?(page)
  }

  public func close(_ page: BrowserPage) {
    guard pages.contains(where: { $0 === page }) else { return }
    pages.removeAll { $0 === page }
    page.teardown()
    onClose?(page)
  }

  /// The thread is gone (deleted or archived): its browser goes with it, and later calls
  /// for it are refused until `reinstate`.
  public func retire(thread id: UUID) {
    retired.insert(id)
    if let page = page(thread: id) { close(page) }
  }

  /// The thread was unarchived.
  public func reinstate(thread id: UUID) {
    retired.remove(id)
  }

  public func isRetired(_ id: UUID) -> Bool { retired.contains(id) }

  public func closeAll() {
    for page in pages { close(page) }
  }
}
