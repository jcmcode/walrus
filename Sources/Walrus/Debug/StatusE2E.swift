import AppKit
import Foundation
import WalrusCore

extension Snapshots {
  /// Both harnesses must isolate their state before the shared app model is constructed.
  static var isIsolatedRun: Bool { requested != nil || StatusE2E.requested != nil }
}

/// `WALRUS_STATUS_E2E=<agent>[:model[:effort]] swift run Walrus` drives the real Status path
/// (digest from cached transcripts → hidden read-only session → parsed report → cleanup) against
/// the synthetic demo project in a throwaway store, prints what happened and exits. It also
/// checks the read-only promise: no demo thread gets a session, none of their transcripts are
/// touched, nothing gets selected, and the hidden session is gone afterwards.
///
/// The store, demo project and hidden session's working directory live under one private
/// temporary directory. The harness uses the agent command from the user's configuration.
@MainActor enum StatusE2E {
  nonisolated static var requested: String? {
    ProcessInfo.processInfo.environment["WALRUS_STATUS_E2E"].flatMap { $0.isEmpty ? nil : $0 }
  }

  private nonisolated static let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-status-e2e-\(UUID().uuidString)")
  nonisolated static var storeDir: URL { root.appendingPathComponent("store") }
  /// The empty demo project is the hidden session's only extra ACP read root.
  private nonisolated static var projectDir: URL { root.appendingPathComponent("demo-app") }
  /// Where the hidden Status session runs (instead of the real `Paths.statusDir`).
  nonisolated static var helperDir: URL { root.appendingPathComponent("status") }

  private nonisolated static let timeout: TimeInterval = 120
  private nonisolated static let deadline = DispatchTime.now() + timeout

  /// Arm the watchdog and establish ownership before AppModel can open the store.
  nonisolated static func prepareRoot() {
    // A stuck main thread, stdout pipe or exit handler must never hold the process open.
    // The hard stop skips cleanup because filesystem I/O may itself be what stalled.
    DispatchQueue.global().asyncAfter(deadline: deadline + 10) { _exit(EXIT_FAILURE) }
    setvbuf(stdout, nil, _IOLBF, 0)
    guard mkdir(root.path, 0o700) == 0 else {
      fail("couldn't create \(root.path): \(String(cString: strerror(errno)))")
    }
    atexit {
      do {
        try FileManager.default.removeItem(at: StatusE2E.root)
      } catch {
        fputs("FAIL couldn't clean up \(StatusE2E.root.path): \(error)\n", stderr)
        _exit(EXIT_FAILURE)
      }
    }
    do {
      for dir in [storeDir, projectDir, helperDir] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
      }
    } catch {
      fail("couldn't prepare \(root.path): \(error)")
    }
  }

  private nonisolated static func fail(_ message: String) -> Never {
    print("FAIL \(message)")
    exit(EXIT_FAILURE)
  }

  static func run(model: AppModel) {
    guard let spec = requested else { return }
    guard model.store.stateURL.path == storeDir.appendingPathComponent("state.json").path,
      model.store.threadsDir.path == storeDir.appendingPathComponent("threads").path,
      model.statusWorkDir.path == helperDir.path
    else {
      fail("expected a private store and Status working directory under \(root.path)")
    }

    let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    let settings = StatusSettings(
      agent: parts[0], model: parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil,
      effort: parts.count > 2 && !parts[2].isEmpty ? parts[2] : nil)
    guard model.config.agent(settings.agent)?.enabled == true else {
      fail("the requested agent '\(settings.agent)' is missing or disabled")
    }

    // Status may be off in the user's config; this run only changes the in-memory copy
    // (`saveConfig` is a no-op in isolated runs).
    model.config.status.enabled = true
    var project = Project(name: "demo-app", path: projectDir.path)
    project.status = ProjectStatus(settings: settings)
    model.projects = [project]
    var demo = StatusDemo.inputs(projectID: project.id)
    for i in demo.indices {
      demo[i].info.cwd = project.path
      model.threads.append(demo[i].info)
      model.store.saveTranscript(demo[i].info.id, demo[i].items)
    }
    model.persist()
    model.store.flush()
    // The digest is only as good as the transcripts it reads back.
    for input in demo where model.store.loadTranscript(input.info.id).count != input.items.count {
      fail("demo transcript for “\(input.info.title)” didn't read back")
    }
    let transcripts = demo.map { modified($0.info.id, in: model.store) }
    print("e2e: \(demo.count) demo threads in \(root.path), agent=\(settings.agent) model=\(settings.model ?? "-") effort=\(settings.effort ?? "-")")

    let started = Date()
    model.runStatus(project.id)
    guard model.isStatusRunning(project.id) else {
      fail("the run didn't start: \(model.statusReport(for: project.id)?.lastError ?? "no error recorded")")
    }
    /// Check completion first, including on the final wakeup at the deadline. Both the run's
    /// finish path and this check use the main actor, so the report is ready when the run ends.
    func checkCompletion() {
      if !model.isStatusRunning(project.id) {
        let ok = report(model, project.id, transcripts: transcripts, demo: demo, elapsed: Date().timeIntervalSince(started))
        exit(ok ? EXIT_SUCCESS : EXIT_FAILURE)
      }
      let now = DispatchTime.now()
      if now >= deadline {
        print("FAIL timed out after \(Int(timeout))s")
        model.cancelStatus(project.id)
        model.store.flush()
        exit(EXIT_FAILURE)
      }
      DispatchQueue.main.asyncAfter(deadline: min(now + .milliseconds(500), deadline)) { checkCompletion() }
    }
    checkCompletion()
  }

  private static func modified(_ id: UUID, in store: Store) -> Date {
    guard let date = try? store.transcriptModified(id) else { fail("couldn't stat demo transcript for \(id)") }
    return date
  }

  private static func report(
    _ model: AppModel, _ id: UUID, transcripts: [Date], demo: [StatusThreadInput], elapsed: Double
  ) -> Bool {
    let state = model.statusReport(for: id)
    let demoIDs = Set(demo.map(\.info.id))
    print("e2e: finished in \(Int(elapsed))s, error=\(state?.lastError ?? "none")")
    if let r = state?.report {
      print("summary: \(r.summary ?? "-")  (source: \(r.source ?? "-"), \(r.coverage ?? "no threads"))")
      for item in r.items {
        print("[\(item.category.rawValue)] \(item.title) — \(item.threadTitle ?? "(no thread)")\(item.threadID == nil ? "" : " ↗")")
      }
      if let t = r.fallbackText { print("fallback text: \(t)") }
    }
    for (i, d) in demo.enumerated() {
      let s = model.existingSession(d.info.id)
      let changed = modified(d.info.id, in: model.store) != transcripts[i]
      print("thread “\(d.info.title)”: session=\(s == nil ? "none" : "\(s!.status)") transcriptChanged=\(changed)")
    }
    var ok = true
    func check(_ name: String, _ pass: Bool) {
      print("\(pass ? "PASS" : "FAIL") \(name)")
      if !pass { ok = false }
    }
    let report = state?.report
    check("a report was saved", report != nil)
    check("the reply had a readable list (no prose-only fallback)", report != nil && report?.fallbackText == nil)
    check(
      "at least one item links to a demo thread",
      report?.items.contains { $0.threadID.map(demoIDs.contains) == true } ?? false)
    check("every item links to a demo thread", report?.items.allSatisfy { $0.threadID.map(demoIDs.contains) == true } ?? false)
    check("no hidden status thread left behind", !model.threads.contains { $0.isStatusAgent == true })
    check(
      "exactly the demo threads remain",
      model.threads.count == demo.count && Set(model.threads.map(\.id)) == demoIDs)
    // The main window is blank in this mode, so nothing but Status could have touched a thread.
    check("no demo thread got a session or was prompted", demo.allSatisfy { model.existingSession($0.info.id) == nil })
    check(
      "no demo transcript was written",
      demo.enumerated().allSatisfy { modified($0.element.info.id, in: model.store) == transcripts[$0.offset] })
    check("nothing was selected or opened", model.selection == nil && model.workspace.root == nil)
    // Wait for the production save before checking what the popover would show after relaunch.
    model.store.flush()
    let reloaded = model.store.load().projects.first { $0.id == id }?.status?.report
    check(
      "the report survives a save and reload",
      reloaded != nil && reloaded?.items.map(\.title) == report?.items.map(\.title)
        && reloaded?.items.map(\.threadID) == report?.items.map(\.threadID) && reloaded?.summary == report?.summary)
    return ok
  }
}
