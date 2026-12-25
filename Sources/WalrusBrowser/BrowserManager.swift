import Foundation
import Observation
import WalrusCore

/// One page per thread, shared with the app's panes or headless in acp-smoke.
@MainActor
@Observable
public final class BrowserManager: BrowserDriver {
  public private(set) var pages: [BrowserPage] = []
  /// Only creation may dock a page. Later calls must respect a hidden or replaced pane.
  @ObservationIgnored public var onOpen: ((BrowserPage) -> Void)?
  /// A page closed (agent, user or thread removal): the app removes its pane.
  @ObservationIgnored public var onClose: ((BrowserPage) -> Void)?
  /// Check ancestry for archived or deleted threads. A new host subagent may take time to appear.
  @ObservationIgnored public var admit: ((ThreadInfo) async -> BrowserAdmission)?
  /// App settings override requests immediately on all pages. Nil lets acp-smoke use request
  /// settings.
  public var allowExternal: Bool? {
    didSet {
      guard let allowExternal, allowExternal != oldValue else { return }
      for page in pages { page.applyPolicy(allowExternal: allowExternal) }
    }
  }

  /// Reject calls admitted by the host before archival or deletion so they can't reopen a pane.
  private var retired: Set<UUID> = []

  static let takenOverMessage =
    "The user has taken over the Walrus browser. Your actions are paused until they hand it back (snapshots, waiting, viewport screenshots, the console and the network list still work); ask them if you need it."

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
    return await page.run(request.command, deadline: request.deadline, dialog: request.dialog)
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

  /// Close the page and refuse calls until reinstate.
  public func retire(thread id: UUID) {
    retired.insert(id)
    if let page = page(thread: id) { close(page) }
  }

  public func reinstate(thread id: UUID) {
    retired.remove(id)
  }

  public func isRetired(_ id: UUID) -> Bool { retired.contains(id) }

  public func closeAll() {
    for page in pages { close(page) }
  }
}
