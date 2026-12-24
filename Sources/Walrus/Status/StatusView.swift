import SwiftUI
import WalrusCore

/// The Status popover: what needs a decision, what work is outstanding and what is blocked,
/// with each item linking to its thread. Opened from the top bar or ⌘K. Its gear shows the
/// same per-project controls as Settings › Status.
struct StatusView: View {
  @Environment(AppModel.self) private var model
  let project: Project
  /// Snapshot overrides (the real view reads the model).
  var runningOverride: Bool?
  var showSettingsInitially = false
  var onOpenThread: () -> Void = {}

  @State private var showSettings = false
  /// Threads whose transcript cache is newer than the report, stat-ed off the main thread.
  @State private var changedTranscripts: Set<UUID> = []

  /// The live project (its status changes as runs finish); the snapshot's copy as a fallback.
  private var current: Project { model.projects.first { $0.id == project.id } ?? project }
  private var state: ProjectStatus? { current.status }
  private var report: StatusReport? { state?.report }
  private var running: Bool { runningOverride ?? model.isStatusRunning(project.id) }
  private var settings: StatusSettings { model.statusSettings(for: current) }
  private var isOn: Bool { model.isStatusOn(for: current) }

  var body: some View {
    VStack(spacing: 0) {
      header
      if running {
        ProgressView().progressViewStyle(.linear).controlSize(.mini).tint(Theme.accent)
      } else {
        Hairline()
      }
      if showSettings {
        // The settings replace the report rather than share the height with it, so a grouped
        // Form row is never sliced in half; the Form scrolls on its own.
        Form { StatusProjectControls(project: current, showSwitch: true) }
          .settingsForm()
          .frame(maxHeight: .infinity)
      } else {
        content
      }
    }
    .frame(width: 500, height: 580)
    .background(Theme.panel)
    .onAppear { showSettings = showSettingsInitially }
    .task(id: changeKey) {
      // A plain reply only rewrites the transcript cache, which nothing observes, so the
      // files are stat-ed again every 30 s while the popover is up.
      while !Task.isCancelled {
        guard let report else { return changedTranscripts = [] }
        let ids = report.threads.compactMap(\.threadID)
        let changed = await model.statusTranscriptsChanged(ids, since: report)
        guard !Task.isCancelled else { return }
        changedTranscripts = changed
        try? await Task.sleep(for: .seconds(30))
      }
    }
  }

  /// Restart the polling when the report is replaced.
  private var changeKey: Double {
    report.map { ($0.readAt ?? $0.generated).timeIntervalSince1970 } ?? 0
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: StatusFeature.symbol)
        .font(.system(size: 14))
        .foregroundStyle(Theme.accent)
      VStack(alignment: .leading, spacing: 1) {
        Text("\(StatusFeature.name) · \(model.menuName(current))")
          .font(Theme.ui(13, .semibold))
          .foregroundStyle(Theme.text)
          .lineLimit(1)
        // Ticks so "Updated 4m ago" and a run's elapsed time stay true while the popover is open.
        TimelineView(.periodic(from: .now, by: running ? 1 : 30)) { context in
          Text(subtitle(now: context.date))
            .font(Theme.ui(10.5))
            .foregroundStyle(showsFailure && report == nil ? Theme.red : Theme.textMuted)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      Spacer(minLength: 8)
      if running {
        Button("Stop") { model.cancelStatus(project.id) }.controlSize(.small)
      } else if isOn {
        Button {
          model.runStatus(project.id)
        } label: {
          Label(report == nil ? "Run" : "Refresh", systemImage: "arrow.clockwise")
        }
        .controlSize(.small)
        .help("Read this project's open threads and report again")
      }
      ChromeIconButton(
        symbol: showSettings ? "xmark" : "gearshape",
        help: showSettings ? "Back to the report" : "\(StatusFeature.name) settings for this project",
        active: showSettings
      ) {
        withAnimation(Theme.snappy) { showSettings.toggle() }
      }
    }
    .padding(.horizontal, 14).padding(.vertical, 9)
  }

  /// The last run failed and nothing newer is running: the body shows why, with a way out.
  private var showsFailure: Bool { isOn && !running && state?.lastError != nil }

  private func subtitle(now: Date) -> String {
    if running {
      guard let progress = model.statusRunProgress(project.id) else { return "Reading \(current.name)'s threads…" }
      return "\(progress.phase)… \(Self.elapsed(now.timeIntervalSince(progress.started)))"
    }
    if !isOn { return "Turned off for this project" }
    guard let r = report else {
      if showsFailure { return "The last run failed" }
      return state?.lastRun == nil ? "Not run yet" : "No report from the last run"
    }
    var parts = ["Updated \(Self.ago(r.generated, now: now))"]
    if let s = r.source, !s.isEmpty { parts.append(s) }
    if let c = r.coverage { parts.append(c) }
    return parts.joined(separator: " · ")
  }

  // MARK: Content

  @ViewBuilder private var content: some View {
    if !isOn && !running {
      offState
    } else if let report {
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          // The last run failed but an older report is still worth reading: say so on top.
          if showsFailure, let e = state?.lastError { failureBanner(e) }
          // Only a report with no rows and no note may read as an all-clear; a partial or
          // unreadable list never does.
          if report.isAllClear { allClear(report) }
          ForEach(report.threads) { entry in threadRow(entry) }
          if let note = report.note { noteBox(note) }
          // Shown whatever the note: a partial list can also have had unreadable entries.
          if let skipped = report.skippedLabel {
            Text(skipped)
              .font(Theme.ui(10.5)).foregroundStyle(Theme.amber)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let e = report.eligibleCount, e > report.threadCount {
            Text(
              "Reviewed \(report.threadCount) of \(e) open threads: any waiting on you, then the most recent."
                + (settings.maxThreads < (StatusSettings.maxThreadsChoices.last ?? 0)
                  ? " Raise “Threads per run” in the settings to cover more." : "")
            )
            .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(14)
      }
    } else {
      emptyState
    }
  }

  private var offState: some View {
    VStack(spacing: 8) {
      Image(systemName: StatusFeature.symbol)
        .font(.system(size: 24, weight: .light))
        .foregroundStyle(Theme.textFaint)
      Text("Turned off for this project")
        .font(Theme.ui(13, .medium))
        .foregroundStyle(Theme.textDim)
      Text("Nothing runs for \(current.name) until you turn it back on. Its last report is kept.")
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.textMuted)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 340)
      Button("Turn On for \(current.name)") { model.setStatusOn(true, for: current.id) }
        .controlSize(.small)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(16)
  }

  /// Why the last run failed, with the two ways out: try again, or change what it runs on.
  private func failureBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.red)
      VStack(alignment: .leading, spacing: 6) {
        Text(report == nil ? "The last run failed" : "The last run failed, so this report is from an earlier one")
          .font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.text)
          .fixedSize(horizontal: false, vertical: true)
        Text(message)
          .font(Theme.ui(11.5)).foregroundStyle(Theme.textDim)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
          Button("Try Again") { model.runStatus(project.id) }
          Button("Settings…") { withAnimation(Theme.snappy) { showSettings = true } }
        }
        .controlSize(.small)
      }
      Spacer(minLength: 0)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .outlined(Theme.red.opacity(0.08), stroke: Theme.red.opacity(0.3), radius: Theme.radiusLarge)
  }

  @ViewBuilder private var emptyState: some View {
    if showsFailure, let e = state?.lastError {
      // Scrolls so a long diagnostic can't push its buttons out of the fixed-height popover.
      ScrollView {
        failureBanner(e).padding(14)
      }
    } else {
      introState
    }
  }

  private var introState: some View {
    VStack(spacing: 10) {
      Image(systemName: running ? "sparkles" : StatusFeature.symbol)
        .font(.system(size: 28, weight: .light))
        .foregroundStyle(Theme.textFaint)
      Text(running ? "Working out what's left to do…" : "What's left to do?")
        .font(Theme.ui(13, .medium))
        .foregroundStyle(Theme.textDim)
      Text(
        "\(StatusFeature.name) reads this project's open threads, never touching them, and lists what needs your decision, what work is outstanding and what is blocked."
      )
      .font(Theme.ui(11.5))
      .foregroundStyle(Theme.textMuted)
      .multilineTextAlignment(.center)
      .frame(maxWidth: 340)
      if running {
        Text("Usually under a minute. Your threads keep working meanwhile.")
          .font(Theme.ui(10.5)).foregroundStyle(Theme.textFaint)
      } else if report == nil && state?.lastRun == nil {
        StatusFirstRunSetup(project: current)
      } else if report == nil {
        Button("Run now") { model.runStatus(project.id) }.buttonStyle(.borderedProminent).controlSize(.small)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(20)
  }

  /// No rows: the summary is the only thing that says why. A run that reviewed no threads
  /// ("No open threads with activity yet.") shows it instead of claiming nothing is outstanding;
  /// the agent's all-clear keeps its own sentence under the check.
  private func allClear(_ report: StatusReport) -> some View {
    let summary = report.summary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap {
      $0.isEmpty ? nil : $0
    }
    let nothingReviewed = report.reviewedNothing
    return HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: nothingReviewed ? "tray" : "checkmark.circle")
        .foregroundStyle(nothingReviewed ? Theme.textMuted : Theme.green)
      VStack(alignment: .leading, spacing: 3) {
        Text(nothingReviewed ? (summary ?? "No open threads to review.") : "Nothing outstanding.")
          .font(Theme.ui(12.5)).foregroundStyle(Theme.textDim)
          .fixedSize(horizontal: false, vertical: true)
        if !nothingReviewed, let summary {
          Text(summary)
            .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .padding(.vertical, 6)
  }

  private func noteBox(_ note: StatusReport.Note) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(note.heading)
        .font(Theme.ui(10.5, .semibold)).foregroundStyle(Theme.amber)
      Text(note.text)
        .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
  }

  // MARK: Rows

  /// One session: click anywhere on the row to jump to it. Its lines say what is needed.
  @ViewBuilder private func threadRow(_ entry: StatusThreadEntry) -> some View {
    let info = entry.threadID.flatMap { model.threadInfo(for: $0) }
    let target = info.flatMap { model.isAvailable($0.id) ? $0 : nil }
    let color = Self.color(entry.category)
    let knownTitle = [info?.title, entry.title]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty }
    let displayTitle: String =
      if let knownTitle {
        knownTitle
      } else if target != nil {
        "Untitled thread"
      } else if entry.threadID == nil {
        "Other"
      } else if info?.archived == true {
        "Archived thread"
      } else {
        "Deleted thread"
      }
    let unavailableTag: String? =
      target != nil
      ? nil
      : entry.threadID == nil ? "Unlinked" : (info?.archived == true ? "Archived" : "Deleted")
    // Activity after the report means the item may already be dealt with (or have changed).
    let changedSince = target.flatMap { t in report.map { model.statusThreadChanged(t, since: $0, changedTranscripts: changedTranscripts) } } ?? false
    let unavailableHelp: String =
      entry.threadID == nil
      ? "Couldn't match this item to one thread"
      : info?.archived == true
        ? "This thread was archived and can't be opened here"
        : "This thread was deleted and can't be opened"
    let row = HStack(alignment: .top, spacing: 0) {
      Rectangle().fill(color).frame(width: 3)
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          if let info {
            AgentLogo(agent: info.agent, size: 11)
              .opacity(target == nil ? 0.55 : 1)
          }
          Text(displayTitle)
            .font(Theme.ui(12.5, .semibold))
            .foregroundStyle(target == nil ? Theme.textMuted : Theme.text)
            .lineLimit(1)
          if let info, !current.isRemote { DeviceMark(thread: info) }
          if let tag = unavailableTag, knownTitle != nil {
            Text(tag)
              .font(Theme.ui(10))
              .foregroundStyle(Theme.textFaint)
              .fixedSize()
          }
          if changedSince {
            Text("New activity")
              .font(Theme.ui(10))
              .foregroundStyle(Theme.textMuted)
              .fixedSize()
              .help("This thread's transcript changed after the report read it. Refresh to see where it stands now.")
          }
          Spacer(minLength: 6)
          Text(Self.label(entry.category))
            .font(Theme.ui(10, .medium)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.12), in: Capsule())
            .fixedSize()
          if target != nil {
            Image(systemName: "arrow.up.right")
              .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
          }
        }
        ForEach(entry.items) { item in
          VStack(alignment: .leading, spacing: 1) {
            Text(item.title)
              .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
              .fixedSize(horizontal: false, vertical: true)
            if let d = item.detail {
              Text(d)
                .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      }
      .padding(.horizontal, 10).padding(.vertical, 8)
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.bg, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
    .clipShape(RoundedRectangle(cornerRadius: Theme.corner(7)))
    .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(Theme.border, lineWidth: 1))
    .contentShape(Rectangle())
    if let target {
      Button {
        model.select(target.id)
        onOpenThread()
      } label: {
        row
      }
      .buttonStyle(.plain)
      .help("Open “\(displayTitle)”")
    } else {
      row.help(unavailableHelp)
    }
  }

  // MARK: Helpers

  static func color(_ c: StatusCategory) -> Color {
    switch c {
    case .needsDecision: Theme.amber
    case .needsWork: Theme.blue
    case .blocked: Theme.red
    }
  }

  static func label(_ c: StatusCategory) -> String {
    switch c {
    case .needsDecision: "Decision"
    case .needsWork: "Work"
    case .blocked: "Blocked"
    }
  }

  /// "8s", "1m 05s": a run's elapsed time.
  static func elapsed(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    return s < 60 ? "\(s)s" : String(format: "%dm %02ds", s / 60, s % 60)
  }

  static func ago(_ date: Date, now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
  }
}

// MARK: - Setup and settings

/// A project that has never run shows this instead of starting a run on its own: pick how often
/// and run. It writes the same setting Settings › Status shows: the project's own when it has
/// separate settings, else the defaults every other such project follows (and says which).
struct StatusFirstRunSetup: View {
  @Environment(AppModel.self) private var model
  let project: Project

  private var projectSettings: StatusSettings? { model.statusReport(for: project.id)?.settings }
  private var interval: Int? { (projectSettings ?? model.config.status.defaults).intervalMinutes }

  var body: some View {
    let choices = StatusSettingsFields.withCurrent([nil, 30, 60], interval)
    VStack(spacing: 8) {
      Picker(
        "Run",
        selection: Binding(get: { interval }, set: setInterval)
      ) {
        ForEach(choices, id: \.self) { m in
          Text(m == nil ? "Manually" : m == 30 ? "Every 30 min" : m == 60 ? "Hourly" : StatusSettings.intervalLabel(m))
            .tag(m)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .frame(width: 300)
      Text(
        projectSettings != nil
          ? "For this project. Change it later with the gear above."
          : "For every project using the defaults. Change it later in Settings › \(StatusFeature.name)."
      )
      .font(Theme.ui(10.5))
      .foregroundStyle(Theme.textMuted)
      Button("Run now") { model.runStatus(project.id) }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
    }
    .padding(.top, 4)
  }

  private func setInterval(_ minutes: Int?) {
    if projectSettings != nil {
      model.updateProjectStatus(project.id) { $0.settings?.intervalMinutes = minutes }
    } else {
      model.config.status.defaults.intervalMinutes = minutes
      model.saveConfig()
    }
  }
}

/// One project's controls: its switch, "use separate settings" and those settings, and the
/// schedule in words. Shown by the popover's gear and in Settings › Status's project list.
struct StatusProjectControls: View {
  @Environment(AppModel.self) private var model
  @Environment(\.openSettings) private var openSettings
  @AppStorage(SettingsTab.selectionKey) private var settingsTab = SettingsTab.general
  let project: Project
  /// The popover shows the switch here; Settings has it on the row itself.
  var showSwitch: Bool

  private var status: ProjectStatus? { model.statusReport(for: project.id) }
  private var isOn: Bool { status?.isOn != false }
  /// Filled in by `.task` (the transcripts are stat-ed off the main thread); the schedule
  /// reads as "not waiting" until it lands.
  @State private var waitingForActivity: Bool?

  var body: some View {
    content
      .task(id: activityKey) {
        // Also re-checked every 30 s: a reply rewrites a transcript cache without any
        // observable change.
        while !Task.isCancelled {
          let live = model.projects.first { $0.id == project.id } ?? project
          let waiting = await model.statusWaitingForActivity(for: live)
          guard !Task.isCancelled else { return }
          waitingForActivity = waiting
          try? await Task.sleep(for: .seconds(30))
        }
      }
  }

  /// What restarts the check; the check itself reads the rest (open threads, ignored caches).
  private var activityKey: [Double] {
    let settings = model.statusSettings(for: project)
    return [
      Double(StatusDigest.openThreads(model.threads, in: project.id).count),
      status?.activityWatermark?.timeIntervalSince1970 ?? 0, status?.lastRun?.timeIntervalSince1970 ?? 0,
      Double(settings.intervalMinutes ?? 0), settings.onlyWhenActive ? 1 : 0,
    ]
  }

  @ViewBuilder private var content: some View {
    if showSwitch {
      Toggle(
        "\(StatusFeature.name) for this project",
        isOn: Binding(get: { isOn }, set: { model.setStatusOn($0, for: project.id) }))
    }
    Toggle(
      "Use separate settings",
      isOn: Binding(
        get: { status?.settings != nil },
        set: { on in
          model.updateProjectStatus(project.id) {
            if on != ($0.settings != nil) { $0.settings = on ? model.config.status.defaults : nil }
          }
        })
    )
    .disabled(!isOn)
    if status?.settings != nil {
      StatusSettingsFields(
        settings: Binding(
          get: { status?.settings ?? model.config.status.defaults },
          set: { value in
            model.updateProjectStatus(project.id) {
              if $0.settings != nil { $0.settings = value }
            }
          })
      )
      .disabled(!isOn)
    } else {
      LabeledContent("Settings", value: showSwitch ? "The defaults in Settings › \(StatusFeature.name)" : "The defaults above")
    }
    Text(isOn ? scheduleSummary : "Off: nothing runs for this project.").settingsNote()
    if showSwitch {
      Button("All \(StatusFeature.name) Settings…") {
        settingsTab = .status
        openSettings()
      }
    }
  }

  private var scheduleSummary: String {
    let settings = model.statusSettings(for: project)
    guard settings.intervalMinutes != nil else { return StatusSchedule.summary(settings) }
    let hasOpenThreads = !StatusDigest.openThreads(model.threads, in: project.id).isEmpty
    if hasOpenThreads, settings.onlyWhenActive, project.status?.coveredActivity != nil {
      guard let waitingForActivity else { return StatusSchedule.summary(settings) }
      return StatusSchedule.summary(settings, lastRun: project.status?.lastRun, waitingForActivity: waitingForActivity, now: Date())
    }
    return StatusSchedule.summary(
      settings, lastRun: project.status?.lastRun, waitingForActivity: false, hasOpenThreads: hasOpenThreads, now: Date())
  }
}

/// Settings › Status: the master switch, top-bar options, the defaults, and every project.
struct StatusSettingsTab: View {
  @Environment(AppModel.self) private var model
  /// Snapshots open one project's row.
  var expandedProject: UUID?

  static let about =
    "Lists what needs your decision, what is unfinished and what is blocked, from the saved transcripts of a "
    + "project's open threads. It only reads: it never messages, resumes or stops your threads, and can't change "
    + "files. Each run is one short read-only agent session, deleted when it finishes."

  var body: some View {
    @Bindable var model = model
    let status = model.config.status
    SettingsPage {
      SettingsSection(
        note: status.enabled
          ? nil : "While it's off, it is hidden everywhere but here and nothing runs. Saved reports are kept."
      ) {
        SettingToggle(.status, Self.about, isOn: $model.config.status.enabled)
      }
      if status.enabled {
        SettingsSection("Top bar") {
          SettingToggle(
            .statusButton, status.showButton ? nil : "Open it from the command palette (⌘K) instead.",
            isOn: $model.config.status.showButton)
          SettingToggle(.statusBadge, isOn: $model.config.status.showBadge)
            .disabled(!status.showButton)
        }
        SettingsSection(
          "Defaults",
          note: StatusSchedule.summary(status.defaults) + " Projects use these unless they have separate settings. "
            + "Claude's “haiku” isn't offered: Claude Code runs it as Sonnet in the read-only mode "
            + "\(StatusFeature.name) needs."
        ) {
          StatusSettingsFields(settings: $model.config.status.defaults, isDefaults: true)
        }
        SettingsSection(SettingID.statusProjects.title) {
          Group {
            if model.projects.isEmpty {
              Text("Add a project to use \(StatusFeature.name).").foregroundStyle(Theme.textMuted)
            }
            ForEach(model.projects) { project in
              StatusProjectRow(project: project, initiallyExpanded: project.id == expandedProject)
            }
          }
          .setting(.statusProjects)
        }
      }
    }
  }
}

/// A project in Settings › Status: name, last run, switch; its controls and actions when opened.
/// Only an opened row builds the settings fields, so the list stays light.
struct StatusProjectRow: View {
  @Environment(AppModel.self) private var model
  let project: Project
  @State private var expanded: Bool

  init(project: Project, initiallyExpanded: Bool = false) {
    self.project = project
    _expanded = State(initialValue: initiallyExpanded)
  }

  var body: some View {
    let projectID = project.id
    let status = project.status
    let isOn = status?.isOn != false
    let running = model.isStatusRunning(projectID)
    HStack(spacing: 10) {
      Button { withAnimation(Theme.snappy) { expanded.toggle() } } label: {
        HStack(spacing: 10) {
          Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .rotationEffect(.degrees(expanded ? 90 : 0))
          VStack(alignment: .leading, spacing: 2) {
            Text(model.menuName(project)).lineLimit(1)
            Text(Self.line(status, isOn: isOn, running: running))
              .font(Theme.ui(11))
              .foregroundStyle(isOn && !running && status?.lastError != nil ? Theme.red : Theme.textMuted)
              .lineLimit(1)
              .truncationMode(.tail)
          }
          Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(expanded ? "Expanded" : "Collapsed")
      Toggle(
        "\(StatusFeature.name) for \(project.name)",
        isOn: Binding(get: { isOn }, set: { model.setStatusOn($0, for: projectID) })
      )
      .labelsHidden()
      .toggleStyle(.switch)
      .controlSize(.mini)
    }
    if expanded {
      Group {
        StatusProjectControls(project: project, showSwitch: false)
        HStack {
          Button("Run Now") { model.runStatus(projectID) }
            .disabled(!isOn || running)
          if running { Button("Stop") { model.cancelStatus(projectID) } }
          Button("Clear Result") { model.clearStatusResult(projectID) }
            .disabled(!running && status?.lastRun == nil && status?.report == nil && status?.lastError == nil)
          Spacer()
        }
      }
      .padding(.leading, 20)
    }
  }

  static func line(_ s: ProjectStatus?, isOn: Bool, running: Bool, now: Date = Date()) -> String {
    if running { return "Running…" }
    if !isOn { return "Off" + (s?.report != nil ? " · last report kept" : "") }
    if let e = s?.lastError { return "Last run failed: \(e)" }
    guard let r = s?.report else {
      let result = s?.lastRun == nil ? "Not run yet" : "No report from the last run"
      return s?.settings != nil ? result + " · separate settings" : result
    }
    var parts = ["Updated \(StatusView.ago(r.generated, now: now))"]
    parts.append(r.outcomeLabel)
    if let c = r.coverage { parts.append(c) }
    if s?.settings != nil { parts.append("separate settings") }
    return parts.joined(separator: " · ")
  }
}

private struct StatusDefaultsAnchor: ViewModifier {
  let id: SettingID
  let isDefaults: Bool
  func body(content: Content) -> some View {
    if isDefaults { content.setting(id) } else { content }
  }
}

/// The fields shared by the defaults and a project's own settings.
struct StatusSettingsFields: View {
  @Environment(AppModel.self) private var model
  @Binding var settings: StatusSettings
  /// The defaults are what search finds; a project's own copy of a field is not.
  var isDefaults = false

  private var offer: AgentOffer? { model.statusOffers?.first { $0.id == settings.agent } }

  var body: some View {
    Picker(SettingID.statusSchedule.title, selection: $settings.intervalMinutes) {
      ForEach(Self.withCurrent(StatusSettings.intervalChoices, settings.intervalMinutes), id: \.self) {
        Text(StatusSettings.intervalLabel($0)).tag($0)
      }
    }
    .modifier(anchor(.statusSchedule))
    .onAppear { model.refreshStatusOffers() }
    Toggle(SettingID.statusOnlyActive.title, isOn: $settings.onlyWhenActive)
      .modifier(anchor(.statusOnlyActive))
      .disabled(settings.intervalMinutes == nil)
    // Clear model/effort only when the user picks a different agent; using onChange would
    // also fire after "Reset to Default" and wipe the defaults it just installed.
    Picker(
      "Agent",
      selection: Binding(
        get: { settings.agent },
        set: { new in
          guard new != settings.agent else { return }
          var updated = settings
          updated.agent = new
          updated.model = nil
          updated.effort = nil
          settings = updated
        })
    ) {
      ForEach(model.config.agents.filter(\.enabled)) { Text($0.name).tag($0.id) }
      if !model.config.agents.contains(where: { $0.enabled && $0.id == settings.agent }) {
        Text("\(model.agentName(settings.agent)) (off)").tag(settings.agent)
      }
    }
    .modifier(anchor(.statusAgent))
    if let warning = model.statusAgentWarning(settings) {
      Label(warning, systemImage: "exclamationmark.triangle.fill")
        .font(Theme.ui(11))
        .foregroundStyle(Theme.amber)
        .fixedSize(horizontal: false, vertical: true)
    }
    Picker("Model", selection: Binding(get: { settings.model }, set: selectModel)) {
      Text("Agent default").tag(String?.none)
      ForEach(modelChoices, id: \.self) { Text($0).tag(String?.some($0)) }
    }
    .modifier(anchor(.statusModel))
    Picker("Effort", selection: $settings.effort) {
      Text("Agent default").tag(String?.none)
      ForEach(effortChoices, id: \.self) { Text($0).tag(String?.some($0)) }
    }
    .modifier(anchor(.statusEffort))
    Picker("Threads per run", selection: $settings.maxThreads) {
      ForEach(Self.withCurrent(StatusSettings.maxThreadsChoices, settings.maxThreads), id: \.self) {
        Text("Up to \($0)").tag($0)
      }
    }
    .modifier(anchor(.statusThreads))
    .help("Threads waiting on a permission are picked first, then the most recent")
    Picker("Time limit", selection: $settings.timeoutMinutes) {
      ForEach(Self.withCurrent(StatusSettings.timeoutChoices, settings.timeoutMinutes), id: \.self) {
        Text("\($0) minute\($0 == 1 ? "" : "s")").tag($0)
      }
    }
    .modifier(anchor(.statusTimeLimit))
    .help("A run that takes longer is stopped and reported as failed")
    LabeledContent {
      Button("Reset") { settings = settings.resettingAgent() }
    } label: {
      SettingLabel("Reset the agent", "Back to \(StatusSettings.defaultAgentLabel).")
    }
  }

  private func anchor(_ id: SettingID) -> StatusDefaultsAnchor { StatusDefaultsAnchor(id: id, isDefaults: isDefaults) }

  /// A hand-edited value outside the presets stays selectable instead of showing blank.
  static func withCurrent<V: Hashable>(_ choices: [V], _ current: V) -> [V] {
    choices.contains(current) ? choices : choices + [current]
  }

  /// Models the agent would run as something else in read-only mode (Claude's Haiku) aren't
  /// offered: the run would be billed as the substitute while the label said otherwise.
  private var modelChoices: [String] {
    var list = (offer?.models.map(\.id) ?? []).filter { !StatusAgentCheck.isSubstituted($0, agent: settings.agent) }
    if settings.agent == "claude" { for m in ["sonnet", "opus"] where !list.contains(m) { list.append(m) } }
    if let m = settings.model, !list.contains(m) { list.insert(m, at: 0) }
    return list
  }

  /// Only an explicit model choice can invalidate the effort. A restored setting or a reset
  /// must survive an incomplete catalog, including when the agent chooses its default model.
  private func selectModel(_ modelID: String?) {
    var updated = settings
    guard updated.model != modelID else { return }
    updated.model = modelID
    if let modelID, let levels = offer?.effortsByModel[modelID], let effort = updated.effort, !levels.contains(effort) {
      updated.effort = nil
    }
    settings = updated
  }

  private var effortChoices: [String] {
    let choices: [String]
    if let modelID = settings.model, let levels = offer?.effortsByModel[modelID] {
      choices = levels
    } else {
      let known = offer?.allEfforts ?? []
      choices = known.isEmpty ? ["low", "medium", "high"] : known
    }
    return settings.effort.map { Self.withCurrent(choices, $0) } ?? choices
  }
}
