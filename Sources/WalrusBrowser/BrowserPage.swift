import AppKit
import Observation
import WalrusCore
import WebKit

/// Capture viewport coordinates before handlers can change the DOM.
public enum BrowserActionHighlight: Equatable {
  case click(CGPoint)
  case element(CGRect)

  /// In the pane's coordinates, for a page shown at `scale`.
  public func scaled(by scale: CGFloat) -> BrowserActionHighlight {
    switch self {
    case .click(let p): return .click(CGPoint(x: p.x * scale, y: p.y * scale))
    case .element(let r):
      return .element(CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale))
    }
  }
}

/// Each thread keeps a private, ephemeral WKWebView that works offscreen too.
@MainActor
@Observable
public final class BrowserPage {
  /// The pane's id in the workspace layout (distinct from the thread's own pane).
  public let id = UUID()
  public internal(set) var thread: ThreadInfo
  /// Replaced (see `replaceWebView`) when the current documents must end for certain; the pane follows.
  public private(set) var webView: WKWebView
  public private(set) var title = ""
  public private(set) var url: URL?
  public private(set) var isLoading = false
  public private(set) var canGoBack = false
  public private(set) var canGoForward = false
  /// The user is driving: agent actions are refused until they hand it back.
  public var userInControl = false {
    // While an action runs, `run` does this once it ends instead (the pane holds input till then).
    didSet { if userInControl && !oldValue && !busy { endAgentScripts() } }
  }
  public private(set) var activityLog = BrowserActivityLog()
  public var activity: BrowserActivity? { activityLog.entries.last }
  public private(set) var actionHighlight: BrowserActionHighlight?
  @ObservationIgnored private var highlightExpiry: Task<Void, Never>?
  public private(set) var busy = false
  /// The running call only reads the page. Taking over during anything else waits for it.
  public private(set) var busyObserving = false
  /// Hold user input until the in-flight agent action finishes.
  public var takeOverPending: Bool { userInControl && busy && !busyObserving }
  /// A blocked navigation or failed load, shown in the pane until the next one starts.
  public private(set) var notice: String?
  /// The address a load never got to. WebKit goes back to the previous one, which would drop what
  /// was typed and leave nothing to reload.
  public private(set) var failedURL: URL?
  /// Batch logs in flushLog to cap redraws at ten per second.
  public private(set) var logBook = BrowserLogBook()
  public var console: [BrowserConsoleEntry] { logBook.messages }
  @ObservationIgnored private var unflushed: [BrowserLogBook.Item] = []
  @ObservationIgnored private var flushTimer: Task<Void, Never>?
  /// Known only to this page's hooks (see `BrowserScripts.consoleHook`).
  @ObservationIgnored private let hookKey: String
  /// Keep completed fetch and XHR calls in arrival order, separate so polling can't evict console
  /// messages.
  public var requests: [BrowserRequestRecord] { logBook.requests }
  public internal(set) var allowExternal = false

  /// The pane scales the layout to fit via BrowserPageSize.placement.
  public private(set) var pageSize = BrowserPageSize.fit

  /// The pane intercepts mouse input until pick, Esc, navigation or dismissal.
  public private(set) var isPicking = false
  public private(set) var pickTarget: (rect: CGRect, description: String)?
  @ObservationIgnored private var pickPoint: CGPoint?
  @ObservationIgnored private var pickLookup: Task<Void, Never>?
  /// Bumped whenever picking starts or stops, so a lookup from before can't answer after.
  @ObservationIgnored private var pickRound = 0
  /// The event only `BrowserScripts.closedHook` answers. New for every page.
  @ObservationIgnored private let closedQuery: String

  @ObservationIgnored private var delegate: BrowserWebDelegate?
  @ObservationIgnored private var observations: [NSKeyValueObservation] = []
  @ObservationIgnored private var queueTail: Task<BrowserReply, Never>?
  /// Script and snapshot calls still waiting on WebKit, failed by `teardown` so none is left hanging.
  @ObservationIgnored private var pendingCalls: [UUID: (Error) -> Void] = [:]
  /// Refs are never reused within a page, so a stale one can't land on a different element.
  @ObservationIgnored private var nextRef = 0
  @ObservationIgnored private var nextConsoleID = 0
  @ObservationIgnored private var loadError: String?
  @ObservationIgnored private var blockedURL: URL?
  /// Commit the main response status with its document to avoid stale codes on downloads or cached
  /// history loads.
  @ObservationIgnored package var responseStatus: Int?
  @ObservationIgnored private var httpStatus: Int?
  @ObservationIgnored private var screenshotCount = 0
  /// The console position when the current document committed: older errors belong to earlier pages.
  @ObservationIgnored private var documentMark = 0
  /// Main-frame documents committed so far, so an action can tell that it navigated.
  @ObservationIgnored private var commitCount = 0
  /// How the running call answers dialogs; nil (also between calls) dismisses them.
  @ObservationIgnored private(set) var dialogPolicy: BrowserDialogPolicy?
  /// Closes (dismisses) a dialog sheet the user hasn't answered yet.
  @ObservationIgnored var userDialog: (() -> Void)?
  /// Takeover must stop timers and listeners left by browser_evaluate.
  @ObservationIgnored private var evaluatedSinceCommit = false
  /// A notice that must outlive the reload that follows it (a commit clears `notice`).
  @ObservationIgnored private var noticeAfterCommit: String?
  @ObservationIgnored private(set) var closed = false

  /// The viewport a page gets before a pane gives it one.
  public static let defaultSize = CGSize(width: 1280, height: 800)
  /// Our helpers' world: invisible to the page, unaffected by its CSP.
  static let world = WKContentWorld.world(name: "walrus-browser")

  public init(thread: ThreadInfo, allowExternal: Bool = false) {
    self.thread = thread
    self.allowExternal = allowExternal
    // A fresh in-memory profile: no cookies, storage or cache from the user's browsers, none kept.
    // Letters only: one is an event name, and both are written into scripts.
    let secrets = (0..<2).map { _ in "w" + UUID().uuidString.filter { $0 != "-" }.lowercased() }
    hookKey = secrets[0]
    closedQuery = secrets[1]
    webView = Self.makeWebView(hookKey: secrets[0], closedQuery: secrets[1], dataStore: .nonPersistent(), frame: CGRect(origin: .zero, size: Self.defaultSize))
    let delegate = BrowserWebDelegate(page: self)
    self.delegate = delegate
    install(webView)
  }

  private static func makeWebView(hookKey: String, closedQuery: String, dataStore: WKWebsiteDataStore, frame: CGRect) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = dataStore
    // Keep timers and rendering running while the pane is hidden or the window is in the background.
    config.preferences.inactiveSchedulingPolicy = .none
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    config.applicationNameForUserAgent = "Walrus"
    for source in [
      BrowserScripts.consoleHook(key: hookKey), BrowserScripts.networkHook(key: hookKey), BrowserScripts.closedHook(query: closedQuery),
    ] {
      config.userContentController.addUserScript(
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }
    let web = WKWebView(frame: frame, configuration: config)
    web.isInspectable = true
    web.allowsBackForwardNavigationGestures = true
    return web
  }

  private func install(_ web: WKWebView) {
    guard let delegate else { return }
    web.configuration.userContentController.add(delegate, contentWorld: .page, name: "walrusConsole")
    web.configuration.userContentController.add(delegate, contentWorld: .page, name: "walrusNetwork")
    web.navigationDelegate = delegate
    web.uiDelegate = delegate
    observations = [
      web.observe(\.title) { [weak self] web, _ in MainActor.assumeIsolated { self?.title = web.title ?? "" } },
      web.observe(\.url) { [weak self] web, _ in MainActor.assumeIsolated { self?.url = web.url } },
      web.observe(\.isLoading) { [weak self] web, _ in MainActor.assumeIsolated { self?.isLoading = web.isLoading } },
      web.observe(\.canGoBack) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoBack = web.canGoBack } },
      web.observe(\.canGoForward) { [weak self] web, _ in
        MainActor.assumeIsolated { self?.canGoForward = web.canGoForward }
      },
    ]
    title = web.title ?? ""
    url = web.url
    isLoading = web.isLoading
    canGoBack = web.canGoBack
    canGoForward = web.canGoForward
  }

  private static func retire(_ web: WKWebView) {
    web.stopLoading()
    web.configuration.userContentController.removeAllScriptMessageHandlers()
    web.navigationDelegate = nil
    web.uiDelegate = nil
    web.removeFromSuperview()
  }

  private func failPendingCalls(_ message: String) {
    for fail in Array(pendingCalls.values) { fail(BrowserArgumentError(message)) }
    pendingCalls.removeAll()
  }

  /// Replace the view to stop all scripts and frames. A 204 keeps the old document and the
  /// back-forward cache can retain it. Share the in-memory store to preserve cookies and storage.
  /// Restore only allowed URLs.
  private func replaceWebView(restoring target: URL?) {
    setPicking(false)
    actionHighlight = nil
    failPendingCalls("The page was reset.")
    let old = webView
    let host = old.superview
    let web = Self.makeWebView(hookKey: hookKey, closedQuery: closedQuery, dataStore: old.configuration.websiteDataStore, frame: old.frame)
    observations.removeAll()
    Self.retire(old)
    evaluatedSinceCommit = false
    webView = web
    install(web)
    if let host {  // stay on screen without waiting for the pane to re-render
      web.frame = host.bounds
      web.autoresizingMask = [.width, .height]
      host.addSubview(web)
    }
    if let target, target.scheme != "about", BrowserURLPolicy.permits(target, allowExternal: allowExternal) {
      web.load(URLRequest(url: target))
    }
  }

  /// Stop everything; the page can't be used afterwards.
  func teardown() {
    flushTimer?.cancel()
    closed = true
    setPicking(false)
    userDialog?()
    highlightExpiry?.cancel()
    actionHighlight = nil
    failPendingCalls("The browser was closed.")
    observations.removeAll()
    Self.retire(webView)
    delegate = nil
    // Screenshots stay in the per-user temp folder: an agent may read a saved path after closing.
  }

  /// Revocation must also evict idle pages that could keep navigating off-site.
  func applyPolicy(allowExternal allow: Bool) {
    let revoked = allowExternal && !allow
    allowExternal = allow
    guard revoked else { return }
    // Even about:blank can embed external frames. Replace every document before reopening allowed
    // URLs.
    let current = webView.url
    replaceWebView(restoring: current)
    if let current, current.scheme != "about", !BrowserURLPolicy.permits(current, allowExternal: false) {
      notice = "Left \(current.host ?? Self.shown(current)): other sites are no longer allowed."
      log("navigation", "Left \(Self.shown(current)) because other sites are no longer allowed")
    }
  }

  // MARK: - User controls (pane toolbar)

  /// Navigation the user typed. The same policy applies as for agents.
  public func userOpen(_ text: String) {
    do {
      let url = try BrowserURLPolicy.resolve(text, allowExternal: allowExternal)
      notice = nil
      lastOpened = url.absoluteString
      webView.load(URLRequest(url: url))
    } catch {
      notice = error.localizedDescription
    }
  }

  /// The last address the user opened, for checks that have no server to load it from.
  package private(set) var lastOpened: String?
  package static var networkHookSource: String { BrowserScripts.networkHook(key: "check") }

  /// The page's address if another browser could open it.
  public var browserURL: URL? { url.flatMap { $0.scheme == "http" || $0.scheme == "https" ? $0 : nil } }

  public func userBack() { webView.goBack() }
  public func userForward() { webView.goForward() }
  public func userReload() {
    if webView.isLoading {
      webView.stopLoading()
    } else if let failedURL {
      userOpen(failedURL.absoluteString)  // through the policy, which may have changed since
      // Refused now: the notice says why, and Reload shouldn't stay on it.
      if (try? BrowserURLPolicy.resolve(failedURL.absoluteString, allowExternal: allowExternal)) == nil { self.failedURL = nil }
    } else if webView.url != nil {
      webView.reload()
    }
  }

  public func dismissNotice() {
    notice = nil
    noticeAfterCommit = nil
  }

  /// Something the page asked for was refused between agent actions: say so, or the page just
  /// looks broken. During an action the agent's reply says it.
  fileprivate func tellUser(_ text: String) {
    if !busy { notice = text }
  }

  public func setPageSize(_ size: BrowserPageSize) {
    guard size != pageSize else { return }
    pageSize = size
    // Without a pane there is nothing to fit, so the page goes back to the size it started at.
    if webView.superview == nil { webView.setFrameSize(size.size ?? Self.defaultSize) }
  }

  // MARK: - Picking an element

  public func setPicking(_ on: Bool) {
    guard on != isPicking, !on || (webView.url != nil && !closed) else { return }
    isPicking = on
    pickTarget = nil
    pickPoint = nil
    pickRound += 1
    pickLookup = nil
  }

  /// Coalesce pointer moves to one active lookup and the latest page point (nil on exit).
  public func pickHover(at point: CGPoint?) {
    guard isPicking else { return }
    pickPoint = point
    if point == nil { pickTarget = nil }
    guard pickLookup == nil else { return }
    let round = pickRound
    pickLookup = Task { [weak self] in
      while let self, self.pickRound == round, let point = self.pickPoint {
        self.pickPoint = nil
        let args: [String: Any] = ["x": point.x, "y": point.y]
        // The library is only sent when this document doesn't have it yet.
        var found = try? await self.callAsync(
          "return window.__walrus ? window.__walrus.pickAt(x, y) || 0 : null;", args, world: Self.world, limit: 5)
        if found == nil || found is NSNull { found = try? await self.helper("return window.__walrus.pickAt(x, y);", args) }
        guard self.pickRound == round else { return }
        let result = found as? [String: Any]
        self.pickTarget = Self.viewportRect(result?["rect"] as? [String: Any]).map {
          ($0, result?["description"] as? String ?? "")
        }
      }
      if let self, self.pickRound == round { self.pickLookup = nil }
    }
  }

  /// Nothing could be picked: say so in the pane, since a sound alone explains nothing.
  public func pickFailed() {
    guard !closed else { return }
    notice = "Couldn't read an element there. The page may have changed; try again."
  }

  /// Read-only even during takeover. A missing element or closed page yields nil.
  public func pick(at point: CGPoint) async -> (element: BrowserPickedElement, screenshot: URL?)? {
    guard isPicking else { return nil }
    setPicking(false)
    let document = commitCount
    let args: [String: Any] = ["x": point.x, "y": point.y, "query": closedQuery]
    // Recheck masks after capture so movement or typing can't expose private content.
    for attempt in 0..<2 {
      guard let details = try? await helper("return window.__walrus.pickDetails(x, y, query);", args) as? [String: Any],
        var element = BrowserPickedElement(message: details), commitCount == document, !closed
      else { return nil }
      /// The element without a picture, saying why.
      func bare(_ reason: String) -> (element: BrowserPickedElement, screenshot: URL?) {
        element.noPicture = reason
        return (element, nil)
      }
      let visible = element.frame.intersection(CGRect(origin: .zero, size: webView.bounds.size))
      if element.noPicture != nil { return (element, nil) }
      guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return bare("it isn't on screen") }
      let covered = (details["covered"] as? [[String: Any]] ?? []).compactMap(Self.viewportRect)
        .map { $0.offsetBy(dx: -visible.minX, dy: -visible.minY) }
      let png = try? await capture(viewRect(visible), covering: covered)
      let same = try? await helper(
        "return window.__walrus.pickUnchanged(print);", ["print": details["print"] as? String ?? ""]) as? Bool
      guard commitCount == document, !closed else { return nil }
      if same == true {
        guard let file = png.flatMap({ try? saveScreenshot($0) }) else { return bare("it couldn't be taken") }
        return (element, file)
      }
      if attempt == 1 { return bare("the page kept changing") }
    }
    return nil
  }

  // MARK: - Agent commands

  /// Serialize calls per page in arrival order. End post-action waits before the reply deadline.
  @ObservationIgnored private var currentDeadline: Date?

  func run(_ command: BrowserCommand, deadline: Date? = nil, dialog: BrowserDialogPolicy? = nil) async -> BrowserReply {
    let previous = queueTail
    let task = Task { @MainActor [weak self] () -> BrowserReply in
      _ = await previous?.value
      guard let self, !self.closed else { return .error("The browser was closed.") }
      if let deadline, Date() > deadline {
        return .error("This call waited too long behind earlier browser calls and was dropped without running.")
      }
      self.currentDeadline = deadline
      self.dialogPolicy = dialog
      defer {
        self.currentDeadline = nil
        self.dialogPolicy = nil
      }
      if self.userInControl && !command.isObserving {
        return .error(BrowserManager.takenOverMessage)
      }
      // User dialogs block scripts. Dismiss on the first agent call after handback.
      if !self.userInControl, let dismiss = self.userDialog {
        self.userDialog = nil
        dismiss()
      }
      let activity = self.activityLog.start(command.activity)
      self.busy = true
      self.busyObserving = command.isObserving
      defer { self.busy = false }
      // Each action reports only the navigation problems it caused.
      self.blockedURL = nil
      self.loadError = nil
      let reply: BrowserReply
      do {
        reply = try await self.execute(command)
      } catch {
        reply = .error(Self.message(for: error))
      }
      // Closed mid-call (the user closed the pane, or the thread was archived): don't report success.
      if self.closed { return .error("The browser was closed.") }
      // The user took over while this call ran: now that it's done, nothing it started may go on.
      if self.userInControl { self.endAgentScripts() }
      self.activityLog.finish(activity, reply)
      return reply
    }
    queueTail = task
    let reply = await task.value
    if queueTail == task { queueTail = nil }  // don't keep the last reply (a screenshot) alive
    return reply
  }

  private func execute(_ command: BrowserCommand) async throws -> BrowserReply {
    switch command {
    case .navigate(let raw):
      let url = try BrowserURLPolicy.resolve(raw, allowExternal: allowExternal)
      let reply = await navigate { $0.load(URLRequest(url: url)) } failing: { "Couldn't open \(Self.shown(url)): \($0)" }
      // WebKit refuses some ports (6000, 6665-6669, …) without reporting a failed navigation.
      if !reply.isError, url.scheme != "about", webView.url == nil || webView.url?.scheme == "about" {
        return .error("WebKit didn't load \(Self.shown(url)). Some ports (like 6000 or 6667) are blocked by WebKit; serve the app on another port.")
      }
      return reply

    case .history(let action):
      switch action {
      case .back:
        guard webView.canGoBack else { return .error("There is no previous page.") }
        return await navigate { $0.goBack() } failing: { "Going back failed: \($0)" }
      case .forward:
        guard webView.canGoForward else { return .error("There is no next page.") }
        return await navigate { $0.goForward() } failing: { "Going forward failed: \($0)" }
      case .reload:
        guard webView.url != nil else { return .error("No page is open.") }
        return await navigate { $0.reload() } failing: { "Reloading failed: \($0)" }
      }

    case .snapshot(let target):
      let result = try await helper(
        "return window.__walrus.snapshot(maxChars, start, target);",
        [
          "maxChars": BrowserLimits.maxReplyChars - 2_000, "start": nextRef,
          "target": Self.argument(target),
        ]) as? [String: Any]
      if let next = (result?["next"] as? NSNumber)?.intValue { nextRef = max(nextRef, next) }
      var outline = result?["text"] as? String ?? ""
      if let cut = (result?["truncated"] as? NSNumber)?.intValue, cut > 0 {
        outline += "\n" + BrowserReply.snapshotTruncated(lines: cut, scoped: target != nil)
      }
      let scope = target.map { "\nScope: \($0.label) (refs outside it no longer work)" } ?? ""
      return BrowserReply(text: summary() + scope + "\n" + outline + consoleHint(since: documentMark, events: false))

    case .screenshot(let target):
      var rect: CGRect?
      var label = "the viewport (\(Int(webView.bounds.width))×\(Int(webView.bounds.height)))"
      if let target {
        // Element capture scrolls, so it must wait for handback.
        let r = try await helper(
          "const r = window.__walrus.rect(target, true); r.scrollX = window.scrollX; r.scrollY = window.scrollY; return r;",
          ["target": Self.argument(target)], mutating: true) as? [String: Any]
        guard let bounds = Self.viewportRect(r) else { return .error("\(target.label) has no visible area to capture.") }
        let visible = bounds.intersection(CGRect(origin: .zero, size: webView.bounds.size))
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else {
          return .error("\(target.label) is outside the viewport.")
        }
        // takeSnapshot blanks offscreen content. createPDF captures oversized elements without
        // scrolling or resizing.
        if visible.size != bounds.size {
          let scroll = CGPoint(x: Self.number(r?["scrollX"]) ?? 0, y: Self.number(r?["scrollY"]) ?? 0)
          let png = try await captureDocument(bounds.offsetBy(dx: scroll.x, dy: scroll.y))
          let file = try saveScreenshot(png.data)
          return BrowserReply(
            text: "Screenshot of \(target.label) on \(summary(oneLine: true)). Saved to \(file.path)."
              + (png.note.map { " " + $0 } ?? ""),
            image: png.data)
        }
        rect = viewRect(visible)
        label = target.label
      }
      let png = try await capture(rect)
      let file = try saveScreenshot(png)
      return BrowserReply(text: "Screenshot of \(label) on \(summary(oneLine: true)). Saved to \(file.path).", image: png)

    case .click(let target, let double):
      let mark = consoleMark
      try await movePointer(to: target, for: "click")
      let described = try await action("return window.__walrus.click(double);", ["double": double])
      await settle()
      return BrowserReply(
        text: "\(double ? "Double-clicked" : "Clicked") \(described ?? target.label).\n" + summary()
          + navigationNote() + consoleHint(since: mark))

    case .hover(let target):
      let mark = consoleMark
      try await movePointer(to: target, for: "hover")
      let result = try await highlightedAction("return window.__walrus.hover();", [:])
      await settle()
      // Without the native move, page handlers still ran but CSS :hover rules didn't apply.
      let note = result?["native"] as? Bool == false
        ? " (Hover events were simulated, so CSS :hover styles may not show.)" : ""
      return BrowserReply(
        text: "Hovered over \(result?["description"] as? String ?? target.label).\(note)\n" + summary()
          + navigationNote() + consoleHint(since: mark))

    case .type(let target, let text, let clear, let submit):
      let mark = consoleMark
      let described = try await action(
        "return window.__walrus.type(target, text, clear);",
        ["target": Self.argument(target), "text": text, "clear": clear])
      var reply = "Typed into \(described ?? "the field")."
      if submit {
        // W.press sends Enter only to the original field. Report successful typing even on failure
        // to avoid duplicates.
        do {
          _ = try await action("return window.__walrus.press(key, true);", ["key": "Enter"])
        } catch {
          throw BrowserArgumentError(reply + " Enter was not pressed: " + Self.message(for: error))
        }
        reply += " Pressed Enter."
      }
      await settle()
      return BrowserReply(text: reply + "\n" + summary() + navigationNote() + consoleHint(since: mark))

    case .pressKey(let key):
      let mark = consoleMark
      let commits = commitCount
      let focused = try await action("return window.__walrus.press(key);", ["key": key])
      await settle()
      // After navigation the pre-key focus describes the old document.
      let focus = commitCount == commits ? " Focus: \(focused ?? "the page")." : " The page navigated."
      return BrowserReply(
        text: "Pressed \(key).\(focus)\n" + summary() + navigationNote()
          + consoleHint(since: mark))

    case .waitFor(let wait):
      return try await waitFor(wait)

    case .evaluate(let script):
      let mark = consoleMark
      evaluatedSinceCommit = true
      let result = try await evaluate(script)
      return BrowserReply(text: result + consoleHint(since: mark))

    case .console(let clear):
      flushLog()
      let (reply, shown) = BrowserReply.console(
        console.map { (Self.format($0), $0.isError) }, clearing: clear, incomplete: logBook.missedMessages)
      if clear { logBook.removeNewestMessages(shown) }
      return reply

    case .scroll(let target, let dx, let dy):
      let mark = consoleMark
      let result = try await highlightedAction(
        "return window.__walrus.scroll(target, dx, dy);",
        ["target": Self.argument(target), "dx": dx ?? NSNull(), "dy": dy ?? NSNull()])
      await settle()
      let what = result?["description"] as? String ?? target?.label ?? "the page"
      var text = "Scrolled \(what) into view."
      if let moved = Self.viewportPoint(result?["moved"] as? [String: Any]),
        let at = Self.viewportPoint(result?["at"] as? [String: Any]),
        let end = Self.viewportPoint(result?["end"] as? [String: Any])
      {
        text = BrowserReply.scrolled(what, moved: moved, at: at, end: end)
      }
      return BrowserReply(text: text + "\n" + summary() + navigationNote() + consoleHint(since: mark))

    case .resize(let size):
      let mark = consoleMark
      setPageSize(size)
      await settle()
      let seen = try await helper("return innerWidth + '×' + innerHeight;") as? String ?? "?"
      let name = size.size == nil ? " (following its pane)" : ""
      return BrowserReply(text: "The page is now \(seen)\(name).\n" + summary() + consoleHint(since: mark))

    case .requests(let failedOnly):
      flushLog()
      return BrowserReply.requests(requests, failedOnly: failedOnly, incomplete: logBook.missedRequests)

    case .close:
      return BrowserReply(text: "Closed.")
    }
  }

  // MARK: - Navigation

  private func navigate(_ start: (WKWebView) -> Void, failing describe: (String) -> String) async -> BrowserReply {
    let mark = consoleMark
    notice = nil
    start(webView)
    let finished = await waitForLoad(timeout: loadBudget)
    if let blockedURL {
      return .error("Blocked navigation to \(Self.shown(blockedURL)). \(BrowserURLPolicy.blockedHint)")
    }
    if let loadError { return .error(describe(loadError) + Self.serverHint(loadError)) }
    let note = finished ? "" : "\n(The page is still loading.)"
    return BrowserReply(text: summary() + note + consoleHint(since: mark))
  }

  /// Wait for a load the page may still be starting, e.g. right after a click.
  private func waitForLoad(timeout: Double) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    // `load` sets isLoading synchronously; history moves can take a tick.
    for _ in 0..<4 where !webView.isLoading { try? await Task.sleep(for: .milliseconds(25)) }
    while webView.isLoading {
      if Date() > deadline || closed { return false }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return true
  }

  /// After an action: give the page a moment to react, and wait out any navigation it started.
  private func settle() async {
    try? await Task.sleep(for: .milliseconds(250))
    if webView.isLoading { _ = await waitForLoad(timeout: loadBudget) }
  }

  /// Reserve reply time so completed actions can report “still loading” before timeout.
  private var loadBudget: Double { budget(BrowserLimits.navigationTimeout) }

  /// Bound each step by the remaining deadline so actions can't outlive a failure reply.
  private func budget(_ limit: Double) -> Double {
    guard let currentDeadline else { return limit }
    return max(0, min(limit, currentDeadline.timeIntervalSinceNow - 1))
  }

  private func navigationNote() -> String {
    if let blockedURL { return "\nBlocked navigation to \(Self.shown(blockedURL)). \(BrowserURLPolicy.blockedHint)" }
    if let loadError { return "\nA navigation failed: \(loadError)" }
    return ""
  }

  private func waitFor(_ wait: BrowserWait) async throws -> BrowserReply {
    let pause = wait.seconds ?? 0
    if pause > budget(pause) + 0.01 {
      return .error("Not enough time left for a \(BrowserCommand.format(seconds: pause)) pause; this call waited behind earlier ones.")
    }
    // In short steps, so closing the page ends the wait (and releases the page) right away.
    let resume = Date().addingTimeInterval(pause)
    while Date() < resume {
      if closed { return .error("The browser was closed.") }
      try? await Task.sleep(for: .milliseconds(min(100, max(1, Int(resume.timeIntervalSinceNow * 1000)))))
    }
    let check: String
    let what: String
    var args: [String: Any] = [:]
    if let text = wait.text {
      check = "return window.__walrus.visibleText().includes(needle);"
      args["needle"] = Self.normalized(text)
      what = "“\(text)” to appear"
    } else if let gone = wait.textGone {
      check = "return !window.__walrus.visibleText().includes(needle);"
      args["needle"] = Self.normalized(gone)
      what = "“\(gone)” to disappear"
    } else if let selector = wait.selector {
      check = "return window.__walrus.matches(selector);"
      args["selector"] = selector
      what = "\(selector) to be visible"
    } else {
      return BrowserReply(text: "Waited \(BrowserCommand.format(seconds: pause)).\n" + summary())
    }
    let started = Date()
    let deadline = started.addingTimeInterval(min(wait.timeout, budget(wait.timeout)))
    while true {
      do {
        if try await helper(check, args) as? Bool == true {
          let took = Date().timeIntervalSince(started)
          return BrowserReply(text: "Done waiting for \(what) (\(String(format: "%.1f", took))s).\n" + summary())
        }
      } catch {
        // The document can be swapped out by a navigation mid-check; a bad selector is final.
        let message = Self.message(for: error)
        if message.hasPrefix("Invalid CSS selector") { return .error(message) }
      }
      if Date() >= deadline || closed {
        return .error("Timed out after \(BrowserCommand.format(seconds: wait.timeout)) waiting for \(what).\n" + summary())
      }
      try? await Task.sleep(for: .milliseconds(200))
    }
  }

  // MARK: - Delegate callbacks

  package func navigationBlocked(_ url: URL) {
    blockedURL = url
    notice = "Blocked \(url.host ?? Self.shown(url)): only local addresses are allowed. Settings › Browser can allow other sites."
    log("navigation", "Blocked navigation to \(Self.shown(url)) (not a local address)")
  }

  func loadStarted() { failedURL = nil }

  /// `provisional`: nothing of the new page was shown.
  func loadFailed(_ error: Error, provisional: Bool) {
    let ns = error as NSError
    // A newer navigation replacing this one, or a policy cancel, isn't a failure.
    if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
    if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
    let message = Self.clipped(ns.localizedDescription)
    loadError = message
    notice = message
    if provisional { failedURL = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL }
    log("error", "Navigation failed: \(message)")
  }

  func committed(_ url: URL?) {
    setPicking(false)
    actionHighlight = nil
    notice = noticeAfterCommit
    noticeAfterCommit = nil
    failedURL = nil
    documentMark = consoleMark
    flushLog()
    logBook.startPage()
    commitCount += 1
    httpStatus = responseStatus
    responseStatus = nil
    evaluatedSinceCommit = false
    if let url { log("navigation", "Navigated to \(Self.shown(url))") }
  }

  /// Takeover must stop scripts left by evaluate, including timers. Clicks and reads alone need no
  /// reset.
  private func endAgentScripts() {
    guard evaluatedSinceCommit, !closed else { return }
    let current = webView.url
    replaceWebView(restoring: current)
    notice = "Reloaded when you took over, to stop scripts the agent ran (cookies and storage kept)."
    if current != nil { noticeAfterCommit = notice }
    log("navigation", "Reloaded the page on take-over to stop scripts the agent ran")
  }

  /// Recent crashes of the page at `crashedURL`, for `contentProcessCrashed`.
  @ObservationIgnored private var crashes: [Date] = []
  @ObservationIgnored private var crashedURL: URL?

  /// Stop automatic reloads after repeated crashes to break crash loops.
  func contentProcessCrashed() {
    let now = Date()
    if webView.url != crashedURL { crashes = [] }
    crashedURL = webView.url
    crashes = crashes.filter { now.timeIntervalSince($0) < 60 } + [now]
    guard crashes.count <= 2 else {
      notice = "The page crashed \(crashes.count) times in a minute, so it wasn't reloaded again."
      log("error", "The web content process terminated again; not reloading (\(crashes.count) crashes in a minute)")
      return
    }
    notice = "The page crashed and was reloaded."
    noticeAfterCommit = notice
    log("error", "The web content process terminated; reloading")
    webView.reload()
  }

  /// Cap even app entries since page-controlled errors and data: URLs can cost megabytes each.
  package func log(_ level: String, _ text: String, notable: Bool = false) {
    collect(level, text, notable: notable)
    flushLog()
  }

  private static let consoleLevels: Set<String> = ["log", "info", "warn", "error", "debug"]

  /// A message from the page's hooks, to be added with the next batch.
  func hooked(_ message: [String: Any], network: Bool) {
    guard message["key"] as? String == hookKey else { return }  // the page posting to the handler itself
    if message["excess"] as? Bool == true {
      logBook.missed(requests: network)
    } else if network {
      // It shares the console's numbering, so an action's reply can tell which requests it caused.
      guard let record = BrowserRequestRecord(id: nextConsoleID + 1, message: message) else { return }
      nextConsoleID += 1
      unflushed.append(.request(record))
    } else if let text = message["text"] as? String {
      let level = message["level"] as? String ?? ""
      collect(Self.consoleLevels.contains(level) ? level : "log", text)
    }
    guard !unflushed.isEmpty, flushTimer == nil else { return }
    flushTimer = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(100))
      if !Task.isCancelled { self?.flushLog() }
    }
  }

  private func collect(_ level: String, _ text: String, notable: Bool = false) {
    nextConsoleID += 1
    unflushed.append(.message(BrowserConsoleEntry(
      id: nextConsoleID, date: Date(), level: level, text: Self.clipped(text, to: Self.maxConsoleText), notable: notable)))
  }

  /// Flush before reading for replies or the composer to include pending events.
  public func flushLog() {
    flushTimer?.cancel()
    flushTimer = nil
    guard !unflushed.isEmpty else { return }
    let items = unflushed
    unflushed.removeAll()
    logBook.append(items)
  }

  /// The user cleared what the pane's list shows; the agent's tools read the same log.
  public func clearLog(_ filter: BrowserLogFilter) {
    flushLog()
    logBook.clear(filter)
  }

  static let maxConsoleText = 4_000

  /// A data: URL can span megabytes. Quote only a recognizable prefix.
  static func shown(_ url: URL) -> String { clipped(url.absoluteString) }

  static func clipped(_ text: String, to limit: Int = 300) -> String {
    text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
  }

  /// Design snapshots show a page mid-action without an agent.
  package func stageForSnapshot(activity text: String, busy: Bool) {
    let id = activityLog.start(text)
    if !busy { activityLog.finish(id, BrowserReply(text: "")) }
    self.busy = busy
  }

  // MARK: - Helpers

  private var consoleMark: Int { nextConsoleID }

  private func summary(oneLine: Bool = false) -> String {
    let t = title.isEmpty ? "(untitled)" : Self.clipped(title)
    let u = webView.url.map(Self.shown) ?? "about:blank"
    let status = BrowserReply.httpStatusNote(httpStatus).map { " [\($0)]" } ?? ""
    return oneLine ? "“\(t)” (\(u))\(status)" : "Page: \(t)\nURL: \(u)\(status)" + (isLoading ? " (still loading)" : "")
  }

  /// Report notable events since mark before console errors.
  private func consoleHint(since mark: Int, events: Bool = true) -> String {
    flushLog()
    let recent = console.filter { $0.id > mark }
    return BrowserEvents.summary(
      events: events ? recent.filter(\.notable).map(\.text) : [],
      errors: recent.filter { $0.level == "error" }.map(\.text),
      requests: requests.filter { $0.id > mark && $0.isFailure }.map(\.line))
  }

  /// Isolated helpers receive args as locals. Reset on mutating timeouts because WebKit may dispatch
  /// late and duplicate a retry.
  private func helper(_ body: String, _ args: [String: Any] = [:], mutating: Bool = false) async throws -> Any? {
    do {
      return try await callAsync(BrowserScripts.library + "\n" + body, args, world: Self.world, limit: 30)
    } catch let error as BrowserArgumentError where mutating && error.message.hasPrefix("The script didn't finish") {
      replaceWebView(restoring: webView.url)
      throw BrowserArgumentError("The page didn't respond in time, so it was reset (cookies and storage kept; the page reopened). The action may not have happened; check before retrying.")
    }
  }

  /// Page CSP can block eval and new Function. Retry an expression as statements only on parse
  /// failure. Return runtime errors as data so a script never runs twice.
  private func evaluate(_ script: String) async throws -> String {
    let limit = 45.0  // below the relay's 60s, so the page answers before the agent gives up
    // Parse in isolation to avoid a spurious “Uncaught Script error.” in the page.
    let form: String?
    do {
      form = try await helper("return window.__walrus.evaluationForm(source);", ["source": script]) as? String
    } catch {
      // Only script errors leave parsing undecided. Timeouts, resets and closure end the call.
      let ns = error as NSError
      guard ns.domain == WKError.errorDomain, ns.code == WKError.javaScriptExceptionOccurred.rawValue else { throw error }
      form = nil
    }
    if let form, form.hasPrefix("invalid:") { throw BrowserArgumentError("SyntaxError: " + form.dropFirst(8)) }
    var result: Any?
    if form == "statements" {
      result = try await runInPage(BrowserScripts.evaluate(script, asStatements: true), limit: limit)
    } else {
      do {
        result = try await runInPage(BrowserScripts.evaluate(script, asStatements: false), limit: limit)
      } catch {
        guard form == nil, Self.message(for: error).contains("SyntaxError") else { throw error }
        result = try await runInPage(BrowserScripts.evaluate(script, asStatements: true), limit: limit)
      }
    }
    // The page caps these itself, but its own code can replace the builtins that does it with.
    let cap = BrowserLimits.maxEvaluateChars
    if let failure = (result as? [String: Any])?["__walrusError"] as? String {
      throw BrowserArgumentError(Self.clipped(failure, to: cap))
    }
    let text = result as? String ?? "undefined"
    return text.count > cap ? String(text.prefix(cap)) + "\n… (truncated; the result is \(text.count) characters)" : text
  }

  /// Replace the page so expired scripts can't act after failure or takeover.
  private func runInPage(_ body: String, limit: Double) async throws -> Any? {
    do {
      return try await callAsync(body, [:], world: .page, limit: limit)
    } catch let error as BrowserArgumentError where error.message.hasPrefix("The script didn't finish") {
      replaceWebView(restoring: webView.url)
      throw BrowserArgumentError(error.message
        + " The page was reset so it can't keep running (cookies and storage kept; the page reopened). Anything it did before then stays done.")
    }
  }

  /// The async overload traps on undefined. Cap promise waits at dispatch by the remaining call
  /// budget so an unsettled promise can't block later calls.
  private func callAsync(_ body: String, _ args: [String: Any], world: WKContentWorld, limit: Double) async throws -> Any? {
    let timeout = budget(limit)
    guard timeout > 0 else { throw BrowserArgumentError("Out of time for this call; nothing more was run.") }
    return try await finishOnce(timeout: timeout, timeoutMessage: "The script didn't finish within \(Int(timeout))s.") { done in
      webView.callAsyncJavaScript(body, arguments: args, in: nil, in: world) { done($0.map { $0 as Any? }) }
    }
  }

  /// Resume exactly once: from WebKit's callback, the timeout, or `teardown`, whichever comes first.
  private func finishOnce<Value>(
    timeout: Double, timeoutMessage: String, _ start: (@escaping (Result<Value, Error>) -> Void) -> Void
  ) async throws -> Value {
    if closed { throw BrowserArgumentError("The browser was closed.") }
    let id = UUID()
    return try await withCheckedThrowingContinuation { continuation in
      var pending: CheckedContinuation<Value, Error>? = continuation
      var timer: Task<Void, Never>?
      let finish: (Result<Value, Error>) -> Void = { [weak self] result in
        MainActor.assumeIsolated {
          guard let c = pending else { return }
          pending = nil
          timer?.cancel()  // don't leave a sleeping task per call for the rest of its timeout
          self?.pendingCalls[id] = nil
          c.resume(with: result)
        }
      }
      pendingCalls[id] = { finish(.failure($0)) }
      start(finish)
      // WebKit may have answered synchronously (a torn-down view): no timeout left to arm.
      guard pending != nil else { return }
      timer = Task { @MainActor in
        guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
        finish(.failure(BrowserArgumentError(timeoutMessage)))
      }
    }
  }

  /// `covering` is painted over (from the top left of `rect`).
  private func capture(_ rect: CGRect?, covering covered: [CGRect] = []) async throws -> Data {
    let config = WKSnapshotConfiguration()
    if let rect { config.rect = rect }
    config.afterScreenUpdates = true
    let image: NSImage = try await finishOnce(timeout: max(1, budget(20)), timeoutMessage: "The screenshot didn't finish in time.") { done in
      webView.takeSnapshot(with: config) { image, error in
        done(image.map { .success($0) } ?? .failure(error ?? BrowserArgumentError("The screenshot failed.")))
      }
    }
    // Retina PNG encoding takes tens of ms. Transfer sole ownership to the background task.
    let handoff = UnsendableImage(image: image)
    let png = await Task.detached(priority: .userInitiated) { Self.png(handoff.image, maxWidth: 1600, covering: covered) }.value
    guard let png else { throw BrowserArgumentError("The screenshot couldn't be encoded.") }
    return png
  }

  /// Composer capture is read-only during takeover and independent of agent deadlines and queues.
  public func userScreenshot() async throws -> URL {
    try saveScreenshot(try await capture(nil))
  }

  /// Cap each side in CSS pixels and report cropping. Long images cost tokens even when downscaled.
  static let maxElementSide: CGFloat = 4_000

  /// PDF includes offscreen content. rect uses document coordinates in CSS pixels.
  private func captureDocument(_ element: CGRect) async throws -> (data: Data, note: String?) {
    let origin = CGPoint(x: max(0, element.minX), y: max(0, element.minY))
    let full = CGSize(width: element.maxX - origin.x, height: element.maxY - origin.y)
    let size = CGSize(width: min(full.width, Self.maxElementSide), height: min(full.height, Self.maxElementSide))
    let config = WKPDFConfiguration()
    config.rect = CGRect(origin: origin, size: size)
    let pdf: Data = try await finishOnce(timeout: max(1, budget(20)), timeoutMessage: "The screenshot didn't finish in time.") { done in
      webView.createPDF(configuration: config) { done($0) }
    }
    // Decode, draw and encode up to 4000 px per side off the main actor without sharing AppKit
    // objects.
    let png = await Task.detached(priority: .userInitiated) {
      NSImage(data: pdf).flatMap { Self.png($0, maxWidth: 1600) }
    }.value
    guard let png else { throw BrowserArgumentError("The screenshot couldn't be encoded.") }
    var note: String?
    if size != full {
      note = "The element is \(Int(full.width))×\(Int(full.height))px; this shows the top-left \(Int(size.width))×\(Int(size.height))px."
        + " Screenshot a smaller element, or read the rest with browser_snapshot or browser_evaluate."
    }
    return (png, note)
  }

  /// Per page, not per thread: a reopened browser must not overwrite paths an agent was given.
  private var screenshotDir: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "walrus-browser/\(thread.id.uuidString.lowercased())/\(id.uuidString.lowercased().prefix(8))", isDirectory: true)
  }

  private func saveScreenshot(_ png: Data) throws -> URL {
    try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    screenshotCount += 1
    let file = screenshotDir.appendingPathComponent("screenshot-\(screenshotCount).png")
    try png.write(to: file, options: .atomic)
    return file
  }

  /// One image pixel per CSS pixel: Retina-sized PNGs cost the agent four times the tokens.
  nonisolated static func png(_ image: NSImage, maxWidth: CGFloat, covering covered: [CGRect] = []) -> Data? {
    var size = image.size
    guard size.width >= 1, size.height >= 1 else { return nil }
    if size.width > maxWidth { size = CGSize(width: maxWidth, height: (size.height * maxWidth / size.width).rounded()) }
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { return nil }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: CGRect(origin: .zero, size: size))
    let scale = size.width / image.size.width
    NSColor(srgbRed: 0.6, green: 0.6, blue: 0.6, alpha: 1).setFill()
    for r in covered {
      CGRect(x: r.minX * scale, y: size.height - r.maxY * scale, width: r.width * scale, height: r.height * scale).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
  }

  private static func argument(_ target: BrowserTarget?) -> Any {
    guard let target else { return NSNull() }
    var out: [String: Any] = [:]
    if let ref = target.ref { out["ref"] = ref }
    if let selector = target.selector { out["selector"] = selector }
    return out
  }

  private static func number(_ any: Any?) -> CGFloat? {
    (any as? NSNumber).map { CGFloat(truncating: $0) }
  }

  private func viewRect(_ visible: CGRect) -> CGRect {
    webView.isFlipped ? visible : CGRect(
      x: visible.minX, y: webView.bounds.height - visible.maxY, width: visible.width, height: visible.height)
  }

  private static func viewportPoint(_ point: [String: Any]?) -> CGPoint? {
    guard let point, let x = number(point["x"]), let y = number(point["y"]) else { return nil }
    return CGPoint(x: x, y: y)
  }

  private static func viewportRect(_ rect: [String: Any]?) -> CGRect? {
    guard let rect, let x = number(rect["x"]), let y = number(rect["y"]),
      let width = number(rect["width"]), let height = number(rect["height"]), width > 0, height > 0
    else { return nil }
    return CGRect(x: x, y: y, width: width, height: height)
  }

  /// Keep feedback outside WebKit so it never enters the agent's snapshots or screenshots.
  private func action(_ script: String, _ args: [String: Any]) async throws -> String? {
    try await highlightedAction(script, args)?["description"] as? String
  }

  private func highlightedAction(_ script: String, _ args: [String: Any]) async throws -> [String: Any]? {
    let result = try await helper(script, args, mutating: true) as? [String: Any]
    highlightExpiry?.cancel()
    if let point = Self.viewportPoint(result?["point"] as? [String: Any]) {
      actionHighlight = .click(point)
    } else {
      actionHighlight = Self.viewportRect(result?["rect"] as? [String: Any]).map(BrowserActionHighlight.element)
    }
    if actionHighlight != nil {
      highlightExpiry = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(650))
        guard !Task.isCancelled else { return }
        self?.actionHighlight = nil
      }
    }
    return result
  }

  /// Scroll and check for occlusion before aiming at the center for trusted pointer events and CSS
  /// hover. Synthesize missed events and aim again if leaving the last target shifted layout.
  private func movePointer(to target: BrowserTarget, for action: String) async throws {
    var point = try await helper(
      "return window.__walrus.aim(target, action);", ["target": Self.argument(target), "action": action],
      mutating: true) as? [String: Any]
    for attempt in 0..<2 {
      guard let targetPoint = Self.viewportPoint(point) else {
        throw BrowserArgumentError("Couldn't find where \(target.label) is on the page.")
      }
      sendPointerMove(to: targetPoint)
      let landed = try await helper(
        "return await window.__walrus.arrive(final);", ["final": attempt > 0], mutating: true) as? [String: Any]
      guard let again = landed?["again"] as? [String: Any] else { return }
      point = again
    }
  }

  /// Send directly to the view to keep the user's cursor still. WebKit hit-tests plain moves only
  /// for scrollbars in inactive or headless windows. A left drag gives full hover and without a
  /// preceding press WebKit reports the actual buttons (none).
  private func sendPointerMove(to css: CGPoint) {
    let scale = webView.pageZoom * webView.magnification
    let inView = CGPoint(
      x: css.x * scale, y: webView.isFlipped ? css.y * scale : webView.bounds.height - css.y * scale)
    guard let event = NSEvent.mouseEvent(
      with: .leftMouseDragged, location: webView.convert(inView, to: nil), modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: webView.window?.windowNumber ?? 0,
      context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
    else { return }
    webView.mouseDragged(with: event)
  }

  private static func normalized(_ s: String) -> String {
    s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  static func format(_ entry: BrowserConsoleEntry) -> String {
    "[\(BrowserClock.time(entry.date))] \(entry.level): \(entry.text)"
  }

  /// JavaScript exceptions carry their message in userInfo; everything else has a description.
  static func message(for error: Error) -> String {
    let ns = error as NSError
    if let message = ns.userInfo["WKJavaScriptExceptionMessage"] as? String {
      // Our helpers throw plain Errors whose message is written for the agent.
      var text = message.hasPrefix("Error: ") ? String(message.dropFirst(7)) : message
      if let line = ns.userInfo["WKJavaScriptExceptionLineNumber"] as? Int, line > 0, message.contains("SyntaxError") {
        text += " (line \(line))"
      }
      return text
    }
    return error.localizedDescription
  }

  private static func serverHint(_ error: String) -> String {
    error.localizedCaseInsensitiveContains("could not connect")
      ? " Is the dev server running? Start it in the background first, then open the page." : ""
  }
}

/// Keep delegate references weak because the content controller retains handlers beyond page
/// closure.
@MainActor
private final class BrowserWebDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
  weak var page: BrowserPage?

  init(page: BrowserPage) { self.page = page }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
  ) {
    guard let page, let url = navigationAction.request.url else { return decisionHandler(.cancel) }
    if navigationAction.shouldPerformDownload {
      page.log("navigation", "Ignored a download of \(BrowserPage.shown(url)) (the Walrus browser doesn't download files)", notable: true)
      page.tellUser(Self.noDownloads)
      return decisionHandler(.cancel)
    }
    let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
    if !BrowserURLPolicy.permits(url, allowExternal: page.allowExternal, mainFrame: mainFrame) {
      block(page, url, mainFrame: mainFrame)
      return decisionHandler(.cancel)
    }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
  ) {
    // Re-checked at the response: a frame approved just before the user revoked other sites mustn't still appear.
    if let page, let url = navigationResponse.response.url,
      !BrowserURLPolicy.permits(url, allowExternal: page.allowExternal, mainFrame: navigationResponse.isForMainFrame)
    {
      block(page, url, mainFrame: navigationResponse.isForMainFrame)
      return decisionHandler(.cancel)
    }
    if !navigationResponse.canShowMIMEType, navigationResponse.isForMainFrame {
      page?.log(
        "navigation",
        "Ignored a download of \(navigationResponse.response.url.map(BrowserPage.shown) ?? "a file") (the Walrus browser doesn't download files)",
        notable: true)
      page?.tellUser(Self.noDownloads)
      return decisionHandler(.cancel)
    }
    if navigationResponse.isForMainFrame { page?.responseStatus = (navigationResponse.response as? HTTPURLResponse)?.statusCode }
    decisionHandler(.allow)
  }

  private static let noDownloads = "This browser can't download files. Open the page in your default browser."

  private func block(_ page: BrowserPage, _ url: URL, mainFrame: Bool) {
    if mainFrame { page.navigationBlocked(url) }
    else { page.log("navigation", "Blocked a frame from loading \(BrowserPage.shown(url)) (not a local address)") }
  }

  func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
    guard let page, let url = webView.url, !BrowserURLPolicy.permits(url, allowExternal: page.allowExternal) else { return }
    webView.stopLoading()
    page.navigationBlocked(url)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    page?.loadStarted()
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    page?.committed(webView.url)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    page?.loadFailed(error, provisional: false)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    page?.loadFailed(error, provisional: true)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    page?.contentProcessCrashed()
  }

  // Answer agent dialogs immediately per BrowserDialogPolicy and report the decision in the reply.

  func webView(
    _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor @Sendable () -> Void
  ) {
    answer(webView, .alert, message: message, defaultText: nil) { _, _ in completionHandler() }
  }

  func webView(
    _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
  ) {
    answer(webView, .confirm, message: message, defaultText: nil) { accepted, _ in completionHandler(accepted) }
  }

  func webView(
    _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
    initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void
  ) {
    answer(webView, .prompt, message: prompt, defaultText: defaultText) { _, text in completionHandler(text) }
  }

  private func answer(
    _ webView: WKWebView, _ kind: BrowserDialogKind, message: String, defaultText: String?,
    _ reply: @escaping @MainActor (Bool, String?) -> Void
  ) {
    guard let page else { return reply(false, nil) }
    // A page keeps running after the user switches panes. A sheet from that page would
    // intercept Return in another chat or block the workspace behind an existing sheet.
    if page.userInControl, !page.busy, page.webView === webView, let window = webView.window,
      window.isKeyWindow, window.isVisible, window.attachedSheet == nil, !webView.isHiddenOrHasHiddenAncestor,
      let responder = window.firstResponder as? NSView, responder.isDescendant(of: webView)
    {
      let call = "\(kind.rawValue)(\"\(BrowserEvents.clip(message, 200))\")"
      return askUser(page, window, kind, message: message, defaultText: defaultText) { accepted, text, byUser in
        page.log("dialog", "\(call) was \(accepted ? "accepted" : "dismissed") \(byUser ? "by the user" : "when the agent acted again")")
        reply(accepted, text)
      }
    }
    let outcome = BrowserDialogOutcome.answer(kind, message: message, defaultText: defaultText, policy: page.dialogPolicy)
    page.log("dialog", outcome.note, notable: true)
    // With a policy set, an agent's action is answering, and its reply says how.
    if page.dialogPolicy == nil {
      let hint = page.userInControl ? "Click the page to answer dialogs." : "Click Take over to answer dialogs."
      page.tellUser("\(kind.rawValue)() was dismissed. \(hint)")
    }
    reply(outcome.accepted, outcome.text)
  }

  /// Register dismissal so agent calls and closure never wait on an unanswered sheet.
  private func askUser(
    _ page: BrowserPage, _ window: NSWindow, _ kind: BrowserDialogKind, message: String, defaultText: String?,
    _ done: @escaping @MainActor (Bool, String?, Bool) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = message
    alert.addButton(withTitle: "OK")
    if kind != .alert { alert.addButton(withTitle: "Cancel") }
    let field: NSTextField? = kind == .prompt ? NSTextField(string: defaultText ?? "") : nil
    if let field {
      field.frame = CGRect(x: 0, y: 0, width: 260, height: 24)
      alert.accessoryView = field
    }
    var byUser = true
    page.userDialog = { [weak window] in
      byUser = false
      window?.endSheet(alert.window, returnCode: .abort)
    }
    alert.beginSheetModal(for: window) { [weak page] response in
      MainActor.assumeIsolated {
        page?.userDialog = nil
        let accepted = response == .alertFirstButtonReturn || (kind == .alert && byUser)
        done(accepted, accepted ? field?.stringValue : nil, byUser)
      }
    }
  }

  func webView(
    _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
  ) {
    page?.log("dialog", "A file chooser opened; the Walrus browser can't upload files, so it was cancelled", notable: true)
    page?.tellUser("This browser can't upload files. Open the page in your default browser.")
    completionHandler(nil)
  }

  /// One page, no tabs: a link or script that opens a window loads in this page instead.
  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url {
      page?.log("navigation", "Opened \(BrowserPage.shown(url)) in this page instead of a new window", notable: true)
      webView.load(navigationAction.request)
    }
    return nil
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
    page?.hooked(body, network: message.name == "walrusNetwork")
  }
}

/// WebKit relinquishes the bitmap before background encoding so only one task owns it at a time.
private struct UnsendableImage: @unchecked Sendable {
  let image: NSImage
}
