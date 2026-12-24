import AppKit
import Network
import SwiftUI
import WalrusBrowser
import WalrusCore
import WebKit

/// Headless checks of the browser against real WebKit and a small server on this Mac, run with
/// the `Browser` snapshots. `walrus-tests` can't reach the engine. They print `PASS` / `FAIL`.
@MainActor
enum BrowserChecks {
  static func run() {
    guard let server = CheckServer() else { return check(false, "the check server starts") }
    defer { server.stop() }
    let browsers = BrowserManager()
    defer { browsers.closeAll() }
    let rig = Rig(browsers: browsers, base: server.base)
    guard rig.call(.navigate(url: rig.base + "/")).isError == false, let page = rig.page else {
      return check(false, "the check page opens")
    }
    checkRequests(rig, page)
    checkScroll(rig)
    checkResize(rig, page)
    checkScaledPane(rig, page)
    checkPicker(rig, page)
  }

  static func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL") browser: \(what)")
    if !ok { Snapshots.record("browser: \(what)") }
  }

  /// One thread's browser, driven the way an agent drives it.
  @MainActor
  struct Rig {
    let browsers: BrowserManager
    let base: String
    let thread = ThreadInfo(projectID: UUID(), agent: "claude", title: "Check", cwd: "/tmp")

    var page: BrowserPage? { browsers.page(thread: thread.id) }

    func call(_ command: BrowserCommand) -> BrowserReply {
      var reply: BrowserReply?
      Task { reply = await browsers.perform(BrowserRequest(thread: thread, command: command, allowExternal: false)) }
      Snapshots.wait(upTo: 20, step: 0.01) { reply != nil }
      return reply ?? .error("no reply")
    }

    /// Runs `script` in the page and compares the JSON text it returns.
    func expect(_ script: String, _ expected: String, _ what: String) {
      let reply = call(.evaluate(script))
      let value = reply.text.components(separatedBy: "\n\n").first ?? ""
      check(!reply.isError && value == expected, what + (value == expected ? "" : ": got \(reply.text)"))
    }
  }

  // MARK: - Scroll and size

  private static func checkScroll(_ rig: Rig) {
    func scroll(_ target: String?, dx: Double? = nil, dy: Double? = nil, _ expected: String, _ what: String) {
      let reply = rig.call(.scroll(target: target.map { BrowserTarget(selector: $0) }, dx: dx, dy: dy))
      check(!reply.isError && reply.text.hasPrefix(expected), what + (reply.text.hasPrefix(expected) ? "" : ": \(reply.text)"))
    }
    _ = rig.call(.navigate(url: rig.base + "/long"))
    scroll(nil, dy: 600, "Scrolled the page 600 px down, now at 600 of ", "the page scrolls by an amount")
    rig.expect("scrollY", "600", "the page is where the reply says")
    scroll("#row", dy: 50, "Scrolled region \"List\" 50 px down", "an element's own scrollable area scrolls")
    rig.expect("scrollY", "600", "and the page behind it stays")
    scroll("#end", "Scrolled button \"End\" into view", "an element comes into view")
    rig.expect("const r = document.querySelector('#end').getBoundingClientRect(); return r.top >= 0 && r.bottom <= innerHeight;",
      "true", "it is inside the viewport")
    scroll(nil, dy: -500, "Scrolled the page 500 px up", "a negative amount scrolls back")
    scroll(nil, dy: 99_999, "Scrolled the page 500 px down", "the page scrolls to its end")
    scroll(nil, dy: 600, "the page didn't scroll", "a scroll past the end says so")
    _ = rig.call(.navigate(url: rig.base + "/shell"))
    scroll(nil, dy: 300, "Scrolled main 300 px down", "an app that scrolls a panel scrolls that panel")
    let missing = rig.call(.scroll(target: BrowserTarget(selector: "#nope"), dx: nil, dy: 10))
    check(missing.isError && missing.text.contains("No element matches"), "a missing element is an error")
  }

  private static func checkResize(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/long"))
    let phone = rig.call(.resize(.phone))
    check(phone.text.hasPrefix("The page is now 390×844."), "a page with no pane resizes: \(phone.text.prefix(40))")
    rig.expect("matchMedia('(max-width: 400px)').matches", "true", "media queries follow the size")
    let shot = rig.call(.screenshot(target: nil))
    let size = shot.image.flatMap(NSBitmapImageRep.init(data:)).map { "\($0.pixelsWide)×\($0.pixelsHigh)" }
    check(size == "390×844", "a screenshot has the page's size: \(size ?? "none")")
    check(rig.call(.resize(.fit)).text.hasPrefix("The page is now 1280×800 (following its pane)."), "fit goes back")
  }

  /// The real pane in an invisible window, with a page bigger than it: what is drawn, where the
  /// pointer lands and what a screenshot captures all have to agree on the scale.
  private static func checkScaledPane(_ rig: Rig, _ page: BrowserPage) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-browser-checks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = Snapshots.scratchModel(in: dir)
    let window = Snapshots.hiddenWindow(
      NSHostingView(rootView: BrowserPaneView(page: page, context: .pane(active: true, multiple: false, zoomed: false))
        .environment(model)),
      size: CGSize(width: 720, height: 560))
    defer {
      window.contentView = nil
      window.close()
      page.setPageSize(.fit)
    }
    _ = rig.call(.navigate(url: rig.base + "/target"))
    let fitted = rig.call(.resize(.fit))
    let pane = page.webView.convert(page.webView.bounds, to: nil)
    check(pane.width == 720 && fitted.text.hasPrefix("The page is now 720×\(Int(pane.height))"), "fit follows the pane")

    for size in [BrowserPageSize.desktop, .phone] {
      let name = size.name
      let reply = rig.call(.resize(size))
      check(reply.text.hasPrefix("The page is now \(size.dimensions ?? "")."), "\(name): the page is laid out at its size in the pane")
      let placement = size.placement(in: pane.size)
      let expected = CGRect(
        x: placement.frame.minX, y: pane.maxY - placement.frame.maxY, width: placement.frame.width, height: placement.frame.height)
      let shown = page.webView.convert(page.webView.bounds, to: nil)
      check(near(shown, expected), "\(name): it is scaled to fit and centered: \(shown)")
      if let layer = page.webView.layer, let root = window.contentView?.layer {
        check(abs(layer.convert(layer.bounds, to: root).width - expected.width) < 1, "\(name): what is drawn has that scale too")
      } else {
        check(false, "\(name): the web view is layer-backed")
      }

      // The agent's pointer, and a real mouse event at the place the user sees the button.
      let clicked = rig.call(.click(target: BrowserTarget(selector: "#target"), double: false))
      check(!clicked.isError, "\(name): an agent's click lands")
      rig.expect("log.splice(0).join()", "\"move true,click\"", "\(name): with a real pointer move on the button")
      rig.expect("document.querySelector('#target').matches(':hover')", "true", "\(name): and CSS :hover")
      let button = CGPoint(x: 150, y: 220)  // the middle of #target, in page coordinates
      let point = page.webView.convert(
        CGPoint(x: button.x, y: page.webView.isFlipped ? button.y : page.webView.bounds.height - button.y), to: nil)
      let seen = CGPoint(x: expected.minX + button.x * placement.scale, y: expected.maxY - button.y * placement.scale)
      check(hypot(point.x - seen.x, point.y - seen.y) < 1, "\(name): page and pane agree where the button is")
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(
          with: type, location: seen, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
        if type == .leftMouseDown { page.webView.mouseDown(with: event) } else { page.webView.mouseUp(with: event) }
      }
      Snapshots.spin(0.3)
      // Within a point of the pane, which is up to two of a page shown at half size.
      rig.expect("const [x, y] = at.split(','); return log.includes('click') && Math.abs(x - 150) <= 2 && Math.abs(y - 220) <= 2;", "true", "\(name): the user's click lands where it looks")
      _ = rig.call(.evaluate("log.length = 0"))

      let image = rig.call(.screenshot(target: nil)).image.flatMap(NSBitmapImageRep.init(data:))
      check(image?.pixelsWide == Int(page.webView.bounds.width), "\(name): a screenshot isn't scaled down")
      let element = rig.call(.screenshot(target: BrowserTarget(selector: "#target"))).image.flatMap(NSBitmapImageRep.init(data:))
      let middle = element?.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB)
      check(element?.pixelsWide == 200 && element?.pixelsHigh == 40 && (middle?.greenComponent ?? 0) > 0.4 && (middle?.redComponent ?? 1) < 0.2,
        "\(name): an element's screenshot is that element")
    }
  }

  /// Picking with real mouse events in the pane: what the message gets, and what the page doesn't.
  private static func checkPicker(_ rig: Rig, _ page: BrowserPage) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-browser-checks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = Snapshots.scratchModel(in: dir)
    let window = Snapshots.hiddenWindow(
      NSHostingView(rootView: BrowserPaneView(page: page, context: .pane(active: true, multiple: false, zoomed: false))
        .environment(model)),
      size: CGSize(width: 720, height: 560))
    let thread = rig.thread.id
    defer {
      window.contentView = nil
      window.close()
      page.setPageSize(.fit)
      model.removeAttachments(model.draftAttachments[thread] ?? [], from: thread)
    }
    var surface: BrowserPickerView? { window.contentView?.firstDescendant(of: BrowserPickerView.self) }
    func send(_ type: NSEvent.EventType, to selector: String) {
      let reply = rig.call(.evaluate(
        "(() => { const r = document.querySelector('\(selector)').getBoundingClientRect(); return (r.x + r.width / 2) + ' ' + (r.y + r.height / 2); })()"))
      let parts = reply.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: " ").compactMap { Double($0) }
      guard parts.count == 2 else { return check(false, "\(selector) is on the page: \(reply.text)") }
      let web = page.webView
      let point = web.convert(CGPoint(x: parts[0], y: web.isFlipped ? parts[1] : web.bounds.height - parts[1]), to: nil)
      guard let event = NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
      // Moves reach the picker through its tracking area, which needs a key window.
      if type == .mouseMoved { surface?.mouseMoved(with: event) } else { window.sendEvent(event) }
    }
    func startPicking() -> Bool {
      page.setPicking(true)
      return Snapshots.wait(upTo: 2, step: 0.02) { surface.map { window.firstResponder === $0 && $0.bounds.width > 1 } == true }
    }

    _ = rig.call(.navigate(url: rig.base + "/form"))
    page.setPageSize(.phone)
    Snapshots.spin(0.4)
    _ = rig.call(.type(target: BrowserTarget(selector: "#password"), text: "hunter2secret", clear: true, submit: false))
    _ = rig.call(.type(target: BrowserTarget(selector: "#email"), text: "ada@typed.secret", clear: true, submit: false))
    _ = rig.call(.type(target: BrowserTarget(selector: "#bio"), text: "biosecret", clear: true, submit: false))
    _ = rig.call(.type(target: BrowserTarget(selector: "#rich"), text: "richsecret", clear: true, submit: false))
    _ = rig.call(.evaluate("(events.length = 0, listeners = 0)"))

    check(startPicking(), "picking takes the pointer and the keyboard")
    send(.mouseMoved, to: "#save")
    let found = Snapshots.wait(upTo: 2, step: 0.02) { page.pickTarget != nil }
    check(found && page.pickTarget?.description == "button \"Save\"" && page.pickTarget?.rect.size == CGSize(width: 120, height: 30),
      "hovering outlines the element under the pointer")
    send(.leftMouseDown, to: "#save")
    send(.leftMouseUp, to: "#save")
    let inserted = Snapshots.wait(upTo: 5, step: 0.02) { model.drafts[thread] != nil && model.draftAttachments[thread] != nil }
    let draft = model.drafts[thread] ?? ""
    check(inserted && draft.contains("Element on \(rig.base)/form:") && draft.contains("Selector: `#save`")
      && draft.contains("button “Save”") && draft.contains("<button id=\"save\""), "a click puts the element into the message")
    check(model.draftAttachments[thread]?.map(\.kind) == [.image], "with one picture")
    Snapshots.spin(0.2)
    check(!page.isPicking && surface == nil, "and picking ends")
    rig.expect("JSON.stringify([events, listeners])", "\"[[],0]\"", "the page got no click, and no listener was added to it")

    // The whole form: every kind of entered value stays out of the text and the picture.
    model.removeAttachments(model.draftAttachments[thread] ?? [], from: thread)
    model.drafts[thread] = nil
    page.setPicking(true)
    var picked: (element: BrowserPickedElement, screenshot: URL?)??
    Task { picked = .some(await page.pick(at: CGPoint(x: 385, y: 5))) }
    Snapshots.wait(upTo: 5, step: 0.02) { picked != nil }
    if let (element, file) = picked ?? nil {
      let text = ComposerSnippet.element(element, url: nil)
      check(element.html.contains("<form") && element.html.contains("type=\"password\"") && element.html.contains("biography"),
        "a form's markup is described")
      let leaked = ["hunter2", "typed.secret", "biosecret", "richsecret", "csrfsecret", "Pickedcity"].filter(text.contains)
      check(leaked.isEmpty, "nothing entered in the form is in the text" + (leaked.isEmpty ? "" : ": \(leaked) in \(text)"))
      let image = file.flatMap { try? Data(contentsOf: $0) }.flatMap(NSBitmapImageRep.init(data:))
      let covered = [30, 70, 120, 180, 230].map { y in image?.colorAt(x: 100, y: y).map { abs($0.redComponent - 0.6) < 0.05 } ?? false }
      check(covered == Array(repeating: true, count: 5), "entered values are covered in the picture: \(covered)")
      let open = image?.colorAt(x: 380, y: 30)?.redComponent ?? 0
      check(open > 0.95, "the rest of the picture isn't")
    } else {
      check(false, "the form can be picked")
    }

    // The selector is one the agent's own tools find the same element with.
    page.setPicking(true)
    picked = nil
    Task { picked = .some(await page.pick(at: CGPoint(x: 60, y: 325))) }
    Snapshots.wait(upTo: 5, step: 0.02) { picked != nil }
    let selector = (picked ?? nil)?.element.selector ?? ""
    rig.expect("document.querySelector(\(JSON.string(selector).compact)).textContent", "\"Second\"",
      "a selector for an element with no id finds it (\(selector))")

    // Every way out.
    _ = startPicking()
    if let escape = Snapshots.keyDown("\u{1B}", code: 53, in: window) { window.sendEvent(escape) }
    check(!page.isPicking, "Esc cancels")
    _ = startPicking()
    _ = rig.call(.navigate(url: rig.base + "/form"))
    check(!page.isPicking && page.pickTarget == nil, "a navigation cancels")
    _ = startPicking()
    window.contentView = NSView()
    check(Snapshots.wait(upTo: 2, step: 0.02) { !page.isPicking }, "hiding the pane cancels")
    check(model.drafts[thread] == nil, "a cancelled pick adds nothing")
  }

  private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
  }

  // MARK: - Requests

  private static func checkRequests(_ rig: Rig, _ page: BrowserPage) {
    func recorded(_ line: String) -> Bool {
      Snapshots.wait(upTo: 3, step: 0.02) { page.requests.contains { $0.line.hasPrefix(line) } }
    }
    let base = rig.base

    let reply = rig.call(.evaluate("(await fetch('/boom?token=s3cret', { method: 'post', body: 's3cret' })).status"))
    check(reply.text.hasPrefix("500") && reply.text.contains("1 failed request (browser_network shows all):\n  POST \(base)/boom → 500"),
      "an action's reply names the request that failed")
    rig.expect("(await fetch(new Request('/missing', { method: 'PUT' }))).status", "404", "fetch takes a Request")
    check(recorded("PUT \(base)/missing → 404"), "a Request's method and URL are recorded")
    rig.expect("(await (await fetch(new URL('/ok', location.href))).text())", "\"ok\"", "a response body still reads")
    check(recorded("GET \(base)/ok → 200"), "a request that worked is recorded too")

    // A second window without the hook is the reference for what the originals look like.
    rig.expect(
      """
      const frame = document.body.appendChild(document.createElement('iframe'));
      const theirs = frame.contentWindow;
      const look = (w) => {
        const seen = [];
        for (const [o, k] of [[w, 'fetch'], [w.XMLHttpRequest.prototype, 'open'], [w.XMLHttpRequest.prototype, 'send']]) {
          const d = Object.getOwnPropertyDescriptor(o, k), f = d.value;
          seen.push([f.name, f.length, d.writable, d.enumerable, d.configurable, 'prototype' in f, Object.keys(f).length,
            /\\[native code\\]/.test(String(f)), /\\[native code\\]/.test(w.Function.prototype.toString.call(f))]);
        }
        return JSON.stringify(seen);
      };
      const same = look(window) === look(theirs);
      const answers = async (w) => {
        const out = [];
        for (const f of [() => w.fetch.call({}, '/ok'), () => w.fetch(), () => w.fetch('http://['), () => new w.fetch('/ok')]) {
          try { const p = f(); out.push(Object.prototype.toString.call(p)); await p; out.push('ok'); }
          catch (e) { out.push(e.name + ': ' + e.message); }
        }
        const x = new w.XMLHttpRequest();
        for (const f of [() => x.send(), () => x.open('GET'), () => x.open('B AD', '/ok'), () => w.XMLHttpRequest.prototype.open.call({}, 'GET', '/')]) {
          try { f(); out.push('ok'); } catch (e) { out.push(e.name + ': ' + e.message); }
        }
        return JSON.stringify(out);
      };
      const mine = await answers(window), reference = await answers(theirs);
      frame.remove();
      return same && mine === reference ? 'same' : [look(window), mine, reference];
      """, "\"same\"", "wrapped functions look and fail like the originals")

    rig.expect(
      """
      let unhandled = 0;
      const count = (e) => { unhandled++; e.preventDefault(); };
      addEventListener('unhandledrejection', count);
      let caught = 0;
      await fetch('\(rig.otherOrigin)/ok').catch((e) => { caught += e instanceof TypeError ? 1 : 0; });
      await new Promise(r => setTimeout(r, 100));
      const whenCaught = unhandled;
      fetch('\(rig.otherOrigin)/ok');
      await new Promise(r => setTimeout(r, 400));
      removeEventListener('unhandledrejection', count);
      return [caught, whenCaught, unhandled].join();
      """, "\"1,0,1\"", "a rejection reaches the page once, and is unhandled only if the page doesn't handle it")
    check(recorded("GET \(rig.otherOrigin)/ok → failed, no response"), "a request with no readable response is recorded")

    rig.expect(
      """
      const reader = (await fetch('/stream')).body.getReader();
      const first = new TextDecoder().decode((await reader.read()).value);
      await reader.cancel();
      return first;
      """, "\"first\"", "a response streams before it ends")

    rig.expect(
      """
      const c = new AbortController();
      const p = fetch('/slow', { signal: c.signal });
      setTimeout(() => c.abort(), 50);
      try { await p; } catch (e) { return e.name; }
      """, "\"AbortError\"", "an abort rejects as before")
    check(recorded("GET \(base)/slow → cancelled") && !page.requests.contains { $0.url.hasSuffix("/slow") && $0.isFailure },
      "an aborted request isn't a failure")

    rig.expect(
      """
      const send = (method, url, sync) => new Promise((resolve) => {
        const x = new XMLHttpRequest();
        x.onloadend = () => resolve(x.status);
        x.open(method, url, !sync);
        x.send();
      });
      const statuses = [await send('DELETE', '/missing?q=s3cret'), await send('GET', '\(rig.otherOrigin)/ok')];
      const x = new XMLHttpRequest();
      x.open('GET', '/boom', false);
      x.send();
      statuses.push(x.status);
      try { x.open('GET', '\(rig.otherOrigin)/sync', false); x.send(); } catch (e) { statuses.push(e.name); }
      return statuses.join();
      """, "\"404,0,500,NetworkError\"", "XMLHttpRequest answers as before, also synchronously")
    check(recorded("DELETE \(base)/missing → 404") && recorded("GET \(base)/boom → 500")
      && recorded("GET \(rig.otherOrigin)/sync → failed"), "XMLHttpRequest failures are recorded")
    check(!page.requests.contains { $0.line.contains("s3cret") }, "no query string or body is kept")
  }
}

extension BrowserChecks.Rig {
  /// The same server under another name: a different origin that sends no CORS headers.
  var otherOrigin: String { base.replacingOccurrences(of: "127.0.0.1", with: "localhost") }
}

/// A few fixed responses on a free loopback port.
private final class CheckServer {
  private let listener: NWListener
  private(set) var base = ""

  init?() {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    guard let listener = try? NWListener(using: parameters) else { return nil }
    self.listener = listener
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      Self.read(connection, Data())
    }
    listener.start(queue: .global())
    guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else { return nil }
    base = "http://127.0.0.1:\(port.rawValue)"
  }

  func stop() { listener.cancel() }

  private static func read(_ connection: NWConnection, _ earlier: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
      let request = earlier + (data ?? Data())
      guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
        if done || error != nil { connection.cancel() } else { read(connection, request) }
        return
      }
      answer(connection, String(decoding: request, as: UTF8.self))
    }
  }

  private static func answer(_ connection: NWConnection, _ request: String) {
    let target = request.split(separator: " ").dropFirst().first ?? "/"
    let path = target.split(separator: "?").first.map(String.init) ?? "/"
    func send(_ status: String, _ body: String, type: String = "text/plain", length: Int? = nil, close: Bool = true) {
      let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type); charset=utf-8\r\n"
        + "Content-Length: \(length ?? body.utf8.count)\r\nConnection: close\r\n\r\n"
      connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in
        if close { connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() }) }
      })
    }
    switch path {
    case "/ok": send("200 OK", "ok")
    case "/boom": send("500 Internal Server Error", "boom")
    case "/stream": send("200 OK", "first", length: 1_000, close: false)  // the rest never comes
    case "/slow": break
    case "/long": send("200 OK", long, type: "text/html")
    case "/form": send("200 OK", form, type: "text/html")
    case "/target": send("200 OK", targetPage, type: "text/html")
    case "/shell": send("200 OK", shell, type: "text/html")
    case "/": send("200 OK", page, type: "text/html")
    default: send("404 Not Found", "missing")
    }
  }

  private static let long = """
    <!doctype html><html><head><title>Long</title><style>body { margin: 0; } </style></head><body>
    <div style="height: 700px">Top</div>
    <div role="region" aria-label="List" style="height: 100px; overflow: auto"><p id="row" style="height: 900px; margin: 0">Row</p></div>
    <div style="height: 2000px">Middle</div><button id="end">End</button></body></html>
    """

  private static let form = """
    <!doctype html><html><head><title>Form</title><style>body { margin: 0; font: 14px sans-serif; }
    form { position: relative; height: 300px; background: white; }
    form > * { position: absolute; left: 10px; width: 300px; height: 24px; box-sizing: border-box; border: 0; }
    #save { width: 120px; height: 30px; top: 260px; } #bio, #rich { height: 40px; } ul { margin: 0; padding: 0; } li { height: 20px; }
    </style><script>
    let events = [], listeners = 0;
    const add = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = function (...a) { listeners++; return add.apply(this, a); };
    for (const k of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'contextmenu']) add.call(window, k, () => events.push(k), true);
    </script></head><body><form aria-label="Sign up">
    <input type="hidden" name="csrf" value="csrfsecret">
    <input id="password" type="password" value="hunter2default" style="top: 20px">
    <input id="email" name="email" style="top: 60px" oninput="this.setAttribute('value', this.value)">
    <textarea id="bio" placeholder="biography" style="top: 100px"></textarea>
    <select style="top: 170px"><option>First</option><option selected>Pickedcity</option></select>
    <div id="rich" contenteditable style="top: 210px"></div>
    <button id="save" type="button">Save</button></form>
    <ul><li>First</li><li>Second</li></ul></body></html>
    """

  private static let targetPage = """
    <!doctype html><html><head><title>Target</title><style>body { margin: 0; }
    #target { position: absolute; left: 50px; top: 200px; width: 200px; height: 40px; border: 0; background: rgb(0, 128, 0); }
    </style></head><body><button id="target"></button><script>
    const log = []; let at = '';
    const b = document.querySelector('#target');
    b.addEventListener('mousemove', (e) => { if (!log.length) log.push('move ' + e.isTrusted); });
    b.addEventListener('click', (e) => { log.push('click'); at = Math.round(e.clientX) + ',' + Math.round(e.clientY); });
    </script></body></html>
    """

  private static let shell = """
    <!doctype html><html><head><title>Shell</title><style>html, body { margin: 0; height: 100%; overflow: hidden; }
    aside { position: fixed; width: 100px; height: 200px; overflow: auto; } main { height: 100%; margin-left: 120px; overflow: auto; }
    div { height: 3000px; }</style></head><body><aside><div>Side</div></aside><main><div>Main</div></main></body></html>
    """

  private static let page = """
    <!doctype html><html><head><title>Checks</title></head><body><h1>Checks</h1></body></html>
    """
}
