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

  static let takenOverMessage =
    "The user has taken over the Walrus browser. Your actions are paused until they hand it back (snapshots, screenshots and the console still work); ask them if you need it."

  public init() {}

  public func page(thread id: UUID) -> BrowserPage? { pages.first { $0.thread.id == id } }
  public func page(pane id: UUID) -> BrowserPage? { pages.first { $0.id == id } }

  public func perform(_ request: BrowserRequest) async -> BrowserReply {
    let thread = request.thread
    let existing = page(thread: thread.id)
    if case .close = request.command {
      guard let existing else { return BrowserReply(text: "No browser was open.") }
      guard !existing.userInControl else { return .error(Self.takenOverMessage) }
      close(existing)
      return BrowserReply(text: "Closed the browser.")
    }
    let page: BrowserPage
    if let existing {
      page = existing
    } else {
      guard case .navigate(let raw) = request.command else {
        return .error("No browser is open for this session. Open a page with browser_navigate first.")
      }
      // Don't open a pane for an address the policy refuses.
      do { _ = try BrowserURLPolicy.resolve(raw, allowExternal: request.allowExternal) } catch {
        return .error(error.localizedDescription)
      }
      page = BrowserPage(thread: thread, allowExternal: request.allowExternal)
      open(page)
    }
    page.thread = thread
    page.allowExternal = request.allowExternal
    return await page.run(request.command)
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

  /// The thread is gone (deleted or archived): its browser goes with it.
  public func close(thread id: UUID) {
    if let page = page(thread: id) { close(page) }
  }

  public func closeAll() {
    for page in pages { close(page) }
  }
}
