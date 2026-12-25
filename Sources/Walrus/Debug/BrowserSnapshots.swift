import AppKit
import SwiftUI
import WalrusBrowser
import WalrusCore
import WebKit

/// The built-in browser: a pane docked beside its agent's thread, the pane while the agent
/// drives it and after the user takes over, and its settings. The page is real WebKit output
/// rendered first, because a live WKWebView doesn't draw into an offscreen snapshot.
@MainActor
enum BrowserSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    BrowserChecks.run()
    let project = Project(name: "storefront", path: "/Users/dev/Projects/storefront")
    var thread = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Add a coupon field to checkout", cwd: project.path, branch: "coupons")
    thread.updated = Date()

    let m = Snapshots.scratchModel("browser-snap")
    m.config.browserAutoOpen = true
    m.config.browserEnabled = true
    m.config.browserAllowExternal = false
    defer { m.browsers.closeAll() }
    m.stage([project], [thread])
    let session = m.session(for: thread)
    session.items = [
      ChatItem(id: "request", kind: .user, text: "Add a coupon field to checkout and test it in the browser."),
      ChatItem(id: "checking", kind: .assistant, text: "The field is in place. I’ll try a coupon and check the order total."),
    ]
    session.status = .working
    session.models = [SessionChoice(id: "default", name: "Default model")]
    session.currentModel = "default"

    // Open the browser the way an agent does, through the app's own admission and docking:
    // a mistake in that wiring shows up here as a missing pane.
    func perform(_ command: BrowserCommand, for owner: ThreadInfo) -> Bool {
      let reply = Snapshots.result(upTo: 10) {
        await m.browsers.perform(BrowserRequest(thread: owner, command: command, allowExternal: false))
      }
      if reply?.isError == false { return true }
      print("snapshot browser: \(command.activity): \(reply?.text ?? "no reply")")
      Snapshots.record("browser \(command.activity)")
      return false
    }
    guard perform(.navigate(url: "about:blank"), for: thread), let page = m.browsers.page(thread: thread.id),
      m.workspace.threadIDs.contains(page.id)
    else {
      print("snapshot browser: the app didn't open and dock a browser")
      Snapshots.record("browser did not open and dock")
      return
    }
    // The page is rendered at each shot's pane size, as a live web view would reflow.
    guard let wide = load(page, html: checkoutPage, size: CGSize(width: 700, height: 685)),
      let narrow = load(page, html: checkoutPage, size: CGSize(width: 760, height: 475))
    else {
      print("snapshot browser: the demo page didn't render")
      Snapshots.record("browser demo page did not render")
      return
    }
    BrowserPaneView.snapshotPreviews[page.id] = wide
    defer { BrowserPaneView.snapshotPreviews[page.id] = nil }
    page.log("error", "Uncaught TypeError: Cannot read properties of undefined (reading 'percent') (checkout.js:42)")
    page.log("log", "Cart loaded: 3 items")
    page.log("warn", "Coupon input is uncontrolled")
    page.stageForSnapshot(activity: "Clicking Apply coupon button", busy: true)

    let renderer = Snapshots.Renderer(dir: r.dir, model: m)
    /// The page's pane as it is mounted beside a chat.
    func pane(
      _ shown: BrowserPage, active: Bool = true, drawer: BrowserDrawer? = nil, servers: ServerSuggestions? = nil
    ) -> BrowserPaneView {
      BrowserPaneView(
        page: shown, context: .pane(active: active, multiple: true, zoomed: false), drawer: drawer, servers: servers)
    }
    let paneSize = CGSize(width: 760, height: 560)
    if let root = m.workspace.root {
      renderer.shot("browser-workspace", CGSize(width: 1400, height: 820), settle: 0.4) {
        VStack(spacing: 0) {
          Theme.sidebar.frame(height: 52)  // toolbar stand-in
          Hairline()
          WorkspaceView(root: root)
        }
      }
    }
    BrowserPaneView.snapshotPreviews[page.id] = narrow
    renderer.shot("browser-pane", paneSize, settle: 0.3) { pane(page) }

    renderer.shot("browser-pane-console", paneSize, settle: 0.3) { pane(page, drawer: .console) }

    // What the agent did, a failure included.
    _ = Snapshots.result(upTo: 10) {
      await m.browsers.perform(BrowserRequest(
        thread: thread, command: .click(target: BrowserTarget(selector: "#pay", element: "Pay button"), double: false), allowExternal: false))
    }
    _ = perform(.snapshot(target: nil), for: thread)
    if !page.activityLog.entries.contains(where: \.failed) || page.activity?.state != .done {
      print("FAIL snapshot browser: a failed action and the one after it should be listed")
      Snapshots.record("browser activity list")
    }
    renderer.shot("browser-pane-activity", paneSize, settle: 0.3) { pane(page, drawer: .activity) }

    // The empty address field, with what is listening on this Mac.
    let blank = BrowserPage(thread: thread)
    renderer.shot("browser-pane-servers", CGSize(width: 760, height: 400), settle: 0.3) {
      pane(blank, servers: ServerSuggestions(showing: [
        LocalServer(port: 5173, process: "node", inCheckout: true), LocalServer(port: 3000, process: "node"),
        LocalServer(port: 8000, process: "python3.12"),
      ]))
    }

    // As narrow as a pane gets beside a chat.
    for width in [340, 400] {
      renderer.shot("browser-pane-\(width)", CGSize(width: width, height: 480), settle: 0.3) { pane(page, drawer: .console) }
    }

    // Picking an element: outlined under the pointer, named in the status line.
    if load(page, html: checkoutPage, size: CGSize(width: 760, height: 475)) != nil {
      page.setPicking(true)
      page.pickHover(at: CGPoint(x: 688, y: 247))
      Snapshots.wait(upTo: 3, step: 0.02) { page.pickTarget != nil }
      renderer.shot("browser-pane-pick", paneSize, settle: 0.1) { pane(page) }
      page.setPicking(false)
    }

    // A phone-sized page scaled into the pane, with the agent's highlight on the scaled field.
    page.setPageSize(.phone)
    let coupon = BrowserCommand.type(
      target: BrowserTarget(selector: "#coupon", element: "Coupon code"), text: "WELCOME10", clear: true, submit: false)
    // Typing scrolls the field into view, so the picture is taken after it, and the highlight comes from a second try.
    if load(page, html: checkoutPage, size: CGSize(width: 390, height: 844)) != nil, perform(coupon, for: thread),
      let phone = capture(page), perform(coupon, for: thread)
    {
      BrowserPaneView.snapshotPreviews[page.id] = phone
      renderer.shot("browser-pane-phone", paneSize, settle: 0.05) { pane(page) }
    } else {
      print("FAIL snapshot browser: the phone page didn't render")
      Snapshots.record("browser phone page")
    }
    page.setPageSize(.fit)
    BrowserPaneView.snapshotPreviews[page.id] = narrow

    // The status line's error count and the toolbar's camera hand the page to the composer.
    m.sendConsole(of: page)
    if m.drafts[thread.id]?.contains("reading 'percent'") != true {
      print("snapshot browser: console errors should be offered to the thread's composer")
    }
    m.drafts[thread.id] = nil
    m.attachScreenshot(of: page)
    Snapshots.wait(upTo: 10, step: 0.01) { m.draftAttachments[thread.id] != nil }
    if let shots = m.draftAttachments[thread.id], shots.count == 1, shots[0].kind == .image {
      m.removeAttachments(shots, from: thread.id)
    } else {
      print("snapshot browser: the camera should attach one image to the thread's composer")
    }

    let apply = BrowserTarget(selector: "button", element: "Apply coupon button")
    m.removeFromWorkspace(page.id)
    guard perform(.click(target: apply, double: false), for: thread), case .click = page.actionHighlight,
      !m.workspace.threadIDs.contains(page.id)
    else {
      print("snapshot browser: clicking in the hidden page should report its viewport point and keep the pane hidden")
      return
    }
    m.showBrowser(page)
    guard m.selection == page.id else {
      print("snapshot browser: Show should dock and focus the hidden page")
      return
    }
    renderer.shot("browser-pane-click", paneSize, settle: 0.05) { pane(page) }

    page.stageForSnapshot(activity: "Clicking Apply coupon button", busy: true)
    page.userInControl = true
    page.navigationBlocked(URL(string: "https://payments.example.com/checkout")!)
    renderer.shot("browser-pane-takeover", paneSize, settle: 0.3) { pane(page, active: false) }

    renderer.shot("browser-settings", CGSize(width: 660, height: 960), settle: 0.3) {
      BrowserSettings()
    }
    page.userInControl = false
    m.removeFromWorkspace(page.id)
    guard perform(.type(target: BrowserTarget(selector: "#coupon"), text: "WELCOME10", clear: true, submit: false), for: thread),
      case .element = page.actionHighlight, perform(.pressKey("Tab"), for: thread), case .element = page.actionHighlight,
      !m.workspace.threadIDs.contains(page.id)
    else {
      print("snapshot browser: typing in the hidden page should highlight the field and keep the pane hidden")
      return
    }
    page.stageForSnapshot(activity: "Checking the order total", busy: true)

    m.config.browserAutoOpen = false
    let child = ThreadInfo(projectID: project.id, agent: "codex", title: "Check keyboard navigation", cwd: project.path,
                           parentThreadID: thread.id)
    m.threads.append(child)
    guard perform(.navigate(url: "about:blank"), for: child), let childPage = m.browsers.page(thread: child.id),
      !m.workspace.threadIDs.contains(childPage.id)
    else {
      print("snapshot browser: the subagent's new page should start hidden")
      return
    }
    let childSession = m.session(for: child)
    childSession.items = [ChatItem(id: "keyboard", kind: .assistant, text: "I’ll check the tab order through checkout.")]
    childSession.status = .working
    childPage.stageForSnapshot(activity: "Pressing Tab", busy: true)
    m.placeThread(child.id, beside: thread.id, edge: .trailing)
    m.selection = thread.id
    if let root = m.workspace.root {
      renderer.shot("browser-hidden-busy", CGSize(width: 1480, height: 650)) {
        VStack(spacing: 0) {
          TopBar(git: ChromeGitMonitor(), sidebarVisible: true, sidebarWidth: Theme.sidebarDefaultWidth)
          Hairline()
          HStack(spacing: 0) {
            SidebarView(allProjectsOverride: false).frame(width: Theme.sidebarDefaultWidth)
            Hairline(vertical: true)
            WorkspaceView(root: root)
          }
        }
      }
    }

    // The user opens a browser themselves (top bar globe, ⇧⌘O) for a thread whose agent hasn't
    // used one: an empty page that agent will share, docked and selected; the globe hides it again.
    let own = ThreadInfo(projectID: project.id, agent: "claude", title: "Polish the order summary", cwd: project.path)
    m.threads.append(own)
    m.placeThread(own.id, beside: thread.id, edge: .trailing)
    m.selection = own.id
    m.toggleBrowser()
    guard let ownPage = m.browsers.page(thread: own.id), m.workspace.threadIDs.contains(ownPage.id),
      m.selection == ownPage.id, m.browserThread?.id == own.id, m.isBrowserShown(for: own)
    else {
      print("snapshot browser: the globe should open, dock and select a page for the selected thread")
      return
    }
    if let root = m.workspace.root {
      renderer.shot("browser-user-opened", CGSize(width: 1480, height: 650), settle: 0.3) {
        VStack(spacing: 0) {
          TopBar(git: ChromeGitMonitor(), sidebarVisible: true, sidebarWidth: Theme.sidebarDefaultWidth)
          Hairline()
          WorkspaceView(root: root)
        }
      }
    }
    m.toggleBrowser()
    guard m.browsers.page(thread: own.id) === ownPage, !m.workspace.threadIDs.contains(ownPage.id),
      m.selection == own.id
    else {
      print("snapshot browser: toggling again should hide the pane, keep the page and select the thread")
      return
    }
    guard perform(.navigate(url: "about:blank"), for: own), m.browsers.page(thread: own.id) === ownPage else {
      print("snapshot browser: the agent should drive the page the user opened")
      return
    }
  }

  /// Load `html` as if served by a local dev server into a `size` viewport, then capture what WebKit drew.
  private static func load(_ page: BrowserPage, html: String, size: CGSize) -> NSImage? {
    page.webView.frame = CGRect(origin: .zero, size: size)
    page.webView.loadHTMLString(html, baseURL: URL(string: "http://localhost:5173/checkout"))
    Snapshots.spin(0.05)
    Snapshots.wait(upTo: 5, step: 0.05) { !page.webView.isLoading }
    return capture(page)
  }

  private static func capture(_ page: BrowserPage) -> NSImage? {
    var image: NSImage?
    var done = false
    page.webView.takeSnapshot(with: WKSnapshotConfiguration()) { img, _ in
      image = img
      done = true
    }
    Snapshots.wait(upTo: 5, step: 0.05) { done }
    return image
  }

  static let checkoutPage = """
    <!doctype html><html><head><title>Checkout · Storefront</title><style>
    body { font: 14px -apple-system, system-ui, sans-serif; margin: 0; background: #f6f7f9; color: #1d2330; }
    header { background: #fff; border-bottom: 1px solid #e4e7ec; padding: 14px 28px; font-weight: 600; font-size: 16px; }
    main { display: grid; grid-template-columns: 1fr 300px; gap: 24px; padding: 24px 28px; }
    .card { background: #fff; border: 1px solid #e4e7ec; border-radius: 10px; padding: 18px; }
    h2 { font-size: 15px; margin: 0 0 12px; }
    .item { display: flex; justify-content: space-between; padding: 10px 0; border-top: 1px solid #f0f1f4; }
    .item:first-of-type { border-top: 0; }
    label { display: block; font-size: 12px; color: #5b6475; margin: 14px 0 6px; }
    .row { display: flex; gap: 8px; }
    input { flex: 1; border: 1px solid #cfd4dc; border-radius: 7px; padding: 8px 10px; font: inherit; }
    button { border: 0; border-radius: 7px; padding: 8px 14px; font: inherit; font-weight: 600; background: #3b5bdb; color: #fff; }
    .total { display: flex; justify-content: space-between; font-weight: 600; font-size: 16px; margin-top: 14px; }
    .muted { color: #8a93a3; }
    </style></head><body>
    <header>Storefront</header>
    <main>
      <section class="card"><h2>Your cart</h2>
        <div class="item"><span>Ceramic pour-over set</span><span>$48.00</span></div>
        <div class="item"><span>Whole-bean coffee, 1 kg</span><span>$32.00</span></div>
        <div class="item"><span>Gooseneck kettle</span><span>$65.00</span></div>
      </section>
      <aside class="card"><h2>Order summary</h2>
        <div class="item"><span class="muted">Subtotal</span><span>$145.00</span></div>
        <div class="item"><span class="muted">Shipping</span><span>Free</span></div>
        <label for="coupon">Coupon code</label>
        <div class="row"><input id="coupon" value="WELCOME10"><button>Apply</button></div>
        <div class="total"><span>Total</span><span>$145.00</span></div>
      </aside>
    </main></body></html>
    """
}
