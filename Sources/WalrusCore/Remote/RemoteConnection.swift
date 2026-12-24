import Foundation

/// What went wrong with a device, in words for the user.
public struct RemoteError: LocalizedError, CustomStringConvertible, Hashable, Sendable {
  public enum Kind: Hashable, Sendable { case other, unknownHost, changedHost, authentication, unreachable }
  public var kind: Kind
  public var message: String

  public init(kind: Kind = .other, message: String) {
    self.kind = kind
    self.message = message
  }

  public var description: String { message }
  public var errorDescription: String? { message }

  /// Explains a finished `ssh`. 255 is ssh's own failure; anything else came from the device.
  package static func explain(status: Int32, stderr: [String], device: RemoteDevice) -> RemoteError {
    let mark = RemoteCommand.errorMark
    if let line = stderr.last(where: { $0.hasPrefix(mark) }) {
      let detail = line.contains("Couldn’t install") ? "\n" + tail(stderr.filter { !$0.hasPrefix("walrus-") }) : ""
      return RemoteError(message: String(line.dropFirst(mark.count)) + detail)
    }
    let name = device.displayName
    let text = stderr.joined(separator: "\n").lowercased()
    func has(_ parts: String...) -> Bool { parts.contains { text.contains($0) } }
    guard status == 255 else {
      return RemoteError(message: "The agent on \(name) stopped (status \(status)).\n" + tail(stderr))
    }
    let login = (device.port.map { "-p \($0) " } ?? "") + device.destination
    if has("remote host identification has changed", "host key for", "offending ") && has("has changed") {
      let host = device.destination.split(separator: "@").last.map(String.init) ?? device.destination
      let known = device.port.map { "\"[\(host)]:\($0)\"" } ?? host
      return RemoteError(kind: .changedHost, message:
        "\(name)’s host key is not the one this Mac knows. The server may have been rebuilt, or something may be intercepting the connection. If you expected this, run in Terminal: ssh-keygen -R \(known)\nThen check the device again.")
    }
    if has("host key verification failed", "authenticity of host", "host key is known") {
      return RemoteError(kind: .unknownHost, message:
        "This Mac hasn’t connected to \(name) before. Check the device in Settings › Devices to confirm its host key.")
    }
    if let key = device.identityFile, !key.isEmpty {
      if has("identity file") && has("not accessible") {
        return RemoteError(kind: .authentication, message: "The key file \(key) wasn’t found. Choose the private key on this Mac.")
      }
      if has("unprotected private key", "are too open") {
        return RemoteError(kind: .authentication, message:
          "SSH won’t use \(key) because other people on this Mac could read it. Run in Terminal: chmod 600 \(key.hasPrefix("~/") ? key : RemoteCommand.quote(key))")
      }
    }
    if has("permission denied", "too many authentication failures", "no more authentication methods") {
      return RemoteError(kind: .authentication, message: """
        \(name) didn’t accept a key from this Mac. Walrus signs in with SSH keys, not passwords. Check the user name in \(device.destination). If you sign in with a password now, run these in Terminal once:
        ssh-keygen -t ed25519
        ssh-copy-id \(login)
        If your key has a passphrase, also run: ssh-add --apple-use-keychain
        """)
    }
    if stderr.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty })
      || has("could not resolve", "timed out", "connection refused", "no route to host", "network is unreachable",
        "network is down", "connection closed", "connection reset", "broken pipe", "not responding", "closed by remote") {
      return RemoteError(kind: .unreachable, message:
        "Can’t reach \(name). Check that it is running and that its address and port are right.\n" + tail(stderr))
    }
    return RemoteError(message: "SSH to \(name) failed.\n" + tail(stderr))
  }

  private static func tail(_ lines: [String]) -> String {
    lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(5).joined(separator: "\n")
  }
}

/// What a check found on a device.
public struct RemoteCheck: Hashable, Sendable {
  public var os: String
  public var home: String
  /// `node --version`, or nil without Node.js.
  public var node: String?
  public var hasNpm: Bool
  /// Ids of the agents whose CLI is there.
  public var agents: [String]

  public init(os: String, home: String, node: String?, hasNpm: Bool, agents: [String]) {
    self.os = os
    self.home = home
    self.node = node
    self.hasNpm = hasNpm
    self.agents = agents
  }

  /// About Node.js on the device, which agents there need. Nil when it has what it takes; a
  /// missing or old one is only worth knowing, since Walrus brings its own.
  public var nodeProblem: String? {
    guard let node, let major = AdapterInstaller.parseNodeMajor(node), major >= AdapterInstaller.minimumNodeMajor else {
      return "Walrus will put its own copy of Node.js in ~/.walrus there when you start a chat."
    }
    return hasNpm ? nil : "Claude and Codex need npm there. It wasn’t found."
  }
}

public struct RemoteFolder: Hashable, Sendable {
  public var path: String
  public var isRepository: Bool
  /// Names of the folders in it, hidden ones left out.
  public var folders: [String]

  public init(path: String, isRepository: Bool, folders: [String]) {
    self.path = path
    self.isRepository = isRepository
    self.folders = folders
  }
}

/// A host key SSH hasn't seen, waiting for the user to accept it.
public struct RemoteHostKey: Hashable, Sendable {
  /// `SHA256:…`
  public var fingerprint: String
  /// SSH's own question, which names the host, address and key type.
  public var prompt: String

  public init(fingerprint: String, prompt: String) {
    self.fingerprint = fingerprint
    self.prompt = prompt
  }
}

/// One-off calls to a device. Each blocks on the network: call them off the main thread.
public enum RemoteConnection {
  /// Set in isolated runs: nothing connects, and the reason is returned instead.
  nonisolated(unsafe) private static var refusal: String?
  private static let lock = NSLock()
  public static func refuse(_ reason: String?) { lock.withLock { refusal = reason } }
  static var refused: String? { lock.withLock { refusal } }

  public static func check(_ device: RemoteDevice, agents: [AgentSpec]) -> Result<RemoteCheck, RemoteError> {
    run(RemoteCommand.probe(agents), on: device).map { fields in
      func first(_ key: String) -> String? { fields.first { $0.0 == key }.map(\.1).flatMap { $0.isEmpty ? nil : $0 } }
      return RemoteCheck(os: first("os") ?? "", home: first("home") ?? "", node: first("node"),
        hasNpm: first("npm") != nil, agents: fields.filter { $0.0 == "agent" }.map(\.1))
    }
  }

  /// `path` may start with `~`; the result's is absolute, with links resolved.
  public static func folder(_ path: String, on device: RemoteDevice) -> Result<RemoteFolder, RemoteError> {
    let path = path.trimmingCharacters(in: .newlines)
    guard path.isEmpty || path == "~" || path.hasPrefix("~/") || path.hasPrefix("/") else {
      return .failure(RemoteError(message: "Enter a full path, starting with / or ~/."))
    }
    return run(RemoteCommand.list(path), on: device).flatMap { fields in
      guard let real = fields.first(where: { $0.0 == "path" })?.1, real.hasPrefix("/") else {
        return .failure(RemoteError(message: "\(device.displayName) didn’t say where \(path) is."))
      }
      return .success(RemoteFolder(path: real, isRepository: fields.contains { $0.0 == "git" },
        folders: fields.filter { $0.0 == "dir" }.map(\.1).sorted { $0.localizedStandardCompare($1) == .orderedAscending }))
    }
  }

  private static func run(_ script: String, on device: RemoteDevice) -> Result<[(String, String)], RemoteError> {
    if let refused { return .failure(RemoteError(message: refused)) }
    if let problem = device.problem { return .failure(RemoteError(message: problem)) }
    let r = Shell.capture(RemoteCommand.executable(), RemoteCommand.arguments(device, script: script),
      env: Shell.environment, cwd: nil, timeout: 40)
    // Not `split`: to Swift "\r\n" is one character, and no line break.
    let fields = r.stdout.components(separatedBy: "\n").compactMap { line -> (String, String)? in
      guard line.hasPrefix("walrus:"), let eq = line.firstIndex(of: "=") else { return nil }
      return (String(line[line.index(line.startIndex, offsetBy: 7)..<eq]), String(line[line.index(after: eq)...]))
    }
    // The last line proves the script ran to its end, whatever a logout file then returned.
    if fields.contains(where: { $0.0 == "done" }) { return .success(fields) }
    if r.status == 124 {
      return .failure(RemoteError(kind: .unreachable, message: "\(device.displayName) took too long to answer."))
    }
    if r.ok {
      return .failure(RemoteError(message:
        "\(device.displayName) signed in but didn’t run Walrus’s command. Its shell startup files may start another program."))
    }
    return .failure(.explain(status: r.status, stderr: r.stderr.components(separatedBy: "\n"), device: device))
  }

  // MARK: - Host keys

  /// The key a new host presents, for the user to compare. Nil when SSH has no question to
  /// ask: the host is known already, or can't be reached. SSH itself asks, through its
  /// askpass hook, so jump hosts and aliases work as they do in a terminal. The answer here
  /// is always no.
  public static func unknownHostKey(of device: RemoteDevice) -> RemoteHostKey? {
    guard let question = ask(device, accepting: nil).question, let range = question.range(
      of: #"SHA256:[A-Za-z0-9+/=]+"#, options: .regularExpression) else { return nil }
    return RemoteHostKey(fingerprint: String(question[range]), prompt: question)
  }

  /// Let SSH remember `key`, which the user accepted. It says yes only to a question with that
  /// fingerprint, so a host that shows another one this time is refused.
  /// Returns why it wasn't remembered, if SSH says.
  @discardableResult
  public static func trust(_ key: RemoteHostKey, of device: RemoteDevice) -> RemoteError? {
    guard key.fingerprint.range(of: #"^SHA256:[A-Za-z0-9+/]{43}=?$"#, options: .regularExpression) != nil else {
      return RemoteError(kind: .unknownHost, message: "That isn’t a host key fingerprint.")
    }
    let said = ask(device, accepting: key.fingerprint).stderr
    guard let line = said.first(where: { $0.lowercased().contains("failed to add the host") }) else { return nil }
    return RemoteError(kind: .unknownHost, message: "SSH couldn’t save the host key. " + line)
  }

  private static func ask(_ device: RemoteDevice, accepting fingerprint: String?) -> (question: String?, stderr: [String]) {
    guard refused == nil, device.problem == nil else { return (nil, []) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-askpass-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = dir.appendingPathComponent("askpass"), log = dir.appendingPathComponent("question")
    // Anything but a host-key question (a passphrase, a password) gets no answer.
    let body = """
      #!/bin/sh
      case "$1" in *"key fingerprint is"*SHA256:*"continue connecting"*) ;; *) exit 1 ;; esac
      printf '%s' "$1" > "$WALRUS_ASKPASS_LOG"
      if [ -n "$WALRUS_ASKPASS_KEY" ]; then
        case "$1" in *[!A-Za-z0-9+/=]"$WALRUS_ASKPASS_KEY"[!A-Za-z0-9+/=]*) echo yes; exit 0 ;; esac
      fi
      echo no
      """
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try Data(body.utf8).write(to: script)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    } catch { return (nil, []) }
    var env = Shell.environment
    env["SSH_ASKPASS"] = script.path
    env["SSH_ASKPASS_REQUIRE"] = "force"
    env["WALRUS_ASKPASS_LOG"] = log.path
    env["WALRUS_ASKPASS_KEY"] = fingerprint ?? ""
    let args = RemoteCommand.arguments(device,
      options: ["StrictHostKeyChecking=ask", "NumberOfPasswordPrompts=0", "FingerprintHash=sha256",
        "KbdInteractiveAuthentication=no", "PasswordAuthentication=no"], command: "true")
    let r = Shell.capture(RemoteCommand.executable(), args, env: env, cwd: nil, timeout: 40)
    return ((try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) }, r.stderr.components(separatedBy: "\n"))
  }
}
