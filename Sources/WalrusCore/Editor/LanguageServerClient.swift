import Foundation

/// One running language server and the files open in it.
///
/// Files are sent as they are on screen, saved or not, whole and after a short pause in
/// typing. A question first sends whatever is waiting, so its answer is about the text the
/// user sees. Everything is best effort: a server that fails leaves a plain editor.
@MainActor
package final class LanguageServerClient {
  package enum State: Equatable, Sendable {
    case starting, ready
    /// Couldn't start, or exited. It isn't restarted by itself.
    case failed(String)
    case stopped
  }

  package let root: URL
  package private(set) var state = State.starting {
    didSet { if state != oldValue { onState?(state) } }
  }
  package var onState: ((State) -> Void)?
  /// A file's current problems, replacing the last ones. The path is `key(_:)`'s.
  package var onDiagnostics: ((String, [LSPDiagnostic]) -> Void)?

  private struct Open {
    let url: URL
    let language: String
    var text: String
    var version: Int
    /// The version the server has, 0 for none.
    var sent = 0
  }

  private let connection: RPCConnection
  private var files: [String: Open] = [:]
  private var pending: Set<String> = []
  private var flushTask: Task<Void, Never>?
  private var capabilities = JSON.null
  /// Never repeats, even for a file closed and opened again: a late report about the earlier
  /// text must not pass for one about the new.
  private var lastVersion = 0
  /// Resolving a path asks the disk; this is wanted on every key.
  private var keys: [URL: String] = [:]

  private func key(_ url: URL) -> String {
    if let known = keys[url] { return known }
    let key = Self.key(url)
    keys[url] = key
    return key
  }

  package init(command: [String], root: URL, cwd: String, environment: [String: String] = Shell.environment) {
    // Named the way files are, or a project reached through a link would seem not to hold them.
    self.root = URL(fileURLWithPath: Self.key(root), isDirectory: true)
    // A relative PATH entry would find programs in the repository.
    var environment = environment
    environment["PATH"] = environment["PATH"]?.split(separator: ":").filter { $0.hasPrefix("/") }.joined(separator: ":")
    connection = RPCConnection(
      executable: command.first ?? "", arguments: Array(command.dropFirst()), environment: environment, cwd: cwd,
      framing: .headers)
  }

  deinit { connection.terminate() }

  /// One name for a file however it was reached, since servers answer with resolved paths.
  package nonisolated static func key(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

  package func start() {
    connection.onNotification = { [weak self] method, params in
      MainActor.assumeIsolated { self?.received(method, params) }
    }
    connection.onRequest = { [weak self] id, method, params in
      MainActor.assumeIsolated { self?.asked(id, method, params) }
    }
    connection.onExit = { [weak self] status, stderr in
      MainActor.assumeIsolated {
        guard let self, self.state != .stopped else { return }
        self.fail(stderr.last { !$0.isEmpty } ?? "It exited with status \(status).")
      }
    }
    do { try connection.start() } catch { return fail(error.localizedDescription) }
    Task { [weak self] in
      guard let connection = self?.connection, let params = self?.initializeParams else { return }
      do {
        let result = try await connection.request("initialize", params)
        guard let self, self.state == .starting else { return }
        self.capabilities = result["capabilities"] ?? .null
        connection.notify("initialized", [:])
        self.state = .ready
        self.pending = Set(self.files.keys)
        self.flush()
      } catch { self?.fail(String(describing: error)) }
    }
  }

  private var initializeParams: JSON {
    [
      // The server quits by itself if this process disappears.
      "processId": .int(Int(ProcessInfo.processInfo.processIdentifier)),
      "clientInfo": ["name": "Walrus"],
      "rootUri": .string(root.absoluteString),
      "workspaceFolders": [["uri": .string(root.absoluteString), "name": .string(root.lastPathComponent)]],
      "capabilities": [
        "general": ["positionEncodings": ["utf-16"]],
        "workspace": ["configuration": true, "workspaceFolders": true],
        "textDocument": [
          "synchronization": ["didSave": true],
          "publishDiagnostics": ["relatedInformation": false],
          "completion": ["completionItem": ["snippetSupport": false]],
          "hover": ["contentFormat": ["markdown", "plaintext"]],
          "definition": ["linkSupport": true],
          "formatting": [:],
        ],
      ],
    ]
  }

  private func fail(_ why: String) {
    // The first reason is the real one: ending the process reports an exit of its own.
    guard state == .starting || state == .ready else { return }
    state = .failed(String(why.prefix(300)))
    connection.terminate()
    flushTask?.cancel()
  }

  /// Ask it to finish, so that it ends its own helpers, then make sure. The task is done once
  /// the process is gone. `now`: the app is quitting, so wait (briefly) right here.
  @discardableResult
  package func stop(now: Bool = false) -> Task<Void, Never> {
    let asks = state == .ready && !now
    if asks {
      connection.send(connection.prepare("shutdown", .null)) { _ in }
      connection.notify("exit", .null)
    }
    state = .stopped
    flushTask?.cancel()
    let connection = self.connection
    if now {
      connection.terminateNow(grace: 0.3)
      return Task {}
    }
    return Task.detached(priority: .utility) {
      if asks {
        for _ in 0..<30 where connection.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
      }
      // Blocks while it waits, which the pool that runs tasks must not.
      await withCheckedContinuation { done in
        DispatchQueue.global(qos: .utility).async {
          connection.terminateNow(grace: 1.5)
          done.resume()
        }
      }
    }
  }

  // MARK: Files

  package func open(_ url: URL, language: String, text: String) {
    let key = key(url)
    if let known = files[key] {
      // Back on a tab that is already open there: nothing to say unless the text is new.
      let same = known.text.utf8.count == text.utf8.count && known.text.utf8.elementsEqual(text.utf8)
      return same ? () : change(url, text: text)
    }
    lastVersion += 1
    files[key] = Open(url: URL(fileURLWithPath: key), language: language, text: text, version: lastVersion)
    pending.insert(key)
    flush()
  }

  package func change(_ url: URL, text: String) {
    let key = key(url)
    guard files[key] != nil else { return }
    lastVersion += 1
    files[key]?.text = text
    files[key]?.version = lastVersion
    pending.insert(key)
    flushTask?.cancel()
    flushTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(200))
      if !Task.isCancelled { self?.flush() }
    }
  }

  package func saved(_ url: URL) {
    let key = key(url)
    guard state == .ready, let file = files[key] else { return }
    flush()
    connection.notify("textDocument/didSave", ["textDocument": ["uri": .string(file.url.absoluteString)]])
  }

  package func close(_ url: URL) {
    let key = key(url)
    keys = keys.filter { $0.value != key }
    guard let file = files.removeValue(forKey: key) else { return }
    pending.remove(key)
    if state == .ready, file.sent > 0 {
      connection.notify("textDocument/didClose", ["textDocument": ["uri": .string(file.url.absoluteString)]])
    }
  }

  package var openFiles: Int { files.count }

  private func flush() {
    flushTask?.cancel()
    guard state == .ready else { return }
    for key in pending {
      guard var file = files[key], file.sent < file.version else { continue }
      let uri = JSON.string(file.url.absoluteString)
      if file.sent == 0 {
        connection.notify("textDocument/didOpen", ["textDocument": [
          "uri": uri, "languageId": .string(file.language), "version": .int(file.version), "text": .string(file.text),
        ]])
      } else {
        // The whole text: allowed whatever the server asked for, and nothing to get wrong.
        connection.notify("textDocument/didChange", [
          "textDocument": ["uri": uri, "version": .int(file.version)], "contentChanges": [["text": .string(file.text)]],
        ])
      }
      file.sent = file.version
      files[key] = file
    }
    pending.removeAll()
  }

  // MARK: Questions

  package func can(_ provider: String) -> Bool {
    guard let value = capabilities[provider] else { return false }
    return value.bool ?? !value.isNull
  }

  /// Characters after which the server wants to be asked for completions ("." and so on).
  package var completionTriggers: Set<String> {
    Set((capabilities["completionProvider"]?["triggerCharacters"]?.array ?? []).compactMap(\.string))
  }

  private func ask(_ method: String, _ url: URL, _ extra: [String: JSON]) async -> JSON? {
    guard state == .ready, let file = files[key(url)] else { return nil }
    flush()
    var params = extra
    params["textDocument"] = ["uri": .string(file.url.absoluteString)]
    return try? await connection.request("textDocument/" + method, .object(params))
  }

  package func completions(_ url: URL, at p: LSPPosition) async -> (items: [LSPCompletion], incomplete: Bool)? {
    guard can("completionProvider") else { return nil }
    guard let reply = await ask("completion", url, ["position": p.json]) else { return nil }
    // Thousands of items in a large project.
    return await Task.detached(priority: .userInitiated) {
      let parsed = LSPCompletion.parse(reply)
      return (LSPCompletion.ordered(parsed.items), parsed.incomplete)
    }.value
  }

  package func definition(_ url: URL, at p: LSPPosition) async -> LSPLocation? {
    guard can("definitionProvider") else { return nil }
    return await ask("definition", url, ["position": p.json]).flatMap { LSPLocation.parse($0).first }
  }

  package func hover(_ url: URL, at p: LSPPosition) async -> String? {
    guard can("hoverProvider") else { return nil }
    return await ask("hover", url, ["position": p.json]).flatMap(LSPHover.parse)
  }

  /// Nil when the server can't format; no edits when there is nothing to change.
  package func format(_ url: URL, tabSize: Int, spaces: Bool) async -> [LSPTextEdit]? {
    guard can("documentFormattingProvider") else { return nil }
    let options: JSON = ["tabSize": .int(tabSize), "insertSpaces": .bool(spaces)]
    guard let reply = await ask("formatting", url, ["options": options]) else { return nil }
    let raw = reply.array ?? []
    let edits = raw.compactMap(LSPTextEdit.init)
    return edits.count == raw.count ? edits : nil
  }

  // MARK: From the server

  private func received(_ method: String, _ params: JSON) {
    guard method == "textDocument/publishDiagnostics", let uri = params["uri"]?.string, let url = URL(string: uri) else { return }
    // Servers report on every file of a project, so this doesn't ask the disk. They answer
    // with the resolved names they were given, or spell out macOS's /private.
    var key = url.path
    if files[key] == nil, key.hasPrefix("/private/") { key = String(key.dropFirst("/private".count)) }
    // About another text than the server was last given: the next report follows shortly.
    guard let file = files[key], file.sent > 0, (params["version"]?.int ?? file.sent) == file.sent else { return }
    onDiagnostics?(key, (params["diagnostics"]?.array ?? []).compactMap(LSPDiagnostic.init))
  }

  /// Servers wait for answers to these. Nothing is ever changed on a server's request.
  private func asked(_ id: RPCID, _ method: String, _ params: JSON) {
    switch method {
    case "workspace/configuration":
      connection.respond(id, result: .array((params["items"]?.array ?? []).map { _ in .null }))
    case "workspace/applyEdit":
      connection.respond(id, result: ["applied": false])
    case "workspace/workspaceFolders":
      connection.respond(id, result: [["uri": .string(root.absoluteString), "name": .string(root.lastPathComponent)]])
    case "client/registerCapability", "client/unregisterCapability", "window/workDoneProgress/create",
      "window/showMessageRequest", "workspace/diagnostic/refresh", "workspace/semanticTokens/refresh",
      "workspace/inlayHint/refresh", "workspace/codeLens/refresh":
      connection.respond(id, result: .null)
    default:
      connection.respond(id, error: RPCError(code: RPCError.methodNotFound, message: "Method not found"))
    }
  }
}
