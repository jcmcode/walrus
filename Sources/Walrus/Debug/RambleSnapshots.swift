import SwiftUI
import WalrusCore

/// Ramble: empty state, a board mid-flight (proposed / running, multi-step tasks), the
/// task editor, and the sidebar rows. No agents run; planner replies are faked.
@MainActor enum RambleSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "walrus", path: "/tmp/walrus")
    r.model.projects = [project, Project(name: "website", path: "/tmp/website")]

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
    t1.dispatched = true
    var t2 = RambleTask(
      key: "onboarding", title: "Shorten onboarding and snapshot it",
      prompt: "**Goal**\nReduce onboarding to the steps needed to run a first prompt. Users drop off at the agent step.\n\n**Steps**\n1. Audit the current flow\n2. Cut it to the essentials\n3. Add snapshots for each remaining screen",
      agent: "claude", model: "opus", effort: "high", phase: "Onboarding",
      rationale: "Design-heavy, touches several views")
    t2.status = .started
    t2.dispatched = true
    var t3 = RambleTask(
      key: "voice", title: "Local Parakeet dictation for Ramble",
      prompt: "**Goal**\nDictate into the Ramble composer with NVIDIA Parakeet running locally on Apple silicon.\n\n**Steps**\n1. Spike: measure latency and memory\n2. Add a mic button that streams text into the composer",
      agent: "claude", model: "sonnet", effort: "medium", phase: "Voice", rationale: "Research first, then a small UI")
    t3.userEdited = true
    let t4 = RambleTask(
      key: "settings-tidy", title: "Tidy the Settings tabs",
      prompt: "**Goal**\nGroup related settings and fix inconsistent labels.", agent: "agy",
      model: "gemini-4-neon[context=300k,reasoning_effort=high]", effort: "high", phase: "Polish")

    // Running/finished cards need real threads to show live status.
    var th1 = ThreadInfo(
      projectID: project.id, agent: "codex", title: t1.title, cwd: "/tmp/walrus.worktrees/ramble__ci",
      branch: "ramble/cache-swiftpm-builds-a1b2c3", isWorktree: true)
    th1.rambleID = ramble.id
    var th2 = ThreadInfo(
      projectID: project.id, agent: "claude", title: t2.title, cwd: "/tmp/walrus.worktrees/ramble__onb",
      branch: "ramble/shorten-the-onboarding-9f8e7d", isWorktree: true)
    th2.rambleID = ramble.id
    t1.threadID = th1.id
    t2.threadID = th2.id
    ramble.tasks = [t4, t3, t1, t2]
    r.model.threads = [th1, th2]
    r.model.rambles = [ramble]

    let items: [ChatItem] = [
      ChatItem(kind: .user, text: "<user_ramble>\n\(rambleText)\n</user_ramble>", date: Date().addingTimeInterval(-600)),
      ChatItem(
        kind: .assistant,
        text:
          "I read three goals here: **shorter onboarding**, **faster CI**, and groundwork for **voice input**. Onboarding is one session with ordered steps (audit, cut, snapshot), and voice starts with a spike inside the same session as its UI.\n\n```walrus-plan\n{\"tasks\":[]}\n```"),
      ChatItem(kind: .user, text: "<user_ramble>\nalso the settings tabs are messy, tidy them\n</user_ramble>"),
      ChatItem(kind: .assistant, text: "Added a small independent task to tidy the Settings tabs; it runs alongside the others."),
    ]
    r.shot("ramble-board", CGSize(width: 1280, height: 800)) {
      RambleView(ramble: ramble, itemsOverride: items, busyOverride: false)
    }
    r.shot("ramble-board-tight-columns", CGSize(width: 1024, height: 700)) {
      RambleView(ramble: ramble, itemsOverride: items, busyOverride: false)
    }
    r.shot("ramble-board-single-column", CGSize(width: 840, height: 800)) {
      RambleView(ramble: ramble, itemsOverride: items, busyOverride: false)
    }
    r.shot("ramble-board-compact", CGSize(width: 480, height: 700)) {
      RambleView(ramble: ramble, itemsOverride: items, busyOverride: false)
    }
    var drafting = ramble
    drafting.draft = "Keep the existing keyboard shortcuts."
    r.shot("ramble-conversation-compact", CGSize(width: 480, height: 560)) {
      RambleView(ramble: drafting, itemsOverride: items, busyOverride: false)
    }
    var planning = Ramble(projectID: project.id)
    planning.entries = [RambleEntry(text: "make CI faster")]
    r.shot("ramble-busy", CGSize(width: 1180, height: 520)) {
      RambleView(ramble: planning, itemsOverride: Array(items.prefix(1)), busyOverride: true)
    }
    r.shot("ramble-editor", CGSize(width: 820, height: 600)) {
      RambleTaskEditor(ramble: ramble, task: t3, number: 2)
    }
    r.shot("ramble-sidebar", CGSize(width: 260, height: 90)) {
      RambleSidebarSection(project: project).padding(8).frame(maxHeight: .infinity, alignment: .top)
    }
  }
}
