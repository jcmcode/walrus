import Foundation

/// Keeps one agent on a device connected (`walrus-mcp --device-link`).
///
/// It stands where the agent's process would: `RPCConnection` writes ACP lines to its stdin
/// and reads the agent's from its stdout, and never sees that `ssh` came and went. Every line
/// is numbered both ways, so after a closed laptop or a lost network the link dials again
/// and `RemoteRelay` and it each resend only what the other didn't get.
///
/// It is a process of its own rather than part of `RPCConnection` so that local agents keep
/// exactly the code path they have.
public enum RemoteLink {
  struct Plan: Codable {
    var executable: String
    var arguments: [String]
    var device: String
    var agent: String
    /// Set for the errand of ending an agent the link couldn't reach when it was told to: the
    /// client to do it as.
    var ending: String? = nil
    /// While this file exists the user has devices turned off, and no errand may connect.
    var offSwitch: String
  }

  static let argument = "--device-link"
  static let variable = "WALRUS_DEVICE_LINK"
  /// Lines on stderr, read by `ACPAgent`.
  static let offlineMark = "walrus-status: offline"
  static let onlineMark = "walrus-status: online"
  static let withdrawnMark = "walrus-status: withdrawn "
  /// Written to stdin before it closes to end the agent there too. A bare close, or the link
  /// being killed, only disconnects.
  package static let end = #"{"walrus":"end"}"#
  /// The same, but if the device can't be reached now, leave it: its relay ends the agent in
  /// time. For when the user has turned devices off, after which nothing may connect.
  static let endOrLeave = #"{"walrus":"end","later":false}"#
  /// Exit status when the agent was to be ended and the device didn't confirm that it was.
  static let unconfirmed: Int32 = 75

  /// Turning devices off stops errands too: they are processes of their own, and may outlive
  /// Walrus. `anchor` is any thread's folder; the switch lies beside them all.
  static func offSwitch(beside anchor: String) -> String {
    (anchor as NSString).deletingLastPathComponent + "/off"
  }
  public static func setAllowed(_ allowed: Bool, in supportDir: URL) {
    let file = offSwitch(beside: RemoteAnchor.path(for: UUID(), in: supportDir))
    let folder = (file as NSString).deletingLastPathComponent
    // Nothing was ever on a device: nothing to stop, and no folder to make for saying so.
    guard FileManager.default.fileExists(atPath: folder) else { return }
    if allowed { try? FileManager.default.removeItem(atPath: file) }
    else { FileManager.default.createFile(atPath: file, contents: nil) }
  }

  /// The program to run as the link: this one when it knows how (the session host, tests).
  @MainActor static func helper() -> String? {
    if let main = Bundle.main.executableURL, ["walrus-mcp", "walrus-tests"].contains(main.lastPathComponent) {
      return main.path
    }
    return SubagentCoordinator.resolveHelperExecutable()
  }

  static func environment(_ plan: Plan) throws -> [String: String] {
    var env = Shell.environment
    env[variable] = String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)
    return env
  }

  /// Runs the link until the agent, or whoever started us, is done. Never returns.
  public static func run() -> Never {
    signal(SIGPIPE, SIG_IGN)
    guard let raw = ProcessInfo.processInfo.environment[variable],
      let plan = try? JSONDecoder().decode(Plan.self, from: Data(raw.utf8))
    else { exit(64) }
    unsetenv(variable)  // ssh and its helpers have no use for it
    Runner(plan).run()
  }

  private final class Runner {
    let plan: Plan
    /// Everything below is used on this queue only.
    let queue = DispatchQueue(label: "walrus.link")
    let client: String
    let deadline: Date?
    var unacked: [(Int, Data)] = []
    var sent = 0, seen = 0, ackedSeen = 0
    var ssh: Process?
    var input: FileHandle?
    /// Writes to `ssh` block while the network is stuck, and nothing else may wait for them.
    var writer = DispatchQueue(label: "walrus.link.ssh")
    let output = DispatchQueue(label: "walrus.link.out")
    var attached = false, everAttached = false
    var ending = false, finished = false, later = true
    var failures = 0
    /// Set once the relay said that nothing of the agent is left.
    var ended: Int32?
    /// Highest line ever handed to an `ssh`: the device may have it, whatever became of that `ssh`.
    var written = 0
    var stderrTail: [String] = []
    var signals: [DispatchSourceSignal] = []
    var clock: DispatchSourceTimer?
    var slept = Runner.sleepTime()

    init(_ plan: Plan) {
      self.plan = plan
      client = plan.ending ?? UUID().uuidString
      deadline = plan.ending.map { _ in Date().addingTimeInterval(15 * 60) }
      everAttached = plan.ending != nil
    }

    /// How long this Mac has slept since it started, whatever its clock is set to.
    static func sleepTime() -> UInt64 {
      clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &- clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    func send(_ data: Data) {
      guard let input else { return }
      writer.async { input.quietly(data) }
    }

    func run() -> Never {
      for s in [SIGTERM, SIGINT, SIGHUP] {
        signal(s, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: s, queue: queue)
        // An `end` written just before this may still be in the pipe.
        source.setEventHandler { [self] in queue.asyncAfter(deadline: .now() + 0.15) { if !self.ending { self.finish(0) } } }
        source.resume()
        signals.append(source)
      }
      queue.async { self.dial() }
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + 2, repeating: 2)
      timer.setEventHandler { [self] in tick() }
      timer.resume()
      clock = timer
      if plan.ending == nil { readInput() }
      dispatchMain()
    }

    /// The timer stops while the Mac sleeps. A connection from before is dead more often than
    /// not and `ssh` would take a minute to notice, so start over at once.
    func tick() {
      if let deadline, Date() > deadline || FileManager.default.fileExists(atPath: plan.offSwitch) { finish(0) }
      let now = Self.sleepTime()
      defer { slept = now }
      if now &- slept > 10_000_000_000, now > slept, ssh?.isRunning == true {
        failures = 0
        ssh?.terminate()
      } else if seen > ackedSeen, attached {
        ackedSeen = seen
        send(Data("{\"walrus\":\"ack\",\"seen\":\(seen)}\n".utf8))
      }
    }

    func readInput() {
      let thread = Thread { [self] in
        var buffer = LineBuffer()
        while true {
          let data = FileHandle.standardInput.availableData
          if data.isEmpty { break }
          for line in buffer.feed(data) { queue.async { self.fromWalrus(line) } }
        }
        // Closed without `end`: Walrus quit or crashed. The agent goes on.
        queue.async { if !self.ending { self.finish(0) } }
      }
      thread.stackSize = 1 << 20
      thread.start()
    }

    func fromWalrus(_ line: Data) {
      if line == Data(RemoteLink.end.utf8) || line == Data(RemoteLink.endOrLeave.utf8) {
        ending = true
        later = line == Data(RemoteLink.end.utf8)
        guard attached else { return everAttached ? unended() : finish(0) }
        send(Data((RemoteLink.end + "\n").utf8))
        // The relay hangs up once nothing of the agent is left (`closed`).
        queue.asyncAfter(deadline: .now() + 1.7) { self.unended() }
        return
      }
      if line.starts(with: Data(#"{"walrus":"withdraw""#.utf8)) {
        // A prompt the user stopped before there was a connection to send it on.
        guard let item = (try? JSONDecoder().decode(JSON.self, from: line))?["item"]?.string,
          let i = unacked.firstIndex(where: { $0.0 > written && Self.item(of: $0.1) == item })
        else { return }
        unacked.remove(at: i)
        RemoteLink.say(RemoteLink.withdrawnMark + item)
        return
      }
      sent += 1
      unacked.append((sent, line))
      if attached { write(sent, line) }
    }

    static func item(of line: Data) -> String? {
      (try? JSONDecoder().decode(JSON.self, from: line))?["params"]?["_meta"]?["walrus"]?["item"]?.string
    }

    /// The agent has to be ended, but there is no connection now and Walrus won't wait. A
    /// process of its own keeps trying for a while; past that the relay's own timer does it.
    func unended() {
      if later, !finished { endLater() }
      finish(RemoteLink.unconfirmed)
    }

    func endLater() {
      var errand = plan
      errand.ending = client
      let p = Process()
      p.executableURL = Bundle.main.executableURL
      p.arguments = [RemoteLink.argument]
      p.environment = try? RemoteLink.environment(errand)
      for keyPath in [\Process.standardInput, \.standardOutput, \.standardError] { p[keyPath: keyPath] = FileHandle.nullDevice }
      try? p.run()
    }

    func write(_ number: Int, _ line: Data) {
      written = max(written, number)
      send(Data("\(number) ".utf8) + line + Data("\n".utf8))
    }

    func dial() {
      guard !finished, !ending else { return finish(0) }
      if plan.ending != nil, FileManager.default.fileExists(atPath: plan.offSwitch) { return finish(0) }
      writer = DispatchQueue(label: "walrus.link.ssh")
      let p = Process()
      p.executableURL = URL(fileURLWithPath: plan.executable)
      p.arguments = plan.arguments
      let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
      p.standardInput = stdin
      p.standardOutput = stdout
      p.standardError = stderr
      stderrTail = []
      var lines = LineBuffer(), errors = LineBuffer()
      let drained = DispatchGroup()
      drained.enter()
      drained.enter()
      stdout.fileHandleForReading.readabilityHandler = { [self] h in
        let data = h.availableData
        if data.isEmpty { h.readabilityHandler = nil; drained.leave(); return }
        queue.sync { for line in lines.feed(data) { self.fromDevice(line, of: p) } }
      }
      stderr.fileHandleForReading.readabilityHandler = { [self] h in
        let data = h.availableData
        if data.isEmpty { h.readabilityHandler = nil; drained.leave(); return }
        queue.sync { for line in errors.feed(data) { self.note(String(decoding: line, as: UTF8.self)) } }
      }
      p.terminationHandler = { [self] p in
        DispatchQueue.global().async {
          _ = drained.wait(timeout: .now() + 1)
          self.queue.async {
            if let rest = errors.flush() { self.note(String(decoding: rest, as: UTF8.self)) }
            self.closed(p)
          }
        }
      }
      do { try p.run() } catch {
        RemoteLink.say("walrus-error: Couldn’t start ssh: \(error.localizedDescription)")
        return finish(90)
      }
      ssh = p
      input = stdin.fileHandleForWriting
      send(Data("{\"walrus\":\"hello\",\"client\":\"\(client)\",\"seen\":\(seen),\"first\":\(!everAttached),\"agent\":\(JSON.string(plan.agent).compact)}\n".utf8))
      // A dial that hangs somewhere ssh's own timeout doesn't cover (a proxy command).
      if everAttached {
        queue.asyncAfter(deadline: .now() + 45) { [self] in if ssh === p, !attached { p.terminate() } }
      }
    }

    /// Passed on until the first connection is up, when it explains a failure. After that it
    /// only says why the link is down.
    func note(_ line: String) {
      stderrTail = Array((stderrTail + [line]).suffix(20))
      if !everAttached { RemoteLink.say(line) }
    }

    func fromDevice(_ line: Data, of p: Process) {
      guard p === ssh, !finished else { return }
      if line.first == UInt8(ascii: "{") {
        guard let m = try? JSONDecoder().decode(JSON.self, from: line), let kind = m["walrus"]?.string else { return }
        switch kind {
        case "attached" where plan.ending != nil:
          attached = true
          send(Data((RemoteLink.end + "\n").utf8))
          // It says when it is done and hangs up. Otherwise this was one more failed try.
          queue.asyncAfter(deadline: .now() + 5) { if self.ssh === p { p.terminate() } }
        case "attached":
          forget(through: m["got"]?.int ?? 0)
          if everAttached { RemoteLink.say(RemoteLink.onlineMark) }
          attached = true
          everAttached = true
          failures = 0
          for (n, line) in unacked { write(n, line) }
        case "ack": forget(through: m["got"]?.int ?? 0)
        case "gone":
          RemoteLink.say("walrus-error: The agent on \(plan.device) stopped while you were away. The server may have restarted.")
          finish(90)
        case "ended": ended = ended ?? 0
        case "overflow":
          RemoteLink.say("walrus-error: More happened on \(plan.device) while you were away than was kept for this window.")
          finish(90)
        case "taken":
          RemoteLink.say("walrus-error: This chat was opened from another Walrus, which is connected to its agent now.")
          finish(90)
        default: break
        }
        return
      }
      guard let space = line.firstIndex(of: UInt8(ascii: " ")),
        let number = Int(String(decoding: line[line.startIndex..<space], as: UTF8.self)), number > seen
      else { return }
      seen = number
      let message = line[line.index(after: space)...]
      if message.starts(with: Data(#"{"walrus":"exit""#.utf8)), let m = try? JSONDecoder().decode(JSON.self, from: Data(message)) {
        for l in m["stderr"]?.array ?? [] { RemoteLink.say(l.string ?? "") }
        // The relay has nothing left to keep.
        ending = true
        let status = Int32(clamping: m["code"]?.int ?? 1)
        ended = status
        send(Data((RemoteLink.end + "\n").utf8))
        queue.asyncAfter(deadline: .now() + 0.4) { self.finish(status) }
        return
      }
      output.async { FileHandle.standardOutput.quietly(message + Data("\n".utf8)) }
    }

    func forget(through number: Int) { unacked.removeAll { $0.0 <= number } }

    func closed(_ p: Process) {
      guard p === ssh, !finished else { return }
      let wasAttached = attached
      attached = false
      input = nil
      if plan.ending != nil, ended != nil { return finish(0) }
      if ending {
        return ended.map(finish) ?? unended()  // a hang-up alone proves nothing
      }
      // Never connected: this is the launch failing, and ssh has said why.
      guard everAttached else { return finish(p.terminationStatus == 0 ? 255 : p.terminationStatus) }
      if wasAttached { RemoteLink.say(RemoteLink.offlineMark) }
      failures += 1
      queue.asyncAfter(deadline: .now() + min(15, pow(2, Double(min(failures, 5))) / 2)) { self.dial() }
    }

    func finish(_ status: Int32) {
      guard !finished else { return }
      finished = true
      if let ssh, ssh.isRunning { ssh.terminate() }
      // What the agent said last, unless Walrus has stopped reading.
      let flushed = DispatchSemaphore(value: 0)
      output.async { flushed.signal() }
      _ = flushed.wait(timeout: .now() + 0.5)
      exit(status)
    }
  }

  private static func say(_ line: String) { FileHandle.standardError.quietly(Data((line + "\n").utf8)) }
}

private extension FileHandle {
  /// The other end can close at any time; the reader that notices deals with it.
  func quietly(_ data: Data) { try? write(contentsOf: data) }
}
