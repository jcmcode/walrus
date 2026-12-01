import SwiftUI
import WalrusCore

/// Ramble: empty state, a board mid-flight (proposed / queued / running / done), the
/// task editor, and the sidebar rows. No agents run; planner replies are faked.
@MainActor enum RambleSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "walrus", path: "/tmp/walrus")
    r.model.projects = [project]

    let empty = Ramble(projectID: project.id)
    r.shot("ramble-empty", CGSize(width: 1180, height: 720)) {
      RambleView(ramble: empty, itemsOverride: [], busyOverride: false)
    }

    var ramble = Ramble(projectID: project.id, title: "Voice notes & onboarding")
    let rambleText =
      "ok so the onboarding is way too long, people bail at the agent step. also want a voice mode eventually, parakeet maybe. "
      + "CI is slow, like 9 minutes. rule: never touch the release workflow without [skip release]. and 2 space indent always."
    ramble.entries = [RambleEntry(text: rambleText, date: Date().addingTimeInterval(-600))]
    ramble.summary =
      "Three goals: shorten onboarding, speed up CI, and lay groundwork for voice input. Global rules: 2-space indentation; any change to the release workflow needs [skip release]. Open question: which onboarding steps can be deferred?"
    var t1 = RambleTask(
      key: "ci-cache", title: "Cache SwiftPM builds in CI",
      prompt: "**Goal**\nCut CI from ~9 minutes by caching `.build` and resolved packages.\n\n**Requirements**\n- Never change release.yml without `[skip release]`",
      agent: "codex", model: "gpt-5.1-codex", effort: "low", phase: "Foundation",
      rationale: "Mechanical YAML change")
    t1.status = .started
    t1.completed = true
    t1.dispatched = true
    var t2 = RambleTask(
      key: "onboarding-audit", title: "Shorten the onboarding flow",
      prompt: "**Goal**\nReduce onboarding to the steps needed to run a first prompt. Users drop off at the agent step.",
      agent: "claude", model: "opus", effort: "high", phase: "Onboarding",
      rationale: "Design-heavy, touches several views")
    t2.status = .started
    t2.dispatched = true
    var t3 = RambleTask(
      key: "onboarding-tests", title: "Snapshot the new onboarding screens",
      prompt: "**Goal**\nAdd snapshot coverage for each onboarding step.", agent: "claude", model: "sonnet",
      effort: "medium", dependsOn: ["onboarding-audit"], phase: "Onboarding")
    t3.status = .queued
    var t4 = RambleTask(
      key: "voice-spike", title: "Spike: local Parakeet transcription",
      prompt: "**Goal**\nEvaluate running NVIDIA Parakeet locally on Apple silicon for dictation into the composer. Report latency and memory; no UI yet.",
      agent: "claude", model: "sonnet", effort: "medium", phase: "Voice", rationale: "Research spike")
    t4.userEdited = true
    let t5 = RambleTask(
      key: "voice-button", title: "Add a dictation button to the ramble composer",
      prompt: "**Goal**\nA mic button that streams transcription into the ramble text editor.", agent: "agy",
      effort: "low", dependsOn: ["voice-spike"], phase: "Voice")
    ramble.tasks = [t1, t2, t3, t4, t5]

    // Running/finished cards need real threads to show live status.
    var th1 = ThreadInfo(
      projectID: project.id, agent: "codex", title: t1.title, cwd: "/tmp/walrus.worktrees/ramble__ci",
      branch: "ramble/cache-swiftpm-builds-a1b2c3", isWorktree: true)
    th1.rambleID = ramble.id
    var th2 = ThreadInfo(
      projectID: project.id, agent: "claude", title: t2.title, cwd: "/tmp/walrus.worktrees/ramble__onb",
      branch: "ramble/shorten-the-onboarding-9f8e7d", isWorktree: true)
    th2.rambleID = ramble.id
    ramble.tasks[0].threadID = th1.id
    ramble.tasks[1].threadID = th2.id
    r.model.threads = [th1, th2]
    r.model.rambles = [ramble]

    let items: [ChatItem] = [
      ChatItem(kind: .user, text: "<user_ramble>\n\(rambleText)\n</user_ramble>", date: Date().addingTimeInterval(-600)),
      ChatItem(
        kind: .assistant,
        text:
          "I read three goals here: **shorter onboarding**, **faster CI**, and groundwork for **voice input**. I split onboarding into a redesign and a follow-up test task that waits for it, and kept voice as a spike before any UI.\n\n```walrus-plan\n{\"tasks\":[]}\n```"),
      ChatItem(kind: .user, text: "<user_ramble>\nmake the voice spike its own thing, don't block on onboarding\n</user_ramble>"),
      ChatItem(kind: .assistant, text: "Done: the voice spike has no dependencies, and the dictation button waits only for it."),
    ]
    r.shot("ramble-board", CGSize(width: 1280, height: 800)) {
      RambleView(ramble: ramble, itemsOverride: items, busyOverride: false)
    }
    r.shot("ramble-busy", CGSize(width: 1180, height: 520)) {
      RambleView(ramble: empty, itemsOverride: Array(items.prefix(1)), busyOverride: true)
    }
    r.shot("ramble-editor", CGSize(width: 820, height: 600)) {
      RambleTaskEditor(ramble: ramble, task: ramble.tasks[3], numbers: ["ci-cache": 1, "onboarding-audit": 2, "onboarding-tests": 3, "voice-spike": 4, "voice-button": 5])
    }
    r.shot("ramble-sidebar", CGSize(width: 260, height: 90)) {
      RambleSidebarSection(project: project).padding(8).frame(maxHeight: .infinity, alignment: .top)
    }
  }
}
