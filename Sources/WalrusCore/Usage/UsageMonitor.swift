import Foundation
import Observation

/// Merges background `/usage` probes of the claude/agy CLIs (UsageProbe), file readers
/// (codex rollouts) and the on-disk cache — the newest complete snapshot wins — then
/// overlays newer live gauges from running agents (UsageHub). Refreshes on an interval
/// (all IO off the main thread) and whenever the hub changes.
@MainActor
@Observable
public final class UsageMonitor {
  public private(set) var snapshots: [UsageSnapshot] = []

  @ObservationIgnored private var interval: Double = 60
  @ObservationIgnored private var loop: Task<Void, Never>?
  @ObservationIgnored private var fileSnaps: [String: UsageSnapshot] = [:]
  /// Latest successful `/usage` probe per agent (claude, agy).
  @ObservationIgnored private var probeSnaps: [String: UsageSnapshot] = [:]
  @ObservationIgnored private var probing: Set<String> = []
  @ObservationIgnored private var lastProbe: [String: Date] = [:]
  /// Agents whose CLI `/usage` screen we probe. Empty disables probing.
  @ObservationIgnored public var probeAgents: [String] =
    ProcessInfo.processInfo.environment["WALRUS_NO_USAGE_PROBE"] == nil ? UsageProbe.agents : []
  /// Probes run at most this often per agent (or the refresh interval if longer).
  nonisolated static let minProbeInterval: TimeInterval = 300
  public var probeInterval: TimeInterval { max(interval, Self.minProbeInterval) }
  @ObservationIgnored private var cached: [String: UsageSnapshot] = [:]
  /// When each cached snapshot was taken, as loaded at launch. Stands in for a probe
  /// time so relaunching doesn't re-probe at once; unlike `cached[a].updated` it isn't
  /// bumped by live events, which would otherwise keep deferring probes.
  @ObservationIgnored private var cachedAtLaunch: [String: Date] = [:]
  @ObservationIgnored private let writes = DispatchQueue(label: "walrus.usage-cache", qos: .utility)
  @ObservationIgnored private let cacheDir: URL
  @ObservationIgnored private let hub: UsageHub
  /// The on-disk cache is read off the main thread; until then nothing is written back.
  @ObservationIgnored private var cacheLoaded = false

  /// Cheap: no disk IO here. The cache loads in a background task.
  public init(hub: UsageHub? = nil, cacheDir: URL = UsageCache.dir) {
    self.hub = hub ?? UsageHub.shared
    self.cacheDir = cacheDir
    Task { [weak self] in
      let snaps = await Task.detached(priority: .utility) { UsageCache.loadAll(dir: cacheDir) }.value
      guard let self else { return }
      for s in snaps where self.cached[s.agent] == nil {
        self.cached[s.agent] = s
        self.cachedAtLaunch[s.agent] = s.updated
      }
      self.cacheLoaded = true
      self.recompute()
      if self.loop != nil { self.maybeProbe() }
    }
  }

  public func start(interval: Double) {
    self.interval = max(5, interval)
    guard loop == nil else { return }
    observeHub()
    loop = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.readFiles()
        self.maybeProbe()
        let secs = self.interval
        try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
      }
    }
  }

  public func stop() {
    loop?.cancel()
    loop = nil
  }

  /// Trigger an immediate refresh of file readers and a probe of every agent.
  public func refreshNow() {
    Task { [weak self] in
      guard let self else { return }
      await self.readFiles()
      self.maybeProbe(force: true)
    }
  }

  private func readFiles() async {
    let (c, x) = await Task.detached(priority: .utility) { (UsageReaders.codex(), UsageReaders.claude()) }.value
    fileSnaps = [:]
    if let c { fileSnaps[c.agent] = c }
    if let x { fileSnaps[x.agent] = x }
    recompute()
  }

  /// Whether `agent` is due for a probe at `now` (pure decision; see `maybeProbe`).
  nonisolated static func probeDue(
    lastProbe: Date?, cachedUpdated: Date?, inFlight: Bool, interval: TimeInterval, now: Date
  ) -> Bool {
    if inFlight { return false }
    // Live events don't defer a probe: each carries one window (often without a
    // percentage), so only the probe sees every window the plan has.
    // The cache counts as a probe so relaunching the app doesn't re-probe immediately.
    if let last = [lastProbe, cachedUpdated].compactMap({ $0 }).max(),
      now.timeIntervalSince(last) < interval
    {
      return false
    }
    return true
  }

  /// Start background `/usage` probes for agents that are due. Never runs two probes
  /// for the same agent at once; a failed probe also waits a full interval.
  private func maybeProbe(force: Bool = false) {
    guard cacheLoaded || force else { return }
    let now = Date()
    for agent in probeAgents {
      if force {
        guard !probing.contains(agent) else { continue }
      } else {
        guard
          Self.probeDue(
            lastProbe: lastProbe[agent], cachedUpdated: cachedAtLaunch[agent],
            inFlight: probing.contains(agent), interval: probeInterval, now: now)
        else { continue }
      }
      probing.insert(agent)
      lastProbe[agent] = now
      Task { [weak self] in
        let result = await Task.detached(priority: .utility) { UsageProbe.run(agent: agent) }.value
        guard let self else { return }
        self.probing.remove(agent)
        if case .success(let snap) = result {
          self.probeSnaps[agent] = snap
          self.recompute()
        }
      }
    }
  }

  /// Re-arms itself: any change to `hub.live` triggers a recompute.
  private func observeHub() {
    withObservationTracking {
      _ = hub.live
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self, self.loop != nil else { return }
        self.recompute()
        self.observeHub()
      }
    }
  }

  private func recompute() {
    let now = Date()
    let agents = Set(cached.keys).union(fileSnaps.keys).union(probeSnaps.keys).union(hub.live.keys)
    var out: [UsageSnapshot] = []
    for a in agents {
      // Cache first so a fresh read with the same timestamp replaces it.
      let complete = [cached[a], fileSnaps[a], probeSnaps[a]].compactMap { $0 }
      let live = hub.liveGauges(a)
      // Un-rolled merge is what we persist; the rolled one is what we show.
      guard var raw = UsageMerge.merge(complete: complete, live: live),
        var shown = UsageMerge.merge(complete: complete, live: live, now: now)
      else { continue }
      raw.agent = a
      shown.agent = a
      out.append(shown)
      if cacheLoaded, cached[a] != raw {
        writes.async { [raw, cacheDir] in UsageCache.save(raw, dir: cacheDir) }
        cached[a] = raw
      }
    }
    let order = ["claude": 0, "codex": 1, "agy": 2]
    let sorted = out.sorted { (order[$0.agent] ?? 9, $0.agent) < (order[$1.agent] ?? 9, $1.agent) }
    if snapshots != sorted { snapshots = sorted }
  }
}
