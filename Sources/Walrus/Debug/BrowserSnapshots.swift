import AppKit
import SwiftUI
import WalrusBrowser
import WalrusCore
import WebKit

/// The built-in browser: a pane docked beside its agent's thread, the pane while the agent
/// drives it and after the user takes over, and its settings. The page is real WebKit output
/// rendered first, because a live WKWebView doesn't draw into an offscreen snapshot.
@MainActor
enum BrowserSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "storefront", path: "/Users/dev/Projects/storefront")
    var thread = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Add a coupon field to checkout", cwd: project.path, branch: "coupons")
    thread.updated = Date()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-browser-snap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let m = AppModel(store: Store(
      stateURL: tmp.appendingPathComponent("state.json"), threadsDir: tmp.appendingPathComponent("threads")))
    m.projects = [project]
    m.threads = [thread]
    m.selection = thread.id
    let session = m.session(for: thread)
    session.items = DemoData.items
    session.status = .working
    session.models = [SessionChoice(id: "default", name: "Default model")]
    session.currentModel = "default"

    // Open the browser the way an agent does, through the app's own admission and docking:
    // a mistake in that wiring shows up here as a missing pane.
    var opened: BrowserReply?
    Task { opened = await m.browsers.perform(BrowserRequest(thread: thread, command: .navigate(url: "about:blank"), allowExternal: false)) }
    let openBy = Date().addingTimeInterval(10)
    while opened == nil && Date() < openBy { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    guard opened?.isError == false, let page = m.browsers.page(thread: thread.id),
      m.workspace.threadIDs.contains(page.id)
    else {
      print("snapshot browser: the app didn't open and dock a browser: \(opened?.text ?? "no reply")")
      return
    }
    // The page is rendered at each shot's pane size, as a live web view would reflow.
    guard let wide = load(page, html: checkoutPage, size: CGSize(width: 700, height: 685)),
      let narrow = load(page, html: checkoutPage, size: CGSize(width: 760, height: 475))
    else {
      print("snapshot browser: the demo page didn't render")
      return
    }
    BrowserPaneView.snapshotPreviews[page.id] = wide
    defer { BrowserPaneView.snapshotPreviews[page.id] = nil }
    page.log("error", "Uncaught TypeError: Cannot read properties of undefined (reading 'percent') (checkout.js:42)")
    page.stageForSnapshot(activity: "Clicking Apply coupon button", busy: true)

    let renderer = Snapshots.Renderer(dir: r.dir, model: m)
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
    renderer.shot("browser-pane", CGSize(width: 760, height: 560), settle: 0.3) {
      BrowserPaneView(page: page, context: .pane(active: true, multiple: true, zoomed: false))
    }

    page.userInControl = true
    page.navigationBlocked(URL(string: "https://payments.example.com/checkout")!)
    renderer.shot("browser-pane-takeover", CGSize(width: 760, height: 560), settle: 0.3) {
      BrowserPaneView(page: page, context: .pane(active: false, multiple: true, zoomed: false))
    }

    renderer.shot("browser-settings", CGSize(width: 660, height: 600), settle: 0.3) {
      BrowserSettings()
    }
    m.browsers.closeAll()
  }

  /// Load `html` as if served by a local dev server into a `size` viewport, then capture what WebKit drew.
  private static func load(_ page: BrowserPage, html: String, size: CGSize) -> NSImage? {
    page.webView.frame = CGRect(origin: .zero, size: size)
    page.webView.loadHTMLString(html, baseURL: URL(string: "http://localhost:5173/checkout"))
    let deadline = Date().addingTimeInterval(5)
    repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } while page.webView.isLoading && Date() < deadline
    var image: NSImage?
    var done = false
    page.webView.takeSnapshot(with: WKSnapshotConfiguration()) { img, _ in
      image = img
      done = true
    }
    while !done && Date() < deadline.addingTimeInterval(5) { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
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
