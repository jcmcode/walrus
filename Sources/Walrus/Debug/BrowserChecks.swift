import AppKit
import Network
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

  // MARK: - Requests

  private static func checkRequests(_ rig: Rig, _ page: BrowserPage) {
    func recorded(_ line: String) -> Bool {
      Snapshots.wait(upTo: 3, step: 0.02) { page.requests.contains { $0.line.hasPrefix(line) } }
    }
    let base = rig.base

    let reply = rig.call(.evaluate("(await fetch('/boom?token=s3cret', { method: 'post', body: 's3cret' })).status"))
    check(reply.text.hasPrefix("500") && reply.text.contains("1 failed request:\n  POST \(base)/boom → 500"),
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
    case "/": send("200 OK", page, type: "text/html")
    default: send("404 Not Found", "missing")
    }
  }

  private static let page = """
    <!doctype html><html><head><title>Checks</title></head><body><h1>Checks</h1></body></html>
    """
}
