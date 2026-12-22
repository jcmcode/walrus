import Foundation
import Observation

/// Token usage for the Settings page: what the ledger holds, kept up to date with the logs.
@MainActor
@Observable
public final class TokenUsageStore {
  public struct Progress: Equatable, Sendable {
    public var done: Int
    public var total: Int
  }

  public private(set) var rows: [TokenUsageRow] = []
  /// Set during a long import.
  public private(set) var progress: Progress?
  public private(set) var isLoading = false
  /// Whether the logs have been read at all, so an empty page can say why it is empty.
  public private(set) var hasLoaded = false
  public private(set) var needZstd = 0
  public private(set) var failed = 0
  public private(set) var error: String?

  @ObservationIgnored private let url: URL?
  @ObservationIgnored private var upkeep: Task<Void, Never>?

  /// `url` nil: never reads anything (snapshots and other isolated runs).
  public init(url: URL?) { self.url = url }

  deinit { upkeep?.cancel() }

  public static var defaultURL: URL { Paths.supportDir.appendingPathComponent("token-usage.sqlite") }

  /// Collect in the background, so usage survives the agents deleting their old logs. Starts
  /// only once the user has opened the page: nobody else pays for the first import.
  public func startUpkeep(after delay: Duration = .seconds(60), every interval: Duration = .seconds(6 * 3600)) {
    guard let url, upkeep == nil else { return }
    upkeep = Task { [weak self] in
      try? await Task.sleep(for: delay)
      while !Task.isCancelled {
        if FileManager.default.fileExists(atPath: url.path) { await self?.refresh() }
        try? await Task.sleep(for: interval)
      }
    }
  }

  public func refresh() async {
    guard let url, !isLoading else { return }
    isLoading = true
    defer {
      isLoading = false
      progress = nil
    }
    do {
      let first = !hasLoaded
      let ledger = try await Self.background { try TokenLedger(url) }
      if first {
        // What is already known shows at once, while newer logs are read.
        let saved = try await Self.background { try ledger.rows() }
        if !saved.isEmpty { rows = saved }
      }
      let result = try await Self.background {
        try TokenImporter().run(ledger) { done, total in
          Task { @MainActor [weak self] in
            // Workers report out of order.
            guard let self, self.isLoading, done > self.progress?.done ?? 0 else { return }
            self.progress = Progress(done: done, total: total)
          }
        }
      }
      let fresh = try await Self.background { try ledger.rows() }
      if fresh != rows { rows = fresh }
      needZstd = result.needZstd
      failed = result.failed
      hasLoaded = true
      error = nil
    } catch {
      self.error = String(describing: error)
    }
  }

  private nonisolated static func background<R: Sendable>(_ work: @escaping @Sendable () throws -> R) async throws -> R {
    try await withCheckedThrowingContinuation { c in
      DispatchQueue.global(qos: .utility).async { c.resume(with: Result { try work() }) }
    }
  }

  /// Fixed contents for snapshots.
  package func seed(_ rows: [TokenUsageRow], progress: Progress? = nil, needZstd: Int = 0, loaded: Bool = true) {
    self.rows = rows
    self.progress = progress
    self.needZstd = needZstd
    hasLoaded = loaded
  }
}
