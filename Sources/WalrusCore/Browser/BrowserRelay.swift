import Foundation

/// A browser request waiting for the GUI, as `host/browserNext` hands it over.
public struct BrowserEnvelope: Codable, Equatable, Sendable {
  public let id: UUID
  public let request: BrowserRequest

  public init(id: UUID = UUID(), request: BrowserRequest) {
    self.id = id
    self.request = request
  }
}

/// Pages live in the GUI, but the bundled host serves the bridge and can't call back. The GUI
/// long-polls host/browserNext and posts host/browserReply. The coordinator authenticates tokens and
/// rejects Ramble planners before forwarding.
@MainActor
public final class BrowserRelay: BrowserDriver {
  private var queue: [BrowserEnvelope] = []
  private var waiting: [UUID: CheckedContinuation<BrowserReply, Never>] = [:]
  /// Cancel completed calls' timers to avoid sleeping tasks for up to a minute.
  private var timers: [UUID: Task<Void, Never>] = [:]
  private var poller: (id: UUID, continuation: CheckedContinuation<BrowserEnvelope?, Never>)?
  private var lastPoll: Date?
  /// Bumped by `detach`, so a poll that was waiting when the GUI went away can't mark it attached again.
  private var generation = 0
  /// A GUI between two polls still counts as attached for this long.
  public var attachGrace: TimeInterval = 5
  /// Overrides each command's own reply timeout (tests).
  public var replyTimeoutOverride: TimeInterval?

  /// Older windows silently drop undecodable requests. Check advertised support before forwarding.
  public var supportsPageTools = true

  public init() {}

  /// Whether a GUI is polling (or polled moments ago).
  public var isAttached: Bool {
    poller != nil || lastPoll.map { Date().timeIntervalSince($0) < attachGrace } == true
  }

  public func perform(_ request: BrowserRequest) async -> BrowserReply {
    guard isAttached else {
      return .error("No Walrus window is open to show the browser. Ask the user to open Walrus, then try again.")
    }
    guard supportsPageTools || !request.command.isPageTool else {
      return .error("The open Walrus window is from before this browser tool. Ask the user to restart Walrus, or use another browser tool.")
    }
    let timeout = replyTimeoutOverride ?? request.command.replyTimeout
    var request = request
    // The GUI drops the call if it only gets to it after the agent was told it timed out.
    request.deadline = Date().addingTimeInterval(max(0, timeout - 2))
    let envelope = BrowserEnvelope(request: request)
    return await withCheckedContinuation { continuation in
      waiting[envelope.id] = continuation
      if let poller {
        self.poller = nil
        poller.continuation.resume(returning: envelope)
      } else {
        queue.append(envelope)
      }
      timers[envelope.id] = Task { [weak self] in
        try? await Task.sleep(for: .seconds(timeout))
        guard !Task.isCancelled else { return }
        self?.finish(envelope.id, .error("The Walrus window didn't answer within \(Int(timeout))s."))
      }
    }
  }

  /// Return nil after wait seconds. A reattached GUI's poll supersedes the previous one.
  public func next(wait: TimeInterval) async -> BrowserEnvelope? {
    lastPoll = Date()
    let started = generation
    defer { if generation == started { lastPoll = Date() } }
    if !queue.isEmpty { return queue.removeFirst() }
    let id = UUID()
    return await withCheckedContinuation { continuation in
      if let previous = poller { previous.continuation.resume(returning: nil) }
      poller = (id, continuation)
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(wait))
        guard let self, let current = self.poller, current.id == id else { return }
        self.poller = nil
        current.continuation.resume(returning: nil)
      }
    }
  }

  /// `host/browserReply`. A late reply for a request that already timed out is dropped.
  public func reply(_ id: UUID, _ reply: BrowserReply) {
    finish(id, reply)
  }

  /// Fail everything in flight, e.g. when the host shuts down.
  public func detach(_ message: String = "The Walrus window closed.") {
    generation += 1
    queue.removeAll()
    if let poller {
      self.poller = nil
      poller.continuation.resume(returning: nil)
    }
    lastPoll = nil
    for id in Array(waiting.keys) { finish(id, .error(message)) }
  }

  private func finish(_ id: UUID, _ reply: BrowserReply) {
    timers.removeValue(forKey: id)?.cancel()
    guard let continuation = waiting.removeValue(forKey: id) else { return }
    queue.removeAll { $0.id == id }
    continuation.resume(returning: reply)
  }
}
