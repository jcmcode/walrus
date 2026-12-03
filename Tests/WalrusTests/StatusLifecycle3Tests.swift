import Foundation
import WalrusCore

func statusLifecycle3Tests(_ t: T) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-status-\(UUID())")
  let store = Store(stateURL: root.appendingPathComponent("state.json"), threadsDir: root.appendingPathComponent("threads"))
  defer { try? FileManager.default.removeItem(at: root) }
  let directory = root.appendingPathComponent("status")
  var project = Project(name: "Example", path: root.appendingPathComponent("project").path)
  let user = ThreadInfo(projectID: project.id, agent: "example", cwd: project.path)
  var helper = user
  helper.cwd = directory.path
  helper.isStatusAgent = true
  for var index in [[user, helper], [helper, user]] {
    let cleanup = StatusHelperCleanup(index)
    t.expect(cleanup.sharedIDs.contains(helper.id), "shared transcript must survive")
    if let i = cleanup.removalIndex(of: helper, in: index, directory: directory, trackedID: nil) {
      index.remove(at: i)
    }
    t.eq(index, [user])
    t.eq(cleanup.removalIndex(of: user, in: index, directory: directory, trackedID: user.id), nil)
    var damaged = user
    damaged.isStatusAgent = true
    t.eq(cleanup.removalIndex(of: damaged, in: [damaged, helper], directory: directory, trackedID: helper.id), nil)
  }
  let unique = StatusHelperCleanup([helper])
  t.expect(!unique.sharedIDs.contains(helper.id))
  t.eq(unique.removalIndex(of: helper, in: [helper], directory: directory, trackedID: nil), 0)
  t.eq(StatusDigest.openThreads([helper, user, user], in: project.id), [user])

  t.eq(try store.transcriptModified(user.id), nil)
  store.saveTranscript(user.id, [ChatItem(kind: .user, text: "Please check the tests")])
  store.flush()
  t.expect(try store.transcriptModified(user.id) != nil)
  // An ordinary file in the directory's place deterministically fails stat, even as root.
  let badDir = root.appendingPathComponent("not-a-directory")
  try Data().write(to: badDir)
  let unavailable = Store(stateURL: store.stateURL, threadsDir: badDir)
  do {
    _ = try unavailable.transcriptModified(user.id)
    t.fail("An inaccessible cache was reported as missing")
  } catch let error as POSIXError { t.eq(error.code, .ENOTDIR) }

  try statusCacheCoverageTests(t, user: user, store: store, unavailable: unavailable)
  try isolatedStatusUsageTests(t, root: root)

  let group = project.saveThreadGroup(id: nil, name: "Release", selected: [user.id], threads: [user])
  guard let group else { return t.fail("Couldn't create a thread group") }
  project.setThreadGroupCollapsed(group, true)
  project.threadOrder = [group, user.id]
  project.color = "teal"
  project.defaultAgent = "example"
  project.lastAgent = "other"
  let date = Date(timeIntervalSince1970: 1_700_000_000)
  project.status = ProjectStatus(enabled: false, settings: StatusSettings(intervalMinutes: 30),
    report: StatusReport(generated: date, summary: "Reviewed", threadCount: 1, source: "Example"),
    lastRun: date, coveredActivity: date, lastError: "Last attempt failed")
  project.status?.activityWatermark = date
  var state = AppState()
  state.projects = [project]
  state.threads = [user]
  store.save(state)
  store.flush()
  t.eq(store.load().projects, [project])
}

private func statusCacheCoverageTests(_ t: T, user: ThreadInfo, store: Store, unavailable: Store) throws {
  func read(_ threads: [ThreadInfo], live: [UUID: StatusDigest.LiveState] = [:], limit: Int = 1,
    modified: (UUID) throws -> Date?, load: (UUID) throws -> [ChatItem]?) -> StatusDigest.CacheRead? {
    StatusDigest.readCaches(projectName: "Example", projectPath: user.cwd, threads: threads, live: live,
      limit: limit, modified: modified, load: load, isCancelled: { false })
  }
  let denied = read([user], modified: unavailable.transcriptModified, load: unavailable.loadTranscriptIfPresent)
  t.eq(denied?.coverageKnown, false)
  t.eq(denied?.unreadable, 1)
  t.eq(denied?.digest.eligibleCount, 1)
  t.eq(denied?.digest.isEmpty, true)
  let deniedWaiting = read([user], live: [user.id: (.needsInput, "Read project settings")],
    modified: unavailable.transcriptModified, load: unavailable.loadTranscriptIfPresent)
  t.eq(deniedWaiting?.coverageKnown, false)
  t.eq(deniedWaiting?.unreadable, 1)
  t.eq(deniedWaiting?.digest.threadCount, 1)
  t.expect(deniedWaiting?.digest.text.contains("Read project settings") == true)

  var recent = user
  recent.id = UUID()
  recent.updated = user.updated.addingTimeInterval(3600)
  store.saveTranscript(recent.id, [])
  store.flush()
  let backfilled = read([recent, user], modified: store.transcriptModified, load: store.loadTranscriptIfPresent)
  t.eq(backfilled?.digest.refs["T1"]?.id, user.id)
  t.eq(backfilled?.digest.eligibleCount, 1)
  t.eq(backfilled?.unreadable, 0)
  t.eq(backfilled?.coverageKnown, true)

  let corrupt = store.threadsDir.appendingPathComponent("\(recent.id.uuidString).json")
  try Data("{".utf8).write(to: corrupt)
  let waiting: [UUID: StatusDigest.LiveState] = [recent.id: (.needsInput, "Check permissions")]
  let partial = read([recent, user], live: waiting, limit: 2,
    modified: store.transcriptModified, load: store.loadTranscriptIfPresent)
  t.eq(partial?.unreadable, 1)
  t.eq(partial?.digest.threadCount, 2)
  t.expect(partial?.digest.text.contains("pending permission request for “Check permissions”") == true)
  t.eq(partial?.coverageKnown, true)
  let ignored = partial?.corruptCaches ?? [:]
  t.eq(Set(ignored.keys), [recent.id])
  let latest = try StatusDigest.latestActivity(of: [recent, user], ignoring: ignored, modified: store.transcriptModified)
  t.eq(latest, partial?.latestActivity)
  t.expect(!StatusSchedule.isDue(StatusSettings(intervalMinutes: 1), lastRun: nil,
    latestActivity: latest, coveredActivity: partial?.latestActivity, now: Date()))
  let changed = try StatusDigest.latestActivity(of: [recent, user], ignoring: ignored, modified: { id in
    try store.transcriptModified(id)?.addingTimeInterval(id == recent.id ? 1 : 0)
  })
  t.expect(StatusSchedule.isDue(StatusSettings(intervalMinutes: 1), lastRun: nil,
    latestActivity: changed, coveredActivity: partial?.latestActivity, now: Date()))

  let missing = read([user], modified: store.transcriptModified, load: { _ in nil })
  t.eq(missing?.unreadable, 0)
  t.eq(missing?.digest.eligibleCount, 0)
  let failedRead = read([user], modified: store.transcriptModified, load: { _ in throw POSIXError(.EACCES) })
  t.eq(failedRead?.coverageKnown, false)
  t.eq(failedRead?.unreadable, 1)

  var third = recent
  third.id = UUID()
  var reads = 0
  let bounded = read([recent, user, third], modified: { _ in .distantPast }, load: { _ in
    reads += 1
    return []
  })
  t.eq(reads, 2)
  t.eq(bounded?.reachedReadLimit, true)
  t.eq(bounded?.digest.eligibleCount, 1)
}

private func isolatedStatusUsageTests(_ t: T, root: URL) throws {
  try MainActor.assumeIsolated {
    let dir = root.appendingPathComponent("usage")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sample = UsageSnapshot(agent: "example", gauges: [UsageGauge(label: "5h", percent: 50)], updated: Date())
    let cache = dir.appendingPathComponent("example.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let bytes = try encoder.encode(sample)
    try bytes.write(to: cache)
    let marker = root.appendingPathComponent("usage-reader-ran")
    let hub = UsageHub()
    let monitor = UsageMonitor(hub: hub, cacheDir: dir, isolated: true) {
      try? Data().write(to: marker)
      return [sample]
    }
    monitor.probeAgents = []  // The regression test itself must never reach a real probe.
    monitor.start(interval: 5)
    monitor.refreshNow()
    hub.report(agent: "example", gauge: UsageGauge(label: "7d", percent: 70))
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    t.expect(monitor.snapshots.isEmpty)
    t.expect(!FileManager.default.fileExists(atPath: marker.path))
    t.eq(try Data(contentsOf: cache), bytes)
    monitor.stop()
  }
}
