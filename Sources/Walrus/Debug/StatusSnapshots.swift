import SwiftUI
import WalrusCore

/// Status: the report (including archived and unlinked rows and partial coverage), partial
/// lists, the all-clear and nothing-reviewed results, the plain-text fallback,
/// first-run/running/error/off states, the popover's settings, and Settings › Status (enabled
/// with a schedule and the project list, master switch off, and an agent that can't run it).
/// No agent runs; reports are canned. Every shot seeds the config's Status section, the agent
/// list and the projects itself, so nothing depends on the real user's config.
@MainActor enum StatusSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let now = Date()
    var project = Project(name: "walrus", path: "/tmp/walrus")
    var other = Project(name: "website", path: "/tmp/website")
    var docs = Project(name: "docs", path: "/tmp/docs")

    /// Pin the fallback agent too, so the disabled-agent warning is independent of user preferences.
    func seed(_ status: StatusConfig = StatusConfig(), agents: [AgentSpec] = AgentSpec.defaults, projects: [Project]) {
      r.model.config.agents = agents
      r.model.config.configuredDefaultAgent = "claude"
      r.model.config.status = status
      r.model.statusOffers = r.model.config.agents.filter(\.enabled).map { AgentOffer(id: $0.id, name: $0.name) }
      r.model.projects = projects
    }

    func thread(_ title: String, _ agent: String, _ minutesAgo: Double, archived: Bool = false) -> ThreadInfo {
      var t = ThreadInfo(projectID: project.id, agent: agent, title: title, cwd: project.path)
      t.updated = now.addingTimeInterval(-minutesAgo * 60)
      t.archived = archived
      return t
    }
    // Active after the report (generated 4 minutes ago): its row is tagged "New activity".
    let login = thread("Fix login redirect loop", "claude", 1)
    let ci = thread("Speed up CI", "codex", 95)
    let migrate = thread("Migrate state.json v2", "claude", 60 * 5)
    let flaky = thread("Investigate flaky upload test", "agy", 60 * 6)
    let archived = thread("Clean up legacy cache keys", "claude", 60 * 12, archived: true)
    r.model.threads = [login, ci, migrate, flaky, archived]

    func item(_ c: StatusCategory, _ t: ThreadInfo?, _ title: String, _ detail: String? = nil) -> StatusItem {
      StatusItem(category: c, threadID: t?.id, threadTitle: t?.title, title: title, detail: detail)
    }
    let report = StatusReport(
      generated: now.addingTimeInterval(-240),
      items: [
        item(.needsDecision, login, "Needs you to choose: rewrite the session store, or ship the one-line fix first"),
        item(.needsDecision, migrate, "Needs you to approve running `python3 scripts/migrate.py` (waiting about 5h)"),
        item(.needsWork, ci, "Fix 2 failing ProjectSpacesTests after the cache change"),
        item(.needsWork, ci, "Verify the cache hits on a second run, then remove the old cache step"),
        item(.blocked, flaky, "Needs you to paste the log from a failing CI run"),
        item(.needsWork, archived, "Double-check whether the fallback key can be removed"),
        item(.needsWork, nil, "Review release notes before tagging the next build"),
      ], threadCount: 40, eligibleCount: 63, source: "Claude · sonnet")
    project.status = ProjectStatus(report: report, lastRun: report.generated, coveredActivity: now)
    seed(projects: [project])
    r.shot("status-report", CGSize(width: 500, height: 580)) {
      StatusView(project: project, runningOverride: false)
    }

    var fallback = project
    fallback.status = ProjectStatus(
      report: StatusReport(
        generated: now.addingTimeInterval(-60),
        fallbackText:
          "Fix login is waiting on you about the session store. CI work has two failing tests. Everything else looks finished.",
        threadCount: 4, source: "Claude · sonnet"),
      lastRun: now)
    seed(projects: [fallback])
    r.shot("status-fallback", CGSize(width: 500, height: 580)) {
      StatusView(project: fallback, runningOverride: false)
    }

    var unreadable = other
    unreadable.status = ProjectStatus(
      report: StatusReport(generated: now, fallbackText: StatusReport.unreadableNote), lastRun: now)
    seed(projects: [unreadable])
    r.shot("status-unreadable", CGSize(width: 500, height: 580)) {
      StatusView(project: unreadable, runningOverride: false)
    }

    // A list cut at the entry limit: its rows, a "Partial list" note and the skipped count
    // together (seeded directly, so the shot doesn't depend on the parser's caps).
    var partial = project
    let partialReport = StatusReport(
      generated: now.addingTimeInterval(-120), summary: "Two threads need you; the list was cut short.",
      items: [
        item(.needsDecision, login, "Needs you to choose: rewrite the session store, or ship the one-line fix first"),
        item(.needsWork, ci, "Fix 2 failing ProjectSpacesTests after the cache change"),
      ],
      fallbackText: StatusReport.partialNote, threadCount: 5, skippedItems: 3, source: "Claude · sonnet")
    partial.status = ProjectStatus(report: partialReport, lastRun: partialReport.generated)
    seed(projects: [partial])
    r.shot("status-partial", CGSize(width: 500, height: 580)) {
      StatusView(project: partial, runningOverride: false)
    }

    // Every scanned entry was done but the scan stopped: never "Nothing outstanding".
    var partialDone = project
    partialDone.status = ProjectStatus(
      report: StatusReport(
        generated: now.addingTimeInterval(-120), summary: "Everything scanned is finished.",
        fallbackText: StatusReport.partialNote, threadCount: 5, source: "Claude · sonnet"),
      lastRun: now)
    seed(projects: [partialDone])
    r.shot("status-partial-done", CGSize(width: 500, height: 580)) {
      StatusView(project: partialDone, runningOverride: false)
    }

    // No open threads had activity: the run's summary, not a misleading all-clear.
    var nothingToReview = project
    nothingToReview.status = ProjectStatus(
      report: StatusReport(generated: now, summary: "No open threads with activity yet."), lastRun: now)
    seed(projects: [nothingToReview])
    r.shot("status-nothing-reviewed", CGSize(width: 500, height: 580)) {
      StatusView(project: nothingToReview, runningOverride: false)
    }

    // The agent's all-clear keeps its sentence under the check.
    var allClear = project
    allClear.status = ProjectStatus(
      report: StatusReport(
        generated: now, summary: "All four threads look finished.", threadCount: 4, source: "Claude · sonnet"),
      lastRun: now)
    seed(projects: [allClear])
    r.shot("status-all-clear", CGSize(width: 500, height: 580)) {
      StatusView(project: allClear, runningOverride: false)
    }

    var failed = project
    failed.status = ProjectStatus(
      lastRun: now, lastError: "Antigravity doesn't offer a plan or read-only mode, so it can't run Status.")
    seed(projects: [failed])
    r.shot("status-error", CGSize(width: 500, height: 580)) {
      StatusView(project: failed, runningOverride: false)
    }

    // A failed refresh over an older report: the banner on top, the old rows still readable.
    var failedOverReport = project
    failedOverReport.status = ProjectStatus(
      report: report, lastRun: now, lastError: "Timed out after 8 minutes.")
    seed(projects: [failedOverReport])
    r.shot("status-error-with-report", CGSize(width: 500, height: 580)) {
      StatusView(project: failedOverReport, runningOverride: false)
    }

    // Never run: the first-run setup (schedule + Run) instead of an automatic run.
    var fresh = project
    fresh.status = nil
    seed(projects: [fresh])
    r.shot("status-empty", CGSize(width: 500, height: 580)) {
      StatusView(project: fresh, runningOverride: false)
    }
    // A run past its digest: the header says who is reviewing how many threads, and for how long.
    var run = StatusRun(agentName: "Claude", requestedModel: "sonnet", timeout: 480, started: now.addingTimeInterval(-12))
    run.threadID = UUID()
    run.threadCount = 7
    r.model.statusRuns[fresh.id] = run
    r.shot("status-running", CGSize(width: 500, height: 580)) {
      StatusView(project: fresh, runningOverride: true)
    }
    r.model.statusRuns[fresh.id] = nil

    // Off for this project: the popover says so and turns it back on.
    var off = project
    off.status = ProjectStatus(enabled: false, report: report, lastRun: report.generated)
    seed(projects: [off])
    r.shot("status-off", CGSize(width: 500, height: 580)) {
      StatusView(project: off, runningOverride: false)
    }

    // The popover's gear: this project's own settings.
    var overridden = project
    overridden.status = ProjectStatus(
      settings: StatusSettings(intervalMinutes: 60, agent: "claude", model: "sonnet", effort: "medium", maxThreads: 20),
      report: report, lastRun: now.addingTimeInterval(-65 * 60), coveredActivity: now.addingTimeInterval(-3600))
    seed(projects: [overridden])
    r.shot("status-project-settings", CGSize(width: 500, height: 580)) {
      StatusView(project: overridden, runningOverride: false, showSettingsInitially: true)
    }

    // Settings › Status, scheduled, with a project list (one row opened on its own settings).
    var scheduled = project
    scheduled.status = ProjectStatus(report: report, lastRun: report.generated, coveredActivity: now)
    other.status = ProjectStatus(
      settings: StatusSettings(intervalMinutes: 60, model: "sonnet"), lastRun: now.addingTimeInterval(-3600),
      lastError: "Timed out after 8 minutes.")
    docs.status = ProjectStatus(enabled: false)
    let settingsSize = CGSize(width: 660, height: 600)
    seed(StatusConfig(defaults: StatusSettings(intervalMinutes: 30)), projects: [scheduled, other, docs])
    r.shot("status-settings", settingsSize) {
      StatusSettingsTab()
    }
    r.shot("status-settings-project", CGSize(width: 660, height: 1500)) {
      StatusSettingsTab(expandedProject: other.id)
    }
    r.shot("status-settings-project-scrolled", settingsSize) {
      StatusSettingsTab(expandedProject: other.id).defaultScrollAnchor(.bottom)
    }

    var clear = docs
    clear.status = ProjectStatus(report: StatusReport(generated: now, items: [], threadCount: 2), lastRun: now)
    seed(projects: [fallback, unreadable, clear])
    r.shot("status-settings-report-rows", settingsSize) {
      StatusSettingsTab().defaultScrollAnchor(.bottom)
    }

    // Partial lists in Settings: one with rows, one whose scanned entries were all done, and
    // a run that had no open threads to review.
    var partialDoneRow = other
    partialDoneRow.status = partialDone.status
    var nothingRow = docs
    nothingRow.status = nothingToReview.status
    seed(projects: [partial, partialDoneRow, nothingRow])
    r.shot("status-settings-partial-rows", settingsSize) {
      StatusSettingsTab().defaultScrollAnchor(.bottom)
    }

    var noThreads = other
    noThreads.status = ProjectStatus()
    seed(StatusConfig(defaults: StatusSettings(intervalMinutes: 30, onlyWhenActive: false)), projects: [noThreads])
    r.shot("status-no-open-threads", CGSize(width: 500, height: 580)) {
      StatusView(project: noThreads, runningOverride: false, showSettingsInitially: true)
    }

    // Master switch off: only the switch and what it means.
    seed(StatusConfig(enabled: false), projects: [scheduled, other, docs])
    r.shot("status-settings-off", settingsSize) {
      StatusSettingsTab()
    }

    // An agent that can't run Status (no read-only mode) and one that is turned off.
    seed(
      StatusConfig(defaults: StatusSettings(intervalMinutes: 30, agent: "agy", model: nil, effort: nil)),
      projects: [scheduled])
    r.shot("status-settings-agent-warning", settingsSize) {
      StatusSettingsTab()
    }
    var agents = AgentSpec.defaults
    if let i = agents.firstIndex(where: { $0.id == "codex" }) { agents[i].enabled = false }
    seed(StatusConfig(defaults: StatusSettings(agent: "codex", model: nil, effort: nil)), agents: agents, projects: [scheduled])
    r.shot("status-settings-agent-off", settingsSize) {
      StatusSettingsTab()
    }
  }
}
