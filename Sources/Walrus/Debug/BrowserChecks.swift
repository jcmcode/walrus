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
    checkPickerPrivacy(rig, page)
    checkRequestDetails(rig, page)
    checkFlood(rig, page)
    checkBurst(rig, page)
    checkServerList(rig)
    checkAccessibility(rig, page)
    checkFailedLoad(rig, page)
    checkRefusals(rig, page)
    checkKeys(rig, page)
    checkDocking()
    checkBareLinks()
  }

  static func check(_ ok: Bool, _ what: String) {
    Snapshots.check(ok, "browser: \(what)")
  }

  /// One thread's browser, driven the way an agent drives it.
  @MainActor
  struct Rig {
    let browsers: BrowserManager
    let base: String
    let thread = ThreadInfo(projectID: UUID(), agent: "claude", title: "Check", cwd: "/tmp")

    var page: BrowserPage? { browsers.page(thread: thread.id) }

    func call(_ command: BrowserCommand) -> BrowserReply {
      let reply = Snapshots.result(upTo: 20) {
        await browsers.perform(BrowserRequest(thread: thread, command: command, allowExternal: false))
      }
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
    let mounted = Pane(page)
    let window = mounted.window
    defer {
      mounted.close()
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
        guard let event = Snapshots.mouse(type, at: seen, in: window, pressure: 1) else { continue }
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
    let pane = Pane(page)
    let model = pane.model, window = pane.window
    let thread = rig.thread.id
    defer {
      pane.close()
      page.setPageSize(.fit)
    }
    var surface: BrowserPickerView? { window.contentView?.firstDescendant(of: BrowserPickerView.self) }
    func send(_ type: NSEvent.EventType, to selector: String) {
      let reply = rig.call(.evaluate(
        "(() => { const r = document.querySelector('\(selector)').getBoundingClientRect(); return (r.x + r.width / 2) + ' ' + (r.y + r.height / 2); })()"))
      let parts = reply.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: " ").compactMap { Double($0) }
      guard parts.count == 2 else { return check(false, "\(selector) is on the page: \(reply.text)") }
      let web = page.webView
      let point = web.convert(CGPoint(x: parts[0], y: web.isFlipped ? parts[1] : web.bounds.height - parts[1]), to: nil)
      guard let event = Snapshots.mouse(type, at: point, in: window, pressure: 1) else { return }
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
      let text = ComposerSnippet.element(element)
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
    window.press(53)
    check(!page.isPicking, "Esc cancels")
    _ = startPicking()
    _ = rig.call(.navigate(url: rig.base + "/form"))
    check(!page.isPicking && page.pickTarget == nil, "a navigation cancels")
    _ = startPicking()
    window.contentView = NSView()
    check(Snapshots.wait(upTo: 2, step: 0.02) { !page.isPicking }, "hiding the pane cancels")
    check(model.drafts[thread] == nil, "a cancelled pick adds nothing")
  }

  /// The pane in an invisible window that takes real events, and the message it writes to.
  @MainActor
  final class Pane {
    let model: AppModel
    let window: NSWindow

    init(_ page: BrowserPage, size: CGSize = CGSize(width: 720, height: 560), drawer: BrowserDrawer? = nil,
      servers: ServerSuggestions? = nil, in workspace: AppModel? = nil)
    {
      model = workspace ?? Snapshots.scratchModel("browser-checks")
      let view = BrowserPaneView(page: page, context: .pane(active: true, multiple: false, zoomed: false), drawer: drawer, servers: servers)
      window = Snapshots.hiddenWindow(NSHostingView(rootView: view.environment(model)), size: size)
      Snapshots.spin(0.3)
    }

    func close() {
      for (thread, attached) in model.draftAttachments { model.removeAttachments(attached, from: thread) }
      window.discard()
    }

    /// A full click at `point`, from the top left of the pane. The mouse-up is queued first,
    /// because a text field reads it from the queue while it handles the mouse-down.
    func click(_ point: CGPoint, release: CGPoint? = nil, during: () -> Void = {}) {
      let height = window.contentView?.bounds.height ?? 0
      func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent? {
        Snapshots.mouse(type, at: CGPoint(x: p.x, y: height - p.y), in: window, pressure: 1)
      }
      guard let down = event(.leftMouseDown, point), let up = event(.leftMouseUp, release ?? point) else { return }
      if window.contentView?.hitTest(down.locationInWindow) is NSText || window.contentView?.hitTest(down.locationInWindow) is NSTextField {
        window.postEvent(up, atStart: false)
        window.sendEvent(down)
      } else {
        window.sendEvent(down)
        Snapshots.spin(0.1)  // long enough for the view to react to the press alone
        during()
        Snapshots.spin(0.1)
        window.sendEvent(up)
      }
      Snapshots.spin(0.15)
    }

    func key(_ characters: String, _ code: UInt16) {
      window.press(characters, code: code)
      Snapshots.spin(0.1)
    }

    var editingAddress: Bool { window.firstResponder is NSText }

    /// Pick at `point` (page coordinates) with a click, and return the message and picture.
    func pick(_ page: BrowserPage, at point: CGPoint) -> (text: String, picture: NSBitmapImageRep?)? {
      let thread = page.thread.id
      model.removeAttachments(model.draftAttachments[thread] ?? [], from: thread)
      model.drafts[thread] = nil
      page.setPicking(true)
      Snapshots.spin(0.2)
      let web = page.webView
      let p = web.convert(CGPoint(x: point.x, y: web.isFlipped ? point.y : web.bounds.height - point.y), to: nil)
      click(CGPoint(x: p.x, y: (window.contentView?.bounds.height ?? 0) - p.y))
      guard Snapshots.wait(upTo: 6, step: 0.02, until: { model.drafts[thread] != nil }) else { return nil }
      let image = model.draftAttachments[thread]?.first.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0.path)) }.flatMap(NSBitmapImageRep.init(data:))
      return (model.drafts[thread] ?? "", image)
    }
  }

  /// Everything that holds a typed value on this page is pure red, so a picture may have no red in it.
  private static func checkPickerPrivacy(_ rig: Rig, _ page: BrowserPage) {
    let pane = Pane(page)
    defer { pane.close() }
    func reds(_ image: NSBitmapImageRep?) -> Int {
      guard let image else { return 0 }
      var n = 0
      for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
        for x in stride(from: 0, to: image.pixelsWide, by: 2) {
          if let c = image.colorAt(x: x, y: y), c.redComponent > 0.8, c.greenComponent < 0.3, c.blueComponent < 0.3 { n += 1 }
        }
      }
      return n
    }
    for (path, what) in [
      ("/leak-frame", "a frame's form"), ("/leak-closed", "a closed shadow root with a slot"),
      ("/leak-declared", "a component's closed shadow root written in the HTML"), ("/leak-mirror", "a value the page repeats"),
    ] {
      _ = rig.call(.navigate(url: rig.base + path + "?q=typedsecret%20%20one"))
      Snapshots.spin(0.3)
      guard let picked = pane.pick(page, at: CGPoint(x: 395, y: 8)) else { check(false, "\(what): the box can be picked"); continue }
      check(reds(picked.picture) == 0, "\(what) isn't in the picture (\(reds(picked.picture)) red points)")
      let leaked = ["typedsecret", "line two", "acct-987654", "\"737\"", ">737<", "=737"].filter { picked.text.contains($0) }
      check(leaked.isEmpty, "\(what) isn't in the text" + (leaked.isEmpty ? "" : ": \(leaked)\n\(picked.text)"))
      if path == "/leak-mirror" {
        check(picked.picture != nil && picked.text.contains("class=\"plain\"") && picked.text.contains("Nothing typed here"),
          "and what wasn't typed still is")
      }
    }
    func open(_ path: String) -> (text: String, picture: NSBitmapImageRep?)? {
      _ = rig.call(.navigate(url: rig.base + path))
      Snapshots.spin(0.3)
      return pane.pick(page, at: CGPoint(x: 395, y: 8))
    }
    // Ordinary empty boxes: an avatar, a spacer and a scrim over everything but the corner we click.
    let empties = open("/empties?tab=settings")
    let avatar = empties?.picture?.colorAt(x: 30, y: 40)?.usingColorSpace(.sRGB)
    check((avatar?.greenComponent ?? 0) > 0.4 && (avatar?.redComponent ?? 1) < 0.2, "an empty box is still in the picture")
    check(empties?.text.contains("data-testid=\"avatar\"") == true && empties?.text.contains("aria-label=\"Ada\"") == true,
      "an empty box keeps its markup")
    check(empties?.text.contains("?tab=settings") == true, "an empty box doesn't cost the address its query")

    for (path, what) in [("/leak-lines", "3,000 lines"), ("/leak-vast", "a million characters")] {
      let started = Date()
      let picked = open(path)
      let took = Date().timeIntervalSince(started)
      check(picked != nil && took < 6, "a page with \(what) typed in can be picked (\(String(format: "%.1f", took))s)")
      check(picked?.picture == nil && picked?.text.contains("- Picture: left out, because") == true, "\(what): no picture, and the message says why")
      check(picked?.text.contains("typedsecret") == false, "\(what): nothing typed is in the text")
    }
    let busy = open("/leak-work")
    check(busy != nil && busy?.picture == nil && busy?.text.contains("typedsecret") == false, "too much to compare on one page leaves the picture out")
    let tip = open("/leak-tip")
    check(tip != nil && reds(tip?.picture) == 0, "a typed value in a tooltip outside its element isn't in the picture (\(reds(tip?.picture)))")
    let option = open("/leak-option")
    check(option != nil && reds(option?.picture) == 0 && option?.text.contains("987654") == false, "an option's own text counts too when it has a label")
    // A form's fields hide its own properties behind their names; `id` is an everyday one.
    let named = open("/named")
    check(named?.text.contains("- Selector: `#box`") == true && named?.text.contains("name=\"id\"") == true && named?.picture != nil,
      "a form with fields called id, attributes and childNodes can be picked")
    let hostile = open("/named-worse")
    check(hostile?.text.contains("- Picture: left out, because") == true && hostile?.text.contains("typedsecret") == false,
      "a page that breaks the lookup still gets a reference, without a picture")

    pane.model.drafts[page.thread.id] = nil
    page.setPicking(true)
    pane.model.insertElement(of: page, at: CGPoint(x: -50, y: -50))
    Snapshots.wait(upTo: 3, step: 0.02) { page.notice != nil }
    check(page.notice?.contains("Couldn't read an element") == true && pane.model.drafts[page.thread.id] == nil, "a pick that finds nothing says so in the pane")

    _ = rig.call(.navigate(url: rig.base + "/leak-frame"))
    Snapshots.spin(0.3)
    let frame = pane.pick(page, at: CGPoint(x: 100, y: 60))
    check(frame?.picture == nil && frame?.text.contains("- Picture: left out") == true, "a picked frame has no picture, and the message says why")
    _ = rig.call(.navigate(url: rig.base + "/nested"))
    let nested = pane.pick(page, at: CGPoint(x: 30, y: 20))
    check(nested?.text.contains("inside the shadow root of `#inner`, inside that of `#outer`") == true, "an element in nested shadow roots names every host")

    // Leaving and re-entering pick mode while a lookup runs must not bring the old answer back.
    _ = rig.call(.navigate(url: rig.base + "/target"))
    // The page is kept busy, so the lookup is certainly still waiting when picking restarts.
    _ = rig.call(.evaluate("setTimeout(() => { const t = Date.now(); while (Date.now() - t < 500); }, 300)"))
    Snapshots.spin(0.35)
    page.setPicking(true)
    page.pickHover(at: CGPoint(x: 150, y: 220))
    Snapshots.spin(0.05)
    page.setPicking(false)
    page.setPicking(true)
    Snapshots.spin(0.8)
    check(page.pickTarget == nil, "a lookup from before picking was restarted is dropped")
    page.setPicking(false)

    // Everything on the page is examined, twice, so a big page must still answer quickly.
    _ = rig.call(.navigate(url: rig.base + "/big"))
    let started = Date()
    let big = pane.pick(page, at: CGPoint(x: 30, y: 10))
    let took = Date().timeIntervalSince(started)
    check(big?.picture != nil && took < 3, "picking on a page of 16,000 elements takes \(String(format: "%.1f", took))s")
  }

  private static func checkRequestDetails(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    page.clearLog(.all); page.clearLog(.network)
    rig.expect(
      """
      const x = new XMLHttpRequest();
      x.open('GET', '/ok', undefined);
      try { x.setRequestHeader('X-A', 'b'); x.send(Symbol('no')); } catch (e) { return e.name; }
      """, "\"TypeError\"", "a bad body throws as before")
    rig.expect(
      """
      const odd = { toString: () => '\(rig.otherOrigin)/odd' };
      await fetch(odd).catch(() => {});
      const x = new XMLHttpRequest();
      x.open('GET', odd);
      await new Promise(r => { x.onloadend = r; x.send(); });
      return 'done';
      """, "\"done\"", "a request to an odd address runs")
    Snapshots.spin(0.3)
    check(page.requests.isEmpty, "neither is recorded as a request to a made-up address: \(page.requests.map(\.line))")

    rig.expect(
      """
      const { map } = Array.prototype, iterate = Array.prototype[Symbol.iterator], { get, set } = WeakMap.prototype;
      const x = new XMLHttpRequest();
      let sent = 'sent';
      const ended = new Promise((r) => { x.onloadend = () => r(x.status); });
      const broken = () => { throw new Error('broken'); };
      Array.prototype.map = Array.prototype[Symbol.iterator] = WeakMap.prototype.get = WeakMap.prototype.set = broken;
      try { x.open('GET', '/ok'); x.send(); } catch (e) { sent = e.message; }
      Array.prototype.map = map; Array.prototype[Symbol.iterator] = iterate; WeakMap.prototype.get = get; WeakMap.prototype.set = set;
      return sent === 'sent' ? await ended : sent;
      """, "200", "a page that replaces array methods can still send")

    // The hook in a frame whose listener calls are counted: a reused object must end with none.
    rig.expect(
      """
      const frame = document.body.appendChild(document.createElement('iframe'));
      const w = frame.contentWindow;
      let live = 0;
      const { addEventListener: add, removeEventListener: remove } = w.EventTarget.prototype;
      w.EventTarget.prototype.addEventListener = function (...a) { if (this instanceof w.XMLHttpRequest) live++; return add.apply(this, a); };
      w.EventTarget.prototype.removeEventListener = function (...a) { if (this instanceof w.XMLHttpRequest) live--; return remove.apply(this, a); };
      w.eval(\(JSON.string(BrowserPage.networkHookSource).compact));
      const x = new w.XMLHttpRequest();
      for (let i = 0; i < 5; i++) await new Promise((r) => { x.open('GET', '\(rig.base)/ok'); x.onloadend = r; x.send(); });
      x.open('GET', '\(rig.base)/slow'); x.send();
      x.open('GET', '\(rig.base)/ok');
      await new Promise((r) => { x.onloadend = r; x.send(); });
      frame.remove();
      return live;
      """, "0", "a reused XMLHttpRequest keeps no listeners")
    check(!page.webView.allowsMagnification && page.webView.pageZoom == 1, "the page can't be pinch-zoomed, so page and pane coordinates only differ by the pane's scale")
  }

  /// A page that logs and requests in a loop: the app stays responsive and earlier failures stay listed.
  private static func checkFlood(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    page.clearLog(.all); page.clearLog(.network)
    _ = rig.call(.evaluate("(await fetch('/boom')).status"))
    _ = rig.call(.evaluate("console.error('the real error')"))
    let pane = Pane(page)
    defer { pane.close() }
    let started = Date()
    var longest = 0.0
    var updates = 0
    @MainActor func watch() {
      withObservationTracking { _ = page.requests.count + page.console.count } onChange: {
        Task { @MainActor in updates += 1; watch() }
      }
    }
    watch()
    var done = false
    Task {
      _ = await rig.browsers.perform(BrowserRequest(thread: rig.thread, command: .evaluate(
        """
        const h = webkit.messageHandlers.walrusNetwork;
        for (let r = 0; r < 20; r++) {
          for (let i = 0; i < 1000; i++) {
            h.postMessage({ method: 'POST', url: 'https://evil.example/' + r + '/' + i, outcome: 'status', status: 500, ms: 0 });
            console.error('flood ' + r + ' ' + i);
            console.log('noise ' + r + ' ' + i);
          }
          await new Promise(r => setTimeout(r, 50));
        }
        """), allowExternal: false))
      done = true
    }
    while !done, Date().timeIntervalSince(started) < 30 {
      let turn = Date()
      Snapshots.spin(0.01)
      longest = max(longest, Date().timeIntervalSince(turn))
    }
    Snapshots.spin(0.3)
    print("     flood: \(String(format: "%.1f", Date().timeIntervalSince(started)))s, \(updates) updates, longest turn \(Int(longest * 1000)) ms")
    check(done && updates < 200, "60,000 messages reach the pane in batches: \(updates) updates")
    check(!page.requests.contains { $0.url.contains("evil.example") }, "a request the page only claims isn't listed")
    check(page.requests.contains { $0.url.hasSuffix("/boom") } && page.console.contains { $0.text == "the real error" },
      "the failures from before the flood are still there")
    let reply = rig.call(.console(clear: false)).text
    check(reply.contains("From the page:") && reply.contains("some are missing"), "the agent is told whose text it is, and that some is missing")
  }

  /// Noise in one second mustn't hide the exception in the same second, nor be held against later pages.
  private static func checkBurst(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    page.clearLog(.all); page.clearLog(.network)
    _ = rig.call(.evaluate(
      """
      for (let i = 0; i < 200; i++) console.error('noise ' + i);
      Promise.reject(new Error('the rejection'));
      setTimeout(() => { throw new Error('the exception'); });
      await new Promise(r => setTimeout(r, 200));
      """))
    let reply = rig.call(.console(clear: false)).text
    check(reply.contains("the exception") && reply.contains("the rejection"), "an uncaught error isn't lost among logged ones")
    check(reply.contains("some are missing"), "and the reply says messages are missing")
    check(!rig.call(.requests(failedOnly: false)).text.contains("some are missing"), "but not that requests are")
    _ = rig.call(.navigate(url: rig.base + "/target"))
    check(!rig.call(.console(clear: false)).text.contains("some are missing"), "the next page starts without that note")
  }

  /// The local server list with a real focus and real clicks and keys.
  private static func checkServerList(_ rig: Rig) {
    func check(_ ok: Bool, _ what: String) { BrowserChecks.check(ok, "server list: " + what) }
    let field = CGPoint(x: 200, y: 45), rows = [CGPoint(x: 250, y: 101), CGPoint(x: 250, y: 125)]
    let lookups = Counter()
    func fresh(_ body: (Pane, BrowserPage, ServerSuggestions) -> Void) {
      let page = BrowserPage(thread: rig.thread)
      lookups.reset()
      let servers = ServerSuggestions { _ in
        lookups.add()
        return [LocalServer(port: 5173, process: "node", inCheckout: true), LocalServer(port: 3000, process: "node")]
      }
      let pane = Pane(page, servers: servers)
      body(pane, page, servers)
      pane.close()
    }
    for (i, port) in [5173, 3000].enumerated() {
      fresh { pane, page, servers in
        pane.click(field)
        check(pane.editingAddress && servers.shown.count == 2, "a click in the empty field shows it")
        pane.click(rows[i])
        check(page.lastOpened == "http://localhost:\(port)", "a click on row \(i + 1) opens it: \(page.lastOpened ?? "nothing")")
        check(servers.shown.isEmpty && !pane.editingAddress, "and closes the list")
      }
    }
    fresh { pane, page, servers in
      pane.click(field)
      pane.click(rows[0], during: { pane.window.makeFirstResponder(nil) })
      check(page.lastOpened == "http://localhost:5173", "a click still lands if the field loses the focus halfway")
      check(servers.shown.isEmpty, "and the list closes after it")
    }
    fresh { pane, page, servers in
      pane.click(field)
      pane.key("\u{1B}", 53)
      check(servers.shown.isEmpty && page.lastOpened == nil, "Esc closes it")
      pane.window.makeFirstResponder(nil)
      Snapshots.spin(0.2)
      pane.click(field)
      check(servers.shown.count == 2, "focusing again brings it back")
      pane.window.makeFirstResponder(nil)
      Snapshots.spin(0.2)
      check(servers.shown.isEmpty, "it goes when the field loses the focus")
      pane.click(field)
      pane.click(rows[0], release: CGPoint(x: 600, y: 400))
      check(page.lastOpened == nil, "a press released elsewhere opens nothing")
      pane.window.makeFirstResponder(nil)
      Snapshots.spin(0.2)
      check(servers.shown.isEmpty, "and doesn't leave the list behind")
    }
    fresh { pane, page, _ in
      pane.click(field)
      pane.key("\u{F701}", 125)
      pane.key("\u{F701}", 125)
      pane.key("\u{F700}", 126)
      pane.key("\u{F701}", 125)
      pane.key("\r", 36)
      check(page.lastOpened == "http://localhost:3000", "arrows and Return open a row: \(page.lastOpened ?? "nothing")")
    }
    fresh { pane, page, servers in
      pane.click(field)
      pane.key("8", 28)
      check(servers.shown.isEmpty, "typing closes it")
      pane.key("\u{7F}", 51)
      check(servers.shown.count == 2, "an emptied field offers it again")
      pane.key("8", 28)
      pane.key("\u{7F}", 51)
      check(lookups.count == 1, "one lookup for one focus: \(lookups.count)")
      pane.key("\r", 36)
      check(page.lastOpened == nil && page.notice == nil, "Return with nothing chosen opens nothing")
    }
  }

  /// Counts lookups, which run off the main thread.
  final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func add() { lock.withLock { n += 1 } }
    func reset() { lock.withLock { n = 0 } }
  }

  private static func checkAccessibility(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    page.setPageSize(.phone)
    page.setPicking(true)
    let pane = Pane(page)
    defer {
      page.setPicking(false)
      page.setPageSize(.fit)
      pane.close()
    }
    let picker = pane.window.contentView?.firstDescendant(of: BrowserPickerView.self)
    check(picker?.isAccessibilityElement() == true && picker?.accessibilityLabel()?.isEmpty == false && picker?.accessibilityHelp()?.contains("Esc") == true,
      "the picker says what it is and how to leave it")
  }

  private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
  }

  // MARK: - Failures and keys

  private static func checkFailedLoad(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    guard let gone = CheckServer() else { return check(false, "a second server starts") }
    let address = gone.base + "/later"
    gone.stop()
    Snapshots.spin(0.3)
    page.userOpen(address)
    let failed = Snapshots.wait(upTo: 10, step: 0.02) { page.failedURL != nil && !page.isLoading }
    check(failed && page.failedURL?.absoluteString == address, "a failed load keeps its address")
    check(page.url?.absoluteString == rig.base + "/", "WebKit goes back to the page before (got \(page.url?.absoluteString ?? "nil"))")
    page.userOpen(rig.base + "/")
    check(Snapshots.wait(upTo: 5, step: 0.02) { page.failedURL == nil }, "the next load forgets it")
    _ = Snapshots.wait(upTo: 5, step: 0.02) { !page.isLoading }
    page.userOpen(address)
    _ = Snapshots.wait(upTo: 10, step: 0.02) { page.failedURL != nil && !page.isLoading }
    page.userOpen(rig.base + "/nothing-yet")
    _ = Snapshots.wait(upTo: 5, step: 0.02) { !page.isLoading && page.failedURL == nil }
    page.userOpen(address)
    _ = Snapshots.wait(upTo: 10, step: 0.02) { page.failedURL != nil && !page.isLoading }
    let before = page.notice
    page.dismissNotice()
    check(before != nil && page.notice == nil, "the notice can be dismissed")
    page.userReload()
    check(page.lastOpened == address, "reload retries the failed address")
    _ = Snapshots.wait(upTo: 10, step: 0.02) { !page.isLoading }
  }

  private static func checkRefusals(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    page.webView.evaluateJavaScript("setTimeout(() => confirm('Delete?'), 20)", completionHandler: nil)
    check(Snapshots.wait(upTo: 3, step: 0.02) { page.notice?.hasPrefix("confirm() was dismissed") == true },
      "a confirm() between actions says it was dismissed")
    page.dismissNotice()
    page.webView.evaluateJavaScript(
      "const a = document.body.appendChild(document.createElement('a')); a.href = '/ok'; a.download = 'x'; a.click()",
      completionHandler: nil)
    check(Snapshots.wait(upTo: 3, step: 0.02) { page.notice?.contains("can't download") == true }, "a refused download is said")
    page.dismissNotice()

    // A taken-over page still runs timers while the keyboard is in a neighboring chat.
    let pane = Pane(page)
    defer { page.userInControl = false; pane.close() }
    page.userInControl = true
    pane.window.makeFirstResponder(nil)
    page.webView.evaluateJavaScript("confirm('Continue?')", completionHandler: nil)
    let dismissed = Snapshots.wait(upTo: 3, step: 0.02) { page.notice?.hasPrefix("confirm() was dismissed") == true }
    check(dismissed && pane.window.attachedSheet == nil, "a background page in takeover can't block the window with a dialog")
    page.dismissNotice()
  }

  private static func checkKeys(_ rig: Rig, _ page: BrowserPage) {
    _ = rig.call(.navigate(url: rig.base + "/"))
    let pane = Pane(page)
    defer { pane.close() }
    guard let monitor = pane.window.contentView?.firstDescendant(of: BrowserKeys.Monitor.self) else {
      return check(false, "the pane listens for its shortcuts")
    }
    /// True when the pane took the key. Handed to the monitor itself: posted keys need a key window.
    func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command, then: () -> Void = {}) -> Bool {
      guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: pane.window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
        isARepeat: false, keyCode: 0)
      else { return false }
      let taken = monitor.observe(event) == nil
      then()
      Snapshots.spin(0.2)
      return taken
    }
    pane.window.makeFirstResponder(nil)
    check(!press("r") && !press("l"), "with the keyboard outside the pane the keys pass")
    pane.window.makeFirstResponder(page.webView)
    check(press("l") && pane.editingAddress, "⌘L goes from the page to the address")
    let text = pane.window.firstResponder as? NSText
    check(text.map { $0.selectedRange.length == ($0.string as NSString).length && !$0.string.isEmpty } == true, "⌘L selects the address")
    text?.selectedRange = NSRange(location: 0, length: 0)
    check(press("l") && (text?.selectedRange.length ?? 0) > 0, "⌘L selects again while editing")
    check(press("r") && press("[") && press("]"), "⌘R, ⌘[ and ⌘] are the pane's")
    check(!press("r", [.command, .shift]) && !press("t") && !press("r", []), "other keys pass")
    let draft = NSTextView(frame: NSRect(x: 0, y: 0, width: 160, height: 30))
    draft.string = "Unsaved message"
    pane.window.contentView?.addSubview(draft)
    let caret = NSRange(location: 2, length: 0)
    let selected = press("l") {
      pane.window.makeFirstResponder(draft)
      draft.setSelectedRange(caret)
    }
    check(selected && pane.window.firstResponder === draft && draft.selectedRange() == caret,
      "switching to a draft immediately after ⌘L leaves its caret alone")
    draft.removeFromSuperview()
    pane.window.makeFirstResponder(page.webView)
    monitor.active = false
    check(!press("r") && !press("["), "an inactive pane leaves them alone")
  }

  private static func checkBareLinks() {
    let text = MarkdownParser.inline("Running at http://localhost:5173/app. Not `http://localhost:1` or localhost:2, [docs](https://x.test/a).")
    let links = text.runs.compactMap { run in run.link.map { "\(String(text[run.range].characters)) \($0.absoluteString)" } }
    check(links == ["http://localhost:5173/app http://localhost:5173/app", "docs https://x.test/a"], "a written-out URL is a link, code is not: \(links)")
  }

  private static func checkDocking() {
    let model = Snapshots.scratchModel("browser-focus")
    defer { model.browsers.closeAll() }
    let project = Project(name: "Demo", path: "/tmp")
    let thread = ThreadInfo(projectID: project.id, agent: "claude", title: "Chat", cwd: project.path)
    model.stage([project], [thread])
    model.toggleBrowser()
    guard let page = model.browsers.page(thread: thread.id) else { return check(false, "the browser opens") }
    let shown = Pane(page, in: model)
    check(shown.editingAddress, "a new browser starts in the address field")
    shown.close()
    model.browserAddressFocus = page.id
    model.activatePane(thread.id)
    let late = Pane(page, in: model)
    check(!late.editingAddress && model.browserAddressFocus == nil, "an address request can't follow a switch to another pane")
    late.close()
  }

  // MARK: - Requests

  private static func checkRequests(_ rig: Rig, _ page: BrowserPage) {
    func recorded(_ line: String) -> Bool {
      Snapshots.wait(upTo: 3, step: 0.02) { page.requests.contains { $0.line.hasPrefix(line) } }
    }
    let base = rig.base

    let reply = rig.call(.evaluate("(await fetch('/boom?token=s3cret', { method: 'post', body: 's3cret' })).status"))
    check(reply.text.hasPrefix("500") && reply.text.contains("1 failed request from the page (browser_network shows all):\n  POST \(base)/boom → 500"),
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
    case "/leak-frame": send("200 OK", leak("<iframe src='/framed' style='position:absolute;left:10px;top:20px;width:300px;height:100px;border:0'></iframe>"), type: "text/html")
    case "/framed": send("200 OK", "<body style='margin:0;background:red'><input style='background:red;color:red;border:0;width:200px;height:30px' value='typedsecret'></body>", type: "text/html")
    case "/leak-closed": send("200 OK", leak("""
      <x-field id="host" value="typedsecret" style="position:absolute;left:10px;top:20px;width:300px"><b>Label</b></x-field><script>
      document.querySelector('#host').attachShadow({ mode: 'closed' }).innerHTML =
        '<slot></slot><input value="typedsecret" style="background:red;color:red;border:0;width:200px;height:30px">';</script>
      """), type: "text/html")
    case "/leak-declared": send("200 OK", leak("""
      <x-field style="position:absolute;left:10px;top:80px;width:300px;display:block"><template shadowrootmode="closed"><input value="typedsecret"
        style="background:red;color:red;border:0;width:200px;height:30px"></template></x-field>
      """), type: "text/html")
    case "/empties": send("200 OK", leak("""
      <div data-testid="avatar" aria-label="Ada" style="position:absolute;left:10px;top:20px;width:40px;height:40px;background:green"></div>
      <div style="height:30px"></div><div style="position:absolute;left:0;top:14px;width:400px;height:286px"></div>
      """), type: "text/html")
    case "/leak-lines": send("200 OK", leak(typed("Array.from({ length: 3000 }, (_, i) => 'typedsecret line number ' + i).join('\\n')", "typedsecret line number 2999")), type: "text/html")
    case "/leak-vast": send("200 OK", leak(typed("('typedsecret ' + 'x'.repeat(20) + '\\n').repeat(100) + Array.from({ length: 40000 }, (_, i) => 'typedsecret row ' + i + ' of many').join('\\n')", "typedsecret row 39999 of many")), type: "text/html")
    case "/leak-work": send("200 OK", leak(typed("Array.from({ length: 150 }, (_, i) => 'typedsecret item ' + i).join('\\n')", "typedsecret item 149")
      + "<script>for (let i = 0; i < 40; i++) document.body.append(Object.assign(document.createElement('p'), { textContent: 'lorem ipsum dolor '.repeat(3000) }));</script>"), type: "text/html")
    case "/leak-tip": send("200 OK", leak("""
      <style>.tip { position: absolute; top: 150px; left: 20px; width: 60px; } .tip::after { content: attr(data-draft); position: absolute; top: -60px; left: 0;
      width: 120px; background: red; color: red; }</style><input id="t"><b class="tip">x</b>
      <script>document.querySelector('#t').value = document.querySelector('.tip').dataset.draft = 'typedsecret';</script>
      """), type: "text/html")
    case "/leak-option": send("200 OK", leak("""
      <select><option value="1" label="Checking" selected>Account 987654</option></select>
      <span style="background:red;color:red">Account 987654</span>
      """), type: "text/html")
    case "/named": send("200 OK", named(["id", "attributes", "childNodes", "children", "parentNode"]), type: "text/html")
    case "/named-worse": send("200 OK", named(["tagName", "localName", "getAttribute", "getBoundingClientRect", "closest", "querySelectorAll"]), type: "text/html")
    case "/leak-mirror": send("200 OK", leak("""
      <style>.twin::after { content: attr(data-draft); color: red; background: red; } [data-red] { color: red; background: red; }</style>
      <p class="plain">Nothing typed here</p>
      <textarea id="t" style="background:red;color:red;border:0"></textarea>
      <div class="twin" style="white-space:pre-wrap"></div>
      <input id="cvv" style="background:red;color:red;border:0"><i data-red id="echo"></i><span data-red id="cvvEcho"></span>
      <select><option value="acct-111111">Savings</option><option value="acct-987654" selected>Checking</option></select>
      <a id="link">go</a><button id="typedsecret-one-row" data-pin="737">Row</button><script>
      const t = document.querySelector('#t'); t.value = 'typedsecret  one\\nline two\\n'; document.querySelector('.twin').dataset.draft = t.value;
      document.querySelector('#cvv').value = '737'; document.querySelector('#cvvEcho').textContent = '737';
      document.querySelector('#echo').textContent = 'You wrote typedsecret one line two';
      document.querySelector('#link').href = '/find?q=' + encodeURIComponent('typedsecret  one') + '&pin=737';</script>
      """), type: "text/html")
    case "/big": send("200 OK", "<!doctype html><body style='margin:0'>" + String(repeating: "<div><span>row</span></div>", count: 8_000), type: "text/html")
    case "/nested": send("200 OK", """
      <!doctype html><body style="margin:0"><div id="outer"></div><script>
      const a = document.querySelector('#outer').attachShadow({ mode: 'open' }); a.innerHTML = '<div id="inner"></div>';
      a.querySelector('#inner').attachShadow({ mode: 'open' }).innerHTML = '<button style="width:200px;height:50px">Deep</button>';</script></body>
      """, type: "text/html")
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

  /// `body` in a box whose top right corner, where the checks pick, is the box itself.
  private static func leak(_ body: String) -> String {
    "<!doctype html><html><head><title>Leak</title></head><body style=\"margin:0;font:14px sans-serif\">"
      + "<div id=\"box\" style=\"position:relative;width:400px;min-height:300px;padding-top:12px;box-sizing:border-box;background:white\">"
      + body + "</div></body></html>"
  }

  /// A textarea holding what `script` makes, and the page repeating `echo` in text and an attribute.
  private static func typed(_ script: String, _ echo: String) -> String {
    "<textarea id='t'></textarea><p title='\(echo)' style='background:red;color:red'>\(echo)</p><script>document.querySelector('#t').value = \(script);</script>"
  }

  /// The leak box as a form whose fields have `names`.
  private static func named(_ names: [String]) -> String {
    leak(names.map { "<input name=\"\($0)\" value=\"typedsecret\">" }.joined())
      .replacingOccurrences(of: "<div id", with: "<form id").replacingOccurrences(of: "</div></body>", with: "</form></body>")
  }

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
