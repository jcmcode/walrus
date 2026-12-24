import SwiftUI
import WalrusCore

@MainActor enum SkillSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("walrus-skills-snapshot-\(UUID())")
    defer { try? fm.removeItem(at: dir) }
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "atlas", path: "/tmp/atlas")
    let other = Project(name: "maps", path: "/tmp/maps")
    model.projects = [project, other]
    model.showsThreadList = false
    let shots = Snapshots.Renderer(dir: r.dir, model: model)
    model.projectSkills.previewOpen = true
    shots.shot("skills-empty", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 382)) {
      SidebarView(allProjectsOverride: false)
    }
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
      let deadline = Date().addingTimeInterval(5)
      withExtendedLifetime(events) {
        while !delivered && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
      }
      if delivered { print("PASS Skills recursive file change") }
      else { Snapshots.record("FAIL Skills recursive file change") }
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
      shots.shot("skills-list", CGSize(width: Theme.sidebarDefaultWidth, height: 608)) {
        SidebarView(allProjectsOverride: false)
      }
      shots.shot("skills-list-full", CGSize(width: Theme.sidebarDefaultWidth, height: 710)) {
        SidebarView(allProjectsOverride: false)
      }
      shots.shot("skills-narrow", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 708)) {
        SidebarView(allProjectsOverride: false)
      }
      let chosen = row
      row.issues = [SkillIssue("/tmp/atlas", "Saved files from this skill", output: true)]
      model.projectSkills.rows[project.id] = [row]
      shots.shot("skills-output", CGSize(width: Theme.sidebarDefaultWidth, height: 450)) {
        SidebarView(allProjectsOverride: false)
      }
      shots.shot("skills-projects", CGSize(width: 400, height: 254)) { SkillChooser(row: chosen).fixedSize() }
      model.projectSkills.previewOpen = false
      model.projectSkills.warnings[project.id] = "Start a new chat to use updated skills."
      shots.shot("skills-warning", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 390)) {
        SidebarView(allProjectsOverride: false)
      }
      model.projects = [project, Project(name: "docs", path: project.path + "/docs")]
      shots.shot("skills-nested", CGSize(width: 400, height: 350)) { SkillChooser(row: chosen).fixedSize() }
      model.projectSkills.previewOpen = true
      model.projectSkills.warnings = [:]
      row = SkillRow(item.name, url: url, summary: info, hash: "a", scope: SkillScope())
      row.issues = [SkillIssue(url.path, "Saved edited copy", edit: "a", output: true)]
      model.projectSkills.rows[project.id] = [row]
      shots.shot("skills-saved-edit", CGSize(width: Theme.sidebarDefaultWidth, height: 560)) {
        SidebarView(allProjectsOverride: false)
      }
      if model.projectSkills.store == nil && model.subagentCoordinator.skillStore == nil {
        print("PASS Skills snapshot isolation")
      } else { Snapshots.record("FAIL Skills snapshot isolation") }
    } catch { Snapshots.record("FAIL Skills preview: \(error)") }
    model.store.flush()
  }
}
