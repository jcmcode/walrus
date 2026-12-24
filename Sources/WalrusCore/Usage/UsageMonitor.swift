import Foundation
import Observation

/// Merges background `/usage` probes of the claude/agy/cursor CLIs (UsageProbe), file readers
/// (codex rollouts) and the on-disk cache — the newest complete snapshot wins — then
/// overlays newer live gauges from running agents (UsageHub). Refreshes on an interval
/// (all IO off the main thread) and whenever the hub changes.
@MainActor
@Observable
public final class UsageMonitor {
  public private(set) var snapshots: [UsageSnapshot] = []

  @ObservationIgnored private var interval: Double = 60
  @ObservationIgnored private var loop: Task<Void, Never>?
  @ObservationIgnored private var nextBackgroundRead = ContinuousClock.now
  @ObservationIgnored private var fileSnaps: [String: UsageSnapshot] = [:]
  /// Latest successful `/usage` probe per agent (claude, agy).
  @ObservationIgnored private var probeSnaps: [String: UsageSnapshot] = [:]
  @ObservationIgnored private var probing: Set<String> = []
  @ObservationIgnored private var lastProbe: [String: Date] = [:]
  /// Agents whose CLI `/usage` screen we probe. Empty disables probing. Snapshot runs
  /// never probe: they `exit` mid-render, which would orphan a probe's tmux session.
  @ObservationIgnored public var probeAgents: [String] = {
    let env = ProcessInfo.processInfo.environment
    return env["WALRUS_NO_USAGE_PROBE"] == nil && env["WALRUS_SNAPSHOT"] == nil ? UsageProbe.agents : []
  }()
  /// Agents to probe and show (the app's enabled, installed agents); nil = all. Data
  /// for others is still cached so turning an agent back on shows it right away.
  @ObservationIgnored public var shownAgents: Set<String>? = nil {
    didSet {
      guard shownAgents != oldValue else { return }
      recompute()
      if loop != nil { maybeProbe() }
    }
  }
  /// Set while the app is in the background: each probe runs a CLI in hidden tmux and
  /// polls its screen for up to 25s, which nobody sees until the app is back. Scheduled
  /// probes wait and run on return if one came due; `refreshNow` still probes.
  @ObservationIgnored public var probesPaused = false {
    didSet {
      guard probesPaused != oldValue, !probesPaused, loop != nil else { return }
      Task { [weak self] in
        guard let self else { return }
        await self.readFiles()
        self.maybeProbe()
      }
    }
  }
  /// Probes run at most this often per agent (or the refresh interval if longer).
  nonisolated static let minProbeInterval: TimeInterval = 300
  public var probeInterval: TimeInterval { max(interval, Self.minProbeInterval) }
  @ObservationIgnored private var cached: [String: UsageCache.Entry] = [:]
  /// Only the last complete observation can stand in for a probe after relaunch.
  @ObservationIgnored private var cachedAtLaunch: [String: Date] = [:]
  @ObservationIgnored private let writes = DispatchQueue(label: "walrus.usage-cache", qos: .utility)
  @ObservationIgnored private let isolated: Bool
  @ObservationIgnored private let cacheDir: URL
  @ObservationIgnored private let hub: UsageHub
  @ObservationIgnored private let fileReader: @Sendable () -> [UsageSnapshot]
  /// The on-disk cache is read off the main thread; until then nothing is written back.
  @ObservationIgnored private var cacheLoaded = false

  /// Cheap: no disk IO here. The cache loads in a background task.
  public convenience init(hub: UsageHub? = nil, cacheDir: URL = UsageCache.dir, isolated: Bool = false) {
    self.init(hub: hub, cacheDir: cacheDir, isolated: isolated) {
      [UsageReaders.codex(), UsageReaders.claude()].compactMap { $0 }
    }
  }

  package init(
    hub: UsageHub?, cacheDir: URL, isolated: Bool = false,
    fileReader: @escaping @Sendable () -> [UsageSnapshot]
  ) {
    self.hub = hub ?? UsageHub.shared
    self.cacheDir = cacheDir
    self.fileReader = fileReader
    self.isolated = isolated
    guard !isolated else { return }
    Task { [weak self] in
      let entries = await Task.detached(priority: .utility) { UsageCache.loadEntries(dir: cacheDir) }.value
      guard let self else { return }
      for entry in entries {
        self.cached[entry.agent] = entry
        self.cachedAtLaunch[entry.agent] = entry.complete?.updated
      }
      self.cacheLoaded = true
      self.recompute()
      if self.loop != nil { self.maybeProbe() }
    }
  }

  package nonisolated static func refreshInterval(_ seconds: Double) -> Double {
    let interval = max(5, seconds)
    // Double(UInt64.max) rounds up to 2^64, the first unrepresentable nanosecond count.
    return interval * 1_000_000_000 < Double(UInt64.max) ? interval : WalrusConfig().usageRefresh
  }

  public func start(interval: Double) {
    guard !isolated else { return }
    self.interval = Self.refreshInterval(interval)
    guard loop == nil else { return }
    observeHub()
    loop = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        // Local limits can trigger an alert even with no visible window. A short
        // foreground refresh setting mustn't scan rollout tails every few seconds.
        if !self.probesPaused || .now >= self.nextBackgroundRead {
          await self.readFiles()
        }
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
    guard !isolated else { return }
    Task { [weak self] in
      guard let self else { return }
      await self.readFiles()
      self.maybeProbe(force: true)
    }
  }

  private func readFiles() async {
    nextBackgroundRead = .now + .seconds(60)
    let samples = await Task.detached(priority: .utility, operation: fileReader).value
    fileSnaps = [:]
    for sample in samples { fileSnaps[sample.agent] = sample }
    recompute()
  }

  /// Whether `agent` is due for a probe at `now` (pure decision; see `maybeProbe`).
  package nonisolated static func probeDue(
    lastProbe: Date?, cachedUpdated: Date?, inFlight: Bool, interval: TimeInterval, now: Date
  ) -> Bool {
    if inFlight { return false }
    // Live events don't defer a probe: each carries one window (often without a
    // percentage), so only the probe sees every window the plan has.
    // The cache counts as a probe so relaunching the app doesn't re-probe immediately.
    guard let last = [lastProbe, cachedUpdated].compactMap({ $0 }).max() else { return true }
    return now.timeIntervalSince(last) >= interval
  }

  /// Start background `/usage` probes for agents that are due. Never runs two probes
  /// for the same agent at once; a failed probe also waits a full interval.
  private func maybeProbe(force: Bool = false) {
    guard force || (cacheLoaded && !probesPaused) else { return }
    let now = Date()
    for agent in probeAgents where shownAgents?.contains(agent) ?? true {
      let due = force
        ? !probing.contains(agent)
        : Self.probeDue(
          lastProbe: lastProbe[agent], cachedUpdated: cachedAtLaunch[agent],
          inFlight: probing.contains(agent), interval: probeInterval, now: now)
      guard due else { continue }
      probing.insert(agent)
      lastProbe[agent] = now
      Task { [weak self] in
        let result = await Task.detached(priority: .utility) {
          UsageProbe.run(agent: agent, tmuxConfDir: Paths.supportDir)
        }.value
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
      var entry = cached[a] ?? UsageCache.Entry(agent: a)
      entry.complete = UsageMerge.newestComplete([entry.complete, fileSnaps[a], probeSnaps[a]].compactMap { $0 })
      if entry.complete != nil { entry.legacy = nil }
      for event in hub.liveGauges(a) {
        let label = event.gauge.label
        if let previous = entry.live[label], previous.at > event.at { continue }
        entry.live[label] = event
      }
      if shownAgents?.contains(a) ?? true, let shown = entry.snapshot(now: now) { out.append(shown) }
      if cacheLoaded, cached[a] != entry {
        writes.async { [entry, cacheDir] in UsageCache.save(entry, dir: cacheDir) }
        cached[a] = entry
      }
    }
    let order = ["claude": 0, "codex": 1, "agy": 2, "cursor": 3]
    let sorted = out.sorted { (order[$0.agent] ?? 9, $0.agent) < (order[$1.agent] ?? 9, $1.agent) }
    if snapshots != sorted { snapshots = sorted }
  }
}
