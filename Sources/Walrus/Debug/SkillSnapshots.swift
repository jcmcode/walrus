import SwiftUI
import WalrusCore

@MainActor enum SkillSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let fm = FileManager.default
    let dir = Snapshots.tempDirectory("skills-snapshot")
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "atlas", path: "/tmp/atlas")
    let other = Project(name: "maps", path: "/tmp/maps")
    model.projects = [project, other]
    model.showsThreadList = false
    let shots = Snapshots.Renderer(dir: r.dir, model: model)
    let narrow = Theme.sidebarWidthRange.lowerBound
    func sidebar(_ name: String, height: CGFloat, width: CGFloat = Theme.sidebarDefaultWidth) {
      shots.shot("skills-\(name)", CGSize(width: width, height: height)) { SidebarView(allProjectsOverride: false) }
    }
    model.projectSkills.previewOpen = true
    sidebar("empty", height: 382, width: narrow)
    do {
      let url = dir.appendingPathComponent("check-layout")
      try fm.createDirectory(at: url.appendingPathComponent("scripts"), withIntermediateDirectories: true)
      let script = url.appendingPathComponent("scripts/check.sh")
      try Data("#!/bin/sh\ntrue".utf8).write(to: script)
      chmod(script.path, 0o755)
      let info = "Check layout changes against the reference screenshots."
      try Data("---\nname: check-layout\ndescription: \(info)\n---\nCompare layouts.".utf8)
        .write(to: url.appendingPathComponent("SKILL.md"))
      let item = try SkillImport(url: url)
      var delivered = false
      let events = SkillEvents(url) { delivered = true }
      try Data("#!/bin/sh\ntrue\n".utf8).write(to: script, options: .atomic)
      withExtendedLifetime(events) { _ = Snapshots.wait(upTo: 5, step: 0.02) { delivered } }
      Snapshots.pass(delivered, "Skills recursive file change")
      shots.shot("skills-review", CGSize(width: 464, height: 305)) {
        SkillReview(project: project, item: item)
      }
      let loose = dir.appendingPathComponent("instructions.md")
      try Data("---\nname: Check Layout\ndescription: Quick check\n---\nInspect".utf8).write(to: loose)
      let fix = try SkillImport(url: loose)
      shots.shot("skills-suggestion", CGSize(width: 464, height: 344)) {
        SkillReview(project: project, item: fix)
      }
      var row = SkillRow(item.name, url: url, summary: info, hash: "a", scope: SkillScope(projects: [project.id]))
      row.issues = [SkillIssue("/tmp/atlas", "Edited copy", edit: "b")]
      model.projectSkills.rows[project.id] = [
        row,
        SkillRow("publish-docs", url: dir.appendingPathComponent("publish-docs"), hash: "c"),
        SkillRow("review", url: dir.appendingPathComponent("review"), hash: "d", scope: SkillScope(all: true)),
        SkillRow("team-style", url: dir.appendingPathComponent("team-style"), source: "Project · .agents"),
        SkillRow("writing", url: dir.appendingPathComponent("writing"), source: "Home · .claude")
      ]
      sidebar("list", height: 608)
      sidebar("list-full", height: 710)
      sidebar("narrow", height: 708, width: narrow)
      let chosen = row
      row.issues = [SkillIssue("/tmp/atlas", "Edited copy that Git doesn’t ignore", edit: "b")]
      model.projectSkills.rows[project.id] = [row]
      sidebar("shown", height: 560, width: narrow)
      row.issues = [SkillIssue("/tmp/atlas", "An existing skill takes precedence. Its files match, but Walrus can’t tell whether it put them there. Delete that folder to use Walrus’s copy. Walrus pauses this name across the repository.")]
      model.projectSkills.rows[project.id] = [row]
      sidebar("left", height: 560, width: narrow)
      row.issues = [SkillIssue("/tmp/atlas", "Saved files from this skill", output: true)]
      model.projectSkills.rows[project.id] = [row]
      sidebar("output", height: 450)
      shots.shot("skills-projects", CGSize(width: 400, height: 254)) { SkillChooser(row: chosen).fixedSize() }
      model.projectSkills.previewOpen = false
      model.projectSkills.warnings[project.id] = "Start a new chat to use updated skills."
      sidebar("warning", height: 390, width: narrow)
      model.projects = [project, Project(name: "docs", path: project.path + "/docs")]
      shots.shot("skills-nested", CGSize(width: 400, height: 350)) { SkillChooser(row: chosen).fixedSize() }
      model.projectSkills.previewOpen = true
      model.projectSkills.warnings = [:]
      row = SkillRow(item.name, url: url, summary: info, hash: "a", scope: SkillScope())
      row.issues = [SkillIssue(url.path, "Saved edited copy", edit: "a", output: true)]
      model.projectSkills.rows[project.id] = [row]
      sidebar("saved-edit", height: 560)
      Snapshots.pass(model.projectSkills.store == nil && model.subagentCoordinator.skillStore == nil, "Skills snapshot isolation")
    } catch { Snapshots.record("FAIL Skills preview: \(error)") }
    quitWhileScanning(model, in: dir)
    model.store.flush()
  }

  /// Confirms a removal while Git holds up a scan, then quits. The removal has to be on disk by
  /// then, and quitting must not have waited for Git.
  private static func quitWhileScanning(_ model: AppModel, in dir: URL) {
    let fm = FileManager.default
    let repo = dir.appendingPathComponent("repo"), pipe = dir.appendingPathComponent("pipe")
    func git(_ args: String...) { _ = Shell.run(["git", "-C", repo.path] + args) }
    func wait(_ seconds: TimeInterval, _ done: () -> Bool) -> Bool {
      Snapshots.wait(upTo: seconds, step: 0.02, until: done)
    }
    do {
      try fm.createDirectory(at: repo, withIntermediateDirectories: true)
      git("init", "-q")
      let skills = ProjectSkills(directory: dir.appendingPathComponent("support"), home: dir.path)
      guard let store = skills.store else { throw SkillProblem("no store") }
      try store.prepare()
      let project = Project(name: "repo", path: repo.path)
      model.projects = [project]
      let file = dir.appendingPathComponent("demo.md")
      try Data("---\nname: demo\ndescription: Test\n---\nTest".utf8).write(to: file)
      try store.add(SkillImport(url: file), to: project.id)
      skills.start(model, complete: true)
      guard wait(10, { !skills.busy && skills.rows[project.id]?.isEmpty == false }),
        let row = skills.rows[project.id]?.first(where: { $0.source == nil }) else { throw SkillProblem("no row") }
      // Git blocks reading its settings from a pipe nobody writes to.
      git("config", "include.path", pipe.path)
      mkfifo(pipe.path, 0o600)
      skills.refresh()
      _ = wait(0.3) { false }
      let scanning = skills.busy
      skills.perform { try $0.choose(row, scope: nil) }
      let start = Date()
      skills.finishChanges()
      let took = Date().timeIntervalSince(start)
      let saved = !fm.fileExists(atPath: store.library.appendingPathComponent("demo").path)
      let result = "Skills removal kept when quitting during a scan"
      Snapshots.pass(scanning && saved && skills.busy && took < 1, result,
        else: "\(result): scanning \(scanning), saved \(saved), \(took)s")
      // The scan still held up here knows nothing about a change that fails meanwhile.
      skills.perform { _ in throw SkillProblem("The copy changed.") }
      _ = wait(5) { skills.error != nil }
      let duringScan = skills.busy
      try? fm.removeItem(at: repo.appendingPathComponent(".git/config"))
      _ = wait(20) {
        let fd = open(pipe.path, O_WRONLY | O_NONBLOCK)
        if fd >= 0 { close(fd) }
        return !skills.busy
      }
      Snapshots.pass(skills.rows[project.id]?.contains(where: { $0.source == nil }) != true && !skills.busy,
        "Skills list after the removal")
      let kept = skills.error == "The copy changed."
      skills.perform { _ in }
      _ = wait(20) { !skills.busy }
      Snapshots.pass(duringScan && kept && skills.error == nil, "Skills error kept until the next change",
        else: "Skills error: during a scan \(duringScan), kept \(kept), then \(skills.error ?? "none")")
    } catch { Snapshots.record("FAIL Skills quit check: \(error.localizedDescription)") }
  }
}
