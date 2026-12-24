import Foundation
import WalrusCore

func unifiedChatTests(_ t: T) throws {
  let claude = AgentOffer(
    id: "claude", name: "Claude",
    models: [SessionChoice(id: "opus", name: "Opus"), SessionChoice(id: "sonnet", name: "Sonnet")],
    effortsByModel: ["opus": ["low", "high", "max"], "sonnet": ["low", "high"]])
  let agents: [(id: String, name: String)] = [("claude", "Claude"), ("codex", "Codex")]

  // Every agent is listed in order; one never run gets a single default entry.
  let groups = UnifiedModelCatalog.groups(agents: agents, offers: [claude])
  t.eq(groups.map(\.agent), ["claude", "codex"])
  t.eq(groups[0].entries.map(\.model), ["opus", "sonnet"])
  t.eq(groups[0].entries.map(\.agentName), ["Claude", "Claude"])
  t.eq(groups[1].entries.count, 1)
  t.eq(groups[1].entries[0].model, nil)
  t.eq(groups[1].entries[0].name, UnifiedModelCatalog.defaultModelName)
  t.expect(groups[0].entries[0].id != groups[1].entries[0].id, "entry ids are unique across agents")

  // A live session's list wins for its own agent, duplicates dropped.
  let live = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude],
    liveSession: .init(
      agent: "codex", models: [SessionChoice(id: "gpt", name: "GPT"), SessionChoice(id: "gpt", name: "GPT again")]))
  t.eq(live[1].entries.map(\.model), ["gpt"])
  t.eq(live[0].entries.map(\.model), ["opus", "sonnet"])

  t.eq(UnifiedModelCatalog.modelName("sonnet", agent: "claude", in: groups), "Sonnet")
  t.eq(UnifiedModelCatalog.modelName(nil, agent: "claude", in: groups), UnifiedModelCatalog.defaultModelName)
  t.eq(UnifiedModelCatalog.modelName("mystery", agent: "claude", in: groups), "mystery")

  // In a running thread: same agent switches model, another agent switches the thread over.
  let sonnet = groups[0].entries[1]
  t.eq(UnifiedModelCatalog.action(for: sonnet, threadAgent: "claude", currentModel: "opus"), .setModel("sonnet"))
  t.eq(UnifiedModelCatalog.action(for: sonnet, threadAgent: "claude", currentModel: "sonnet"), .none)
  t.eq(UnifiedModelCatalog.action(for: groups[1].entries[0], threadAgent: "claude", currentModel: "opus"),
       .switchAgent(agent: "codex", model: nil))
  t.eq(UnifiedModelCatalog.action(for: live[1].entries[0], threadAgent: "claude", currentModel: "opus"),
       .switchAgent(agent: "codex", model: "gpt"))

  // New chat: effort the new model lacks falls back; another agent's picks reset.
  let picked = UnifiedModelCatalog.launch(
    choosing: sonnet, from: ThreadLaunchOptions(model: "opus", effort: "max"), offer: claude)
  t.eq(picked, ThreadLaunchOptions(model: "sonnet"))
  let kept = UnifiedModelCatalog.launch(
    choosing: groups[0].entries[0], from: ThreadLaunchOptions(model: "sonnet", effort: "high"), offer: claude)
  t.eq(kept, ThreadLaunchOptions(model: "opus", effort: "high"))
  t.eq(UnifiedModelCatalog.launch(
    choosing: groups[1].entries[0], from: ThreadLaunchOptions(model: "opus", effort: "max"), offer: nil),
    ThreadLaunchOptions())

  // Duplicate agents keep first; empty and duplicate model ids are dropped.
  let dirtyOffer = AgentOffer(
    id: "claude", name: "Claude",
    models: [
      SessionChoice(id: "", name: "Empty"),
      SessionChoice(id: "opus", name: "Opus"),
      SessionChoice(id: "opus", name: "Opus dup"),
      SessionChoice(id: "sonnet", name: "Sonnet"),
    ])
  let emptyOnlyOffer = AgentOffer(
    id: "codex", name: "Codex", models: [SessionChoice(id: "", name: "Blank")])
  let deduped = UnifiedModelCatalog.groups(
    agents: [("claude", "Claude"), ("codex", "Codex"), ("claude", "Claude Shadow")],
    offers: [dirtyOffer, emptyOnlyOffer])
  t.eq(deduped.map(\.agent), ["claude", "codex"])
  t.eq(deduped.map(\.name), ["Claude", "Codex"])
  t.eq(deduped[0].entries.map(\.model), ["opus", "sonnet"])
  t.eq(deduped[0].entries.map(\.name), ["Opus", "Sonnet"])
  t.eq(deduped[1].entries.map(\.model), [nil])
  t.eq(deduped[1].entries.map(\.name), [UnifiedModelCatalog.defaultModelName])

  // Empty live models: connected sessions are authoritative (never show stale offers),
  // while disconnected sessions fall back to cached offers until setup arrives.
  let liveEmptyConnected = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude], liveSession: .init(agent: "claude", models: []))
  t.eq(liveEmptyConnected[0].entries.map(\.model), [nil])
  let liveBlankConnected = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude], liveSession: .init(agent: "claude", models: [SessionChoice(id: "", name: "Blank")]))
  t.eq(liveBlankConnected[0].entries.map(\.model), [nil])
  let liveEmptyConnecting = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude],
    liveSession: .init(agent: "claude", models: [], isConnected: false))
  t.eq(liveEmptyConnecting[0].entries.map(\.model), ["opus", "sonnet"])
  let liveNonEmptyConnecting = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude],
    liveSession: .init(agent: "claude", models: [SessionChoice(id: "sonnet", name: "Sonnet")], isConnected: false))
  t.eq(liveNonEmptyConnecting[0].entries.map(\.model), ["sonnet"])

  // Live agent missing from `agents` still gets a group (defaulting its display name to the id).
  let missingDefaultName = UnifiedModelCatalog.groups(
    agents: [("codex", "Codex")], offers: [claude],
    liveSession: .init(agent: "claude", models: [SessionChoice(id: "opus", name: "Opus")]))
  t.eq(missingDefaultName.map(\.agent), ["codex", "claude"])
  t.eq(missingDefaultName[1].name, "claude")
  t.eq(missingDefaultName[1].entries.map(\.agentName), ["claude"])
  t.eq(missingDefaultName[1].entries.map(\.model), ["opus"])
  let missingNamed = UnifiedModelCatalog.groups(
    agents: [("codex", "Codex")], offers: [claude],
    liveSession: .init(agent: "claude", agentName: "Claude", models: [], isConnected: false))
  t.eq(missingNamed.map(\.agent), ["codex", "claude"])
  t.eq(missingNamed[1].name, "Claude")
  t.eq(missingNamed[1].entries.map(\.model), ["opus", "sonnet"])

  // Active model missing from the live session's list still gets a checked entry.
  let withMissingCurrent = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude],
    liveSession: .init(
      agent: "claude", models: [SessionChoice(id: "opus", name: "Opus")],
      isConnected: true, currentModel: "claude-legacy"))
  t.eq(withMissingCurrent[0].entries.map(\.model), ["claude-legacy", "opus"])
  t.expect(
    UnifiedModelCatalog.isSelected(withMissingCurrent[0].entries[0], agent: "claude", model: "claude-legacy"),
    "missing current model renders as selected")
  t.eq(UnifiedModelCatalog.modelName("claude-legacy", agent: "claude", in: withMissingCurrent), "claude-legacy")
  t.eq(
    UnifiedModelCatalog.action(
      for: withMissingCurrent[0].entries[0], threadAgent: "claude", currentModel: "claude-legacy"),
    .none)
  // When the live list omits a model that cached offers still know, reuse the offer's display name.
  let withOfferNamedCurrent = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude],
    liveSession: .init(agent: "claude", models: [], isConnected: true, currentModel: "sonnet"))
  t.eq(withOfferNamedCurrent[0].entries.map(\.model), ["sonnet"])
  t.eq(withOfferNamedCurrent[0].entries.map(\.name), ["Sonnet"])
  // Already-listed current model is not duplicated.
  let withKnownCurrent = UnifiedModelCatalog.groups(
    agents: agents, offers: [claude],
    liveSession: .init(
      agent: "claude", models: [SessionChoice(id: "opus", name: "Opus"), SessionChoice(id: "sonnet", name: "Sonnet")],
      isConnected: true, currentModel: "sonnet"))
  t.eq(withKnownCurrent[0].entries.map(\.model), ["opus", "sonnet"])

  // Two agents advertising the same model id stay distinct everywhere.
  let sharedModel = "claude-opus-4-6"
  let agy = AgentOffer(
    id: "agy", name: "Antigravity",
    models: [SessionChoice(id: sharedModel, name: "Claude Opus 4.6 (agy)")])
  let claudeShared = AgentOffer(
    id: "claude", name: "Claude",
    models: [SessionChoice(id: sharedModel, name: "Opus 4.6")])
  let sharedGroups = UnifiedModelCatalog.groups(
    agents: [("claude", "Claude"), ("agy", "Antigravity")], offers: [claudeShared, agy])
  let claudeEntry = sharedGroups[0].entries[0]
  let agyEntry = sharedGroups[1].entries[0]
  t.expect(claudeEntry.id != agyEntry.id, "identical model ids under different agents get distinct entry ids")
  t.eq(UnifiedModelCatalog.modelName(sharedModel, agent: "claude", in: sharedGroups), "Opus 4.6")
  t.eq(UnifiedModelCatalog.modelName(sharedModel, agent: "agy", in: sharedGroups), "Claude Opus 4.6 (agy)")
  t.expect(UnifiedModelCatalog.isSelected(claudeEntry, agent: "claude", model: sharedModel), "own agent entry selected")
  t.expect(!UnifiedModelCatalog.isSelected(agyEntry, agent: "claude", model: sharedModel), "other agent entry not selected")
  t.eq(
    UnifiedModelCatalog.action(for: agyEntry, threadAgent: "claude", currentModel: sharedModel),
    .switchAgent(agent: "agy", model: sharedModel))

  // A nil model entry on the same running thread is a no-op (ACP has no unset-model call).
  let claudeNilEntry = UnifiedModelCatalog.Entry(
    agent: "claude", agentName: "Claude", model: nil, name: UnifiedModelCatalog.defaultModelName)
  t.eq(UnifiedModelCatalog.action(for: claudeNilEntry, threadAgent: "claude", currentModel: "opus"), .none)
  t.eq(UnifiedModelCatalog.action(for: claudeNilEntry, threadAgent: "claude", currentModel: nil), .none)

  // Default-entry behavior: new-chat picker adds a leading default entry, folding an
  // advertised "default" model id instead of listing two defaults.
  let claudeWithDefault = AgentOffer(
    id: "claude", name: "Claude",
    models: [
      SessionChoice(id: "opus", name: "Opus"),
      SessionChoice(id: "default", name: "Default (recommended)", detail: "Opus"),
      SessionChoice(id: "sonnet", name: "Sonnet"),
    ])
  let codexOffer = AgentOffer(
    id: "codex", name: "Codex",
    models: [SessionChoice(id: "gpt", name: "GPT")],
    effortsByModel: ["gpt": ["low", "high"]],
    modes: [SessionChoice(id: "auto", name: "Auto"), SessionChoice(id: "read-only", name: "Read Only")])
  let newChatGroups = UnifiedModelCatalog.groups(
    agents: [("claude", "Claude"), ("codex", "Codex"), ("grok", "Grok")],
    offers: [claudeWithDefault, codexOffer],
    includeDefault: true)
  t.eq(newChatGroups[0].entries.map(\.model), [nil, "opus", "sonnet"])
  t.eq(newChatGroups[0].entries[0].name, "Default (recommended)")
  t.eq(newChatGroups[0].entries[0].detail, "Opus")
  t.eq(newChatGroups[1].entries.map(\.model), [nil, "gpt"])
  t.eq(newChatGroups[1].entries[0].name, UnifiedModelCatalog.defaultModelName)
  t.eq(newChatGroups[2].entries.map(\.model), [nil])
  t.eq(UnifiedModelCatalog.modelName(nil, agent: "claude", in: newChatGroups), "Default (recommended)")
  t.eq(UnifiedModelCatalog.modelName("default", agent: "claude", in: newChatGroups), "Default (recommended)")
  t.eq(UnifiedModelCatalog.modelName(nil, agent: "codex", in: newChatGroups), UnifiedModelCatalog.defaultModelName)
  t.eq(UnifiedModelCatalog.modelName("default", agent: "codex", in: newChatGroups), UnifiedModelCatalog.defaultModelName)
  t.expect(
    UnifiedModelCatalog.isSelected(newChatGroups[0].entries[0], agent: "claude", model: nil),
    "folded default matches nil")
  t.expect(
    UnifiedModelCatalog.isSelected(newChatGroups[0].entries[0], agent: "claude", model: "default"),
    "folded default matches \"default\"")
  // In a running thread (`includeDefault: false`), an advertised "default" keeps its id so
  // switching back to it sends setModel("default"), while nil still reads as that entry.
  let threadWithDefault = UnifiedModelCatalog.groups(
    agents: [("claude", "Claude")], offers: [claudeWithDefault])
  t.eq(threadWithDefault[0].entries.map(\.model), ["opus", "default", "sonnet"])
  t.eq(
    UnifiedModelCatalog.action(for: threadWithDefault[0].entries[1], threadAgent: "claude", currentModel: "opus"),
    .setModel("default"))
  t.eq(
    UnifiedModelCatalog.action(for: threadWithDefault[0].entries[1], threadAgent: "claude", currentModel: "default"),
    .none)
  t.eq(UnifiedModelCatalog.modelName(nil, agent: "claude", in: threadWithDefault), "Default (recommended)")
  t.expect(
    UnifiedModelCatalog.isSelected(threadWithDefault[0].entries[1], agent: "claude", model: nil),
    "advertised \"default\" matches unset model in a running thread")

  // `launch`: preserves/drops mode, respects effortsWithoutModel, and never leaks across agents.
  let claudeWithModes = AgentOffer(
    id: "claude", name: "Claude",
    models: claude.models,
    effortsByModel: claude.effortsByModel,
    modes: [SessionChoice(id: "auto", name: "Auto"), SessionChoice(id: "plan", name: "Plan")])
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: sonnet, from: ThreadLaunchOptions(model: "opus", mode: "plan", effort: "high"),
      fromAgent: "claude", offer: claudeWithModes),
    ThreadLaunchOptions(model: "sonnet", mode: "plan", effort: "high"))
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: sonnet, from: ThreadLaunchOptions(model: "opus", mode: "read-only", effort: "max"),
      fromAgent: "claude", offer: claudeWithModes),
    ThreadLaunchOptions(model: "sonnet"))
  // Cross-agent switch drops mode and effort even when the target agent shares those exact ids.
  let codexGpt = UnifiedModelCatalog.Entry(agent: "codex", agentName: "Codex", model: "gpt", name: "GPT")
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: codexGpt, from: ThreadLaunchOptions(model: "opus", mode: "auto", effort: "high"),
      fromAgent: "claude", offer: codexOffer),
    ThreadLaunchOptions(model: "gpt"))
  // Passing another agent's offer never validates this agent's picks.
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: codexGpt, from: ThreadLaunchOptions(model: "gpt", mode: "auto", effort: "high"),
      fromAgent: "codex", offer: claudeWithModes),
    ThreadLaunchOptions())
  // Agent with effortsWithoutModel keeps valid effort and drops unsupported effort on same agent,
  // and drops everything when switching from another agent.
  let modelFree = AgentOffer(
    id: "grok", name: "Grok", models: [], effortsWithoutModel: ["low", "high"],
    modes: [SessionChoice(id: "auto", name: "Auto")])
  let grokDefault = UnifiedModelCatalog.Entry(
    agent: "grok", agentName: "Grok", model: nil, name: UnifiedModelCatalog.defaultModelName)
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: grokDefault, from: ThreadLaunchOptions(mode: "auto", effort: "high"),
      fromAgent: "grok", offer: modelFree),
    ThreadLaunchOptions(mode: "auto", effort: "high"))
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: grokDefault, from: ThreadLaunchOptions(mode: "auto", effort: "max"),
      fromAgent: "grok", offer: modelFree),
    ThreadLaunchOptions(mode: "auto"))
  t.eq(
    UnifiedModelCatalog.launch(
      choosing: grokDefault, from: ThreadLaunchOptions(mode: "auto", effort: "high"),
      fromAgent: "claude", offer: modelFree),
    ThreadLaunchOptions())

  // New sessions are unified chats unless saved otherwise; unified chats start in a
  // worktree by default; a garbled value doesn't fail the config.
  let plain = try JSONDecoder().decode(WalrusConfig.self, from: Data("{}".utf8))
  t.eq(plain.unifiedByDefault, true)
  t.eq(plain.unifiedWorktreeByDefault, true)
  let on = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"unifiedByDefault":true,"unifiedWorktreeByDefault":false}"#.utf8))
  t.eq(on.unifiedByDefault, true)
  t.eq(on.unifiedWorktreeByDefault, false)
  let garbled = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"unifiedByDefault":"yes","unifiedWorktreeByDefault":3}"#.utf8))
  t.eq(garbled.unifiedByDefault, true)
  // Someone who picked agent sessions keeps them.
  let off = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"unifiedByDefault":false}"#.utf8))
  t.eq(off.unifiedByDefault, false)
  t.eq(garbled.unifiedWorktreeByDefault, true)
  let round = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(on))
  t.eq(round.unifiedByDefault, true)
  t.eq(round.unifiedWorktreeByDefault, false)

}

/// Each thread keeps its own kind: unified chats are listed on their project, like pins.
func unifiedThreadsTests(_ t: T) throws {
  var project = Project(name: "p", path: "/tmp/p")
  let chat = ThreadInfo(projectID: project.id, agent: "claude", cwd: "/tmp/p")
  var sub = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/tmp/p")
  sub.parentThreadID = chat.id
  let elsewhere = ThreadInfo(projectID: UUID(), agent: "claude", cwd: "/tmp/q")

  t.expect(!project.isUnified(chat.id), "threads are agent sessions until marked")
  t.expect(project.setUnified(chat, true))
  t.expect(project.isUnified(chat.id))
  t.expect(!project.setUnified(chat, true), "marking twice changes nothing")
  t.expect(!project.setUnified(sub, true), "a subagent stays an agent session")
  t.expect(!project.setUnified(elsewhere, true), "another project's thread isn't listed here")
  t.eq(project.unifiedThreads, [chat.id])

  // Round trip, and an older or damaged index still loads.
  let data = try JSONEncoder().encode(project)
  t.eq(try JSONDecoder().decode(Project.self, from: data).unifiedThreads, [chat.id])
  let old = try JSONDecoder().decode(
    Project.self, from: Data(#"{"id":"\#(project.id.uuidString)","name":"p","path":"/tmp/p"}"#.utf8))
  t.eq(old.unifiedThreads, nil)
  let bad = try JSONDecoder().decode(
    Project.self, from: Data(#"{"id":"\#(project.id.uuidString)","name":"p","path":"/tmp/p","unifiedThreads":7}"#.utf8))
  t.eq(bad.unifiedThreads, nil)

  t.expect(project.setUnified(chat, false))
  t.eq(project.unifiedThreads, nil)
  project.setUnified(chat, true)
  project.forgetUnified([chat.id])
  t.eq(project.unifiedThreads, nil)  // a deleted thread is forgotten
}

