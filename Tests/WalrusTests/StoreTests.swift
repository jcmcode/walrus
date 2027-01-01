import Foundation
import WalrusCore

func storeTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = makeStore(in: dir)
  var s = AppState()
  let p = Project(name: "api", path: "/tmp/api")
  s.projects = [p]
  s.threads = [ThreadInfo(projectID: p.id, agent: "claude", cwd: "/tmp/api")]
  store.save(s)
  store.saveTranscript(s.threads[0].id, [ChatItem(kind: .user, text: "hi")])
  store.flush()
  let transcript = store.threadsDir.appendingPathComponent("\(s.threads[0].id).json")
  t.expectPrivateFile(store.stateURL)
  t.expectPrivateFile(transcript)

  // Legacy saves remain readable, then get owner-only replacements on the next save.
  for file in [store.stateURL, transcript] {
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
  }
  let loaded = store.load()
  t.eq(loaded.projects, s.projects)
  t.eq(loaded.threads.first?.agent, "claude")
  t.eq(store.loadTranscript(s.threads[0].id).first?.text, "hi")
  store.save(loaded)
  store.saveTranscript(s.threads[0].id, store.loadTranscript(s.threads[0].id))
  store.flush()
  t.expectPrivateFile(store.stateURL)
  t.expectPrivateFile(transcript)
  t.eq(store.loadTranscript(s.threads[0].id).first?.text, "hi")

  // Waiting for one save: a newer save that replaced it stands for it, and a version never
  // asked for (or a failed write) is not taken as landed.
  let waited = UUID()
  t.eq(store.transcriptVersion(waited), 0)
  t.expect(!store.waitForTranscript(waited, version: 1))
  for i in 0..<20 { store.saveTranscript(waited, [ChatItem(kind: .user, text: "v\(i)")]) }
  let version = store.transcriptVersion(waited)
  t.eq(version, 20)
  t.expect(store.waitForTranscript(waited, version: 3))
  t.expect(store.waitForTranscript(waited, version: version))
  t.eq(store.loadTranscript(waited).first?.text, "v19")
  t.expect(!store.waitForTranscript(waited, version: version + 1))
  let blocked = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("state.json"))
  blocked.saveTranscript(waited, [])
  t.expect(!blocked.waitForTranscript(waited, version: 1), "a write that failed")

  // The writer has entered I/O but hasn't finished. Waiting for its replacement must
  // time out independently, and the replacement can still succeed after the wait ends.
  let writing = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
  var firstWrite = true  // accessed only on the store's serial queue
  let slow = Store(stateURL: store.stateURL, threadsDir: dir.appendingPathComponent("slow")) { data, url in
    if firstWrite {
      firstWrite = false
      writing.signal()
      _ = resume.wait(timeout: .now() + 3)
    }
    try data.write(to: url, options: .atomic)
  }
  slow.saveTranscript(waited, [])
  t.eq(writing.wait(timeout: .now() + 2), .success)
  slow.saveTranscript(waited, [ChatItem(kind: .user, text: "superseded")])
  slow.saveTranscript(waited, [ChatItem(kind: .user, text: "latest")])
  let start = ContinuousClock.now
  t.expect(!slow.waitForTranscript(waited, version: 2, timeout: 0.05))
  let elapsed = start.duration(to: .now)
  t.expect(elapsed >= .milliseconds(40) && elapsed < .seconds(1), "the waiter uses its own deadline")
  resume.signal()
  t.expect(slow.waitForTranscript(waited, version: 2))
  t.eq(slow.loadTranscript(waited).first?.text, "latest")

  try transcriptRowChecks(t, store)

  let id = s.threads[0].id, other = UUID()
  for i in 0..<100 {
    s.lastAgent = "\(i)"
    store.save(s)
    store.saveTranscript(id, [ChatItem(kind: .assistant, text: "\(i)")])
    store.deleteTranscript(other)
    store.saveTranscript(other, [ChatItem(kind: .assistant, text: "\(i)")])
  }
  store.deleteTranscript(id)
  store.flush()
  t.eq(store.load().lastAgent, "99")
  t.eq(try store.loadTranscriptIfPresent(id), nil)
  t.eq(store.loadTranscript(other).first?.text, "99")
}

func scratchSaveAsTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let note = dir.appendingPathComponent("draft.md")
  let upper = dir.appendingPathComponent("DRAFT.MD")
  try "original".write(to: note, atomically: true, encoding: .utf8)

  try ScratchFile.saveAs("same path", to: note, movingNoteFrom: note)
  t.eq(try String(contentsOf: note, encoding: .utf8), "same path")
  let caseInsensitive = fm.fileExists(atPath: upper.path)
  try ScratchFile.saveAs("case variant", to: upper, movingNoteFrom: note)
  t.eq(try String(contentsOf: upper, encoding: .utf8), "case variant")
  t.eq(fm.fileExists(atPath: note.path), caseInsensitive)

  // These names share an inode before the atomic write and refer to distinct files afterwards.
  let destination = dir.appendingPathComponent("moved.md")
  try fm.linkItem(at: upper, to: destination)
  try ScratchFile.saveAs("moved", to: destination, movingNoteFrom: upper)
  t.eq(try String(contentsOf: destination, encoding: .utf8), "moved")
  t.expect(!fm.fileExists(atPath: upper.path))

  // A dangling note symlink has a directory entry but no target identity to compare.
  try fm.createSymbolicLink(atPath: note.path, withDestinationPath: "missing.md")
  try ScratchFile.saveAs("edited", to: destination, movingNoteFrom: note)
  t.eq(try fm.destinationOfSymbolicLink(atPath: note.path), "missing.md")
  t.eq(try String(contentsOf: destination, encoding: .utf8), "edited")
}

func configTests(_ t: T) throws {
  let cfg = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"defaultAgent":"codex"}"#.utf8))
  t.eq(cfg.defaultAgent, "codex")
  t.eq(cfg.configuredDefaultAgent, "codex")
  try withDirectory("config") { dir in
    let file = dir.appendingPathComponent("walrus/config.json")
    try cfg.save(to: file)
    t.expectPrivateFile(file)
    t.eq(try JSONDecoder().decode(WalrusConfig.self, from: Data(contentsOf: file)).defaultAgent, "codex")
  }
  t.eq(cfg.rememberLastAgent, true)
  // Older configs have no such switch (archiving removes the worktree), and a garbled one reads as on.
  t.eq(cfg.archiveRemovesWorktree, true)
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"archiveRemovesWorktree":"no"}"#.utf8)).archiveRemovesWorktree, true)
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"archiveRemovesWorktree":false}"#.utf8)).archiveRemovesWorktree, false)
  // Both values survive a save and load.
  for value in [false, true] {
    var saved = WalrusConfig()
    saved.archiveRemovesWorktree = value
    let encoded = try JSONEncoder().encode(saved)
    let json = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    t.eq(json?["archiveRemovesWorktree"] as? Bool, value)
    t.eq(try JSONDecoder().decode(WalrusConfig.self, from: encoded).archiveRemovesWorktree, value)
  }
  // An explicit null, and values of the wrong type, read as on, and leave the fields beside it alone.
  for garbled in ["null", "0", "1", "{}", "[]", #""false""#] {
    let raw = #"{"rememberLastAgent":false,"archiveRemovesWorktree":"# + garbled + #","worktreeRoot":"/tmp/wts"}"#
    let decoded = try JSONDecoder().decode(WalrusConfig.self, from: Data(raw.utf8))
    t.eq(decoded.archiveRemovesWorktree, true)
    t.eq(decoded.rememberLastAgent, false)
    t.eq(decoded.worktreeRoot, "/tmp/wts")
  }
  t.eq(cfg.componentFinish, "automatic")
  // App icon: older configs get the classic icon, a garbled value doesn't fail the config,
  // and a choice round-trips.
  t.eq(cfg.appIcon, AppIconSettings())
  t.expect(cfg.appIcon.isDefault)
  let badIcon = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"appIcon": 3, "compact": true}"#.utf8))
  t.eq(badIcon.appIcon, AppIconSettings())
  t.expect(badIcon.compact, "a bad icon value doesn't reset the rest")
  let partIcon = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"appIcon": {"glyph": "swimmer", "ink": 7, "glow": 4}}"#.utf8))
  t.eq(partIcon.appIcon.glyph, "swimmer")
  t.expect(partIcon.appIcon.ink == "#FFFFFF", "a bad field falls back alone")
  t.expect(partIcon.appIcon.glow == 1, "glow is clamped")
  var iconed = cfg
  iconed.appIcon.glyph = "tiny-crown"
  iconed.appIcon.palette = AppIconSettings.customPalette
  iconed.appIcon.backgroundEnd = "#123456"
  t.expect(!iconed.appIcon.isDefault)
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(iconed)).appIcon, iconed.appIcon)
  var finished = cfg
  finished.componentFinish = "matte"
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(finished)).componentFinish, "matte")
  let malformed = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"componentFinish":42}"#.utf8))
  t.eq(malformed.componentFinish, "automatic")
  t.eq(cfg.currentSurface, ThemeSurfaceOptions())
  var themed = cfg
  themed.currentSurface = ThemeSurfaceOptions(material: .foggy, tintHex: "#518CDC")
  themed.appearance = "abyss"
  themed.currentSurface.material = .transparent
  t.eq(themed.currentSurface.tintHex, nil)
  let saved = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(themed))
  t.eq(saved.currentSurface.material, .transparent)
  t.eq(saved.themeSurfaces["dark"], ThemeSurfaceOptions(material: .foggy, tintHex: "#518CDC"))
  let damaged = try JSONDecoder().decode(WalrusConfig.self, from: Data(
    ##"{"themeSurfaces":{"dark":{"material":"unknown","tintHex":"#45AA98"},"frost":42}}"##.utf8))
  t.eq(damaged.currentSurface, ThemeSurfaceOptions(tintHex: "#45AA98"))
  themed.currentSurface = ThemeSurfaceOptions()
  t.eq(themed.themeSurfaces["abyss"], nil)
  t.eq(cfg.agents.map(\.id), ["claude", "codex", "agy", "grok", "cursor"])

  // A config saved before Grok existed gets it appended once; a user-deleted legacy built-in
  // (codex here) stays deleted, and so does Grok after the config has seen it.
  let agent = #"{"id":"claude","name":"Claude","command":["x"]}"#
  let legacy = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"agents":[\#(agent)]}"#.utf8))
  t.eq(legacy.agents.map(\.id), ["claude", "grok", "cursor"])
  var pruned = legacy
  pruned.agents.removeAll { $0.id == "grok" || $0.id == "cursor" }
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(pruned)).agents.map(\.id), ["claude"])
  // A custom agent whose id differs only in case keeps the built-in out.
  let cased = #"{"id":"Cursor","name":"Mine","command":["x"]}"#
  let shadow = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"agents":[\#(agent),\#(cased)]}"#.utf8))
  t.eq(shadow.agents.map(\.id), ["claude", "Cursor", "grok"])
  // Ids recorded by a newer build survive this build's save.
  let newer = try JSONDecoder().decode(
    WalrusConfig.self,
    from: Data(#"{"agents":[\#(agent)],"knownDefaultAgents":["claude","codex","agy","grok","cursor","future"]}"#.utf8))
  t.eq(newer.agents.map(\.id), ["claude"])
  t.expect(newer.knownDefaultAgents.contains("future"))

  let fixedDefault = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"defaultAgent":"agy","rememberLastAgent":false}"#.utf8))
  t.eq(fixedDefault.defaultAgent, "agy")
  t.eq(fixedDefault.rememberLastAgent, false)
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(fixedDefault)), fixedDefault)

  var automatic = WalrusConfig(rememberLastAgent: false)
  t.eq(automatic.configuredDefaultAgent, nil)
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(automatic)), automatic)
  automatic.defaultAgent = "claude"
  t.eq(automatic.configuredDefaultAgent, "claude")
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(automatic)), automatic)
  automatic.configuredDefaultAgent = nil
  t.eq(automatic.defaultAgent, "claude")
  t.eq(automatic.hasExplicitDefaultAgent, false)

  let huge = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"usageRefresh":1e300}"#.utf8))
  t.eq(huge.usageRefreshDisplaySeconds, "1e+300")
  t.eq(UsageMonitor.refreshInterval(huge.usageRefresh), cfg.usageRefresh)
  let limit = Double(UInt64.max) / 1_000_000_000
  t.eq(UsageMonitor.refreshInterval(limit), cfg.usageRefresh)
  t.eq(UsageMonitor.refreshInterval(limit.nextDown), limit.nextDown)
  let custom = WalrusConfig(usageRefresh: 45.75)
  t.eq(custom.usageRefreshDisplaySeconds, "45")
  t.eq(UsageMonitor.refreshInterval(custom.usageRefresh), 45.75)
  t.eq(UsageMonitor.refreshInterval(1), 5)
}

func adapterRuntimeTests(_ t: T) throws {
  // Node.js version parsing and runtime validation for npm-backed ACP adapters.
  t.eq(AdapterInstaller.parseNodeMajor("v22.14.0\n"), 22)
  t.eq(AdapterInstaller.parseNodeMajor("24.1.0"), 24)
  t.eq(AdapterInstaller.parseNodeMajor(" V23.0.0-nightly.1+test "), 23)
  for invalid in ["", "v.22.14.0", "v22..14.0", "22", "v22.0.x", "+22.0.0", "22.0.0\nwarning",
    "v99999999999999999999999.0.0"]
  {
    t.expect(AdapterInstaller.parseNodeMajor(invalid) == nil, "invalid Node version: \(invalid)")
  }
  let npmSpec = AgentSpec.defaults[0]
  let nativeSpec = AgentSpec.defaults[2]
  // Native ACP agents don't need Node.js.
  let missingNode = CocoaError(.fileNoSuchFile)
  try AdapterInstaller.validateNodeRuntime(
    for: nativeSpec, requireNpm: true, nodeVersionProvider: { throw missingNode }, hasNpm: { false })
  // Missing Node fails with clear guidance.
  do {
    try AdapterInstaller.validateNodeRuntime(for: npmSpec, nodeVersionProvider: { throw missingNode })
    t.expect(false, "expected missing node to throw")
  } catch let e as AdapterInstaller.InstallError {
    t.expect(e.description.contains("Node.js 22+"), "mentions Node 22+: \(e.description)")
  }
  // Node 20 fails with upgrade guidance.
  do {
    try AdapterInstaller.validateNodeRuntime(for: npmSpec, nodeVersionProvider: { ("v20.19.0", 20) }, hasNpm: { true })
    t.expect(false, "expected Node 20 to throw")
  } catch let e as AdapterInstaller.InstallError {
    t.expect(e.description.contains("v20.19.0"), "reports found version: \(e.description)")
  }
  // Node 22+ passes without npm when not installing, requires npm when installing.
  try AdapterInstaller.validateNodeRuntime(for: npmSpec, requireNpm: false, nodeVersionProvider: { ("v22.0.0", 22) }, hasNpm: { false })
  do {
    try AdapterInstaller.validateNodeRuntime(for: npmSpec, requireNpm: true, nodeVersionProvider: { ("v22.0.0", 22) }, hasNpm: { false })
    t.expect(false, "expected missing npm to throw when requireNpm is true")
  } catch let e as AdapterInstaller.InstallError {
    t.expect(e.description.contains("npm"), "mentions npm: \(e.description)")
  }
  try AdapterInstaller.validateNodeRuntime(for: npmSpec, requireNpm: true, nodeVersionProvider: { ("v22.0.0", 22) }, hasNpm: { true })

  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let node = dir.appendingPathComponent("node")
  let npm = dir.appendingPathComponent("npm")
  let adapters = dir.appendingPathComponent("adapters")
  var spec = npmSpec
  spec.env["PATH"] = dir.path

  func writeExecutable(_ url: URL, _ script: String) throws {
    try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }

  guard var codexSpec = AgentSpec.defaults.first(where: { $0.id == "codex" }),
    let adapterCommand = codexSpec.command.first
  else { return t.expect(false, "managed Codex adapter") }
  let adapter = Paths.expand(adapterCommand)
  let codex = dir.appendingPathComponent("codex")
  codexSpec.env["PATH"] = dir.path
  func codexPath(_ executable: String, base: [String: String] = [:]) -> String? {
    ACPAgent.launchSetup(for: codexSpec, executable: executable, base: base).env["CODEX_PATH"]
  }
  t.eq(codexPath(adapter), nil)
  try writeExecutable(codex, "exit 0")
  t.eq(codexPath(adapter), codex.path)
  t.eq(codexPath(adapter, base: ["CODEX_PATH": "/custom/codex"]), "/custom/codex")
  t.eq(codexPath("/custom/agent"), nil)

  // Claude's adapter likewise runs the installed `claude`, so its picker lists that CLI's
  // models, but only one at least as new as the CLI its SDK bundles.
  guard var claudeSpec = AgentSpec.defaults.first(where: { $0.id == "claude" }),
    let claudeAdapterCommand = claudeSpec.command.first
  else { return t.expect(false, "managed Claude adapter") }
  let claudeAdapter = Paths.expand(claudeAdapterCommand)
  let claude = dir.appendingPathComponent("claude")
  claudeSpec.env["PATH"] = dir.path
  func claudeSetup(
    _ executable: String, base: [String: String] = [:], accept: Bool = true
  ) -> (env: [String: String], installedClaude: Bool) {
    ACPAgent.launchSetup(for: claudeSpec, executable: executable, base: base) { _, _, _, _ in accept }
  }
  func claudePath(_ executable: String, base: [String: String] = [:], accept: Bool = true) -> String? {
    claudeSetup(executable, base: base, accept: accept).env["CLAUDE_CODE_EXECUTABLE"]
  }
  t.eq(claudePath(claudeAdapter), nil)
  t.eq(claudeSetup(claudeAdapter).installedClaude, false)
  try writeExecutable(claude, "exit 0")
  t.eq(claudePath(claudeAdapter), claude.path)
  t.expect(claudeSetup(claudeAdapter).installedClaude, "Walrus's own pick asks for stdin delivery")
  t.expect(claudeSetup(claudeAdapter).env["CODEX_PATH"] == nil, "Claude's adapter gets no Codex CLI")
  t.expect(claudePath(claudeAdapter, accept: false) == nil, "a rejected CLI leaves the bundled one")
  t.eq(claudeSetup(claudeAdapter, accept: false).installedClaude, false)
  t.eq(claudePath(claudeAdapter, base: ["CLAUDE_CODE_EXECUTABLE": "/custom/claude"]), "/custom/claude")
  t.expect(
    !claudeSetup(claudeAdapter, base: ["CLAUDE_CODE_EXECUTABLE": "/custom/claude"]).installedClaude,
    "a CLI the user named keeps the adapter's own delivery")
  t.expect(claudePath(claudeAdapter, base: ["CLAUDE_CODE_EXECUTABLE": ""]) == "", "empty keeps the bundled CLI")
  var pinnedSpec = claudeSpec
  pinnedSpec.env["CLAUDE_CODE_EXECUTABLE"] = "/spec/claude"
  t.eq(
    ACPAgent.launchSetup(for: pinnedSpec, executable: claudeAdapter, base: [:]) { _, _, _, _ in true }
      .env["CLAUDE_CODE_EXECUTABLE"], "/spec/claude")
  t.eq(claudePath(adapter), nil)
  t.eq(claudePath("/custom/agent"), nil)
  // A spec PATH without `claude` still finds it on the base PATH, as `isInstalled` does.
  var otherPathSpec = claudeSpec
  otherPathSpec.env["PATH"] = "/nonexistent"
  t.eq(
    ACPAgent.launchSetup(for: otherPathSpec, executable: claudeAdapter, base: ["PATH": dir.path]) { _, _, _, _ in true }
      .env["CLAUDE_CODE_EXECUTABLE"], claude.path)

  // The version floor against a fake adapter install and fake CLIs.
  t.eq(InstalledCLI.parseVersion("2.1.354 (Claude Code)\n"), "2.1.354")
  t.eq(InstalledCLI.parseVersion("Claude Code"), nil)
  t.expect(InstalledCLI.isAtLeast("2.1.354", "2.1.331"))
  t.expect(InstalledCLI.isAtLeast("2.1.331", "2.1.331"))
  t.expect(!InstalledCLI.isAtLeast("2.1.40", "2.1.331"))
  t.expect(InstalledCLI.isAtLeast("3.0", "2.1.331"))
  t.expect(!InstalledCLI.isAtLeast("2.1", "2.1.1"))
  let modules = dir.appendingPathComponent("adapter-install/node_modules")
  let fakeAdapter = modules.appendingPathComponent(".bin/claude-agent-acp").path
  t.eq(InstalledCLI.bundledClaudeCodeVersion(adapter: fakeAdapter), nil)
  let nested = modules.appendingPathComponent(
    "@agentclientprotocol/claude-agent-acp/node_modules/@anthropic-ai/claude-agent-sdk")
  try fm.createDirectory(at: nested, withIntermediateDirectories: true)
  try #"{"version":"0.3.331","claudeCodeVersion":"2.1.331"}"#.write(
    to: nested.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
  t.expect(InstalledCLI.bundledClaudeCodeVersion(adapter: fakeAdapter) == "2.1.331", "nested SDK")
  let newCLI = dir.appendingPathComponent("claude-new"), oldCLI = dir.appendingPathComponent("claude-old")
  let mute = dir.appendingPathComponent("claude-mute")
  try writeExecutable(newCLI, "echo '2.1.354 (Claude Code)'")
  try writeExecutable(oldCLI, "echo '2.1.323 (Claude Code)'")
  try writeExecutable(mute, "exit 1")
  t.expect(InstalledCLI.accepts(agent: "claude", cli: newCLI.path, adapter: fakeAdapter, path: nil))
  t.expect(!InstalledCLI.accepts(agent: "claude", cli: oldCLI.path, adapter: fakeAdapter, path: nil), "older than bundled")
  t.expect(!InstalledCLI.accepts(agent: "claude", cli: mute.path, adapter: fakeAdapter, path: nil), "unreadable version")
  t.expect(!InstalledCLI.accepts(agent: "claude", cli: newCLI.path, adapter: "/nowhere/.bin/x", path: nil), "no bundled version")
  // The probe runs with the launch's PATH: a wrapper that needs a tool only on it still reads.
  let tools = dir.appendingPathComponent("tools")
  try fm.createDirectory(at: tools, withIntermediateDirectories: true)
  try writeExecutable(tools.appendingPathComponent("fake-node"), "echo '2.1.400 (Claude Code)'")
  let wrapper = dir.appendingPathComponent("claude-wrapper")
  try writeExecutable(wrapper, "exec fake-node")
  t.expect(InstalledCLI.accepts(agent: "claude", cli: wrapper.path, adapter: fakeAdapter, path: tools.path + ":/usr/bin:/bin"))
  t.expect(!InstalledCLI.accepts(agent: "claude", cli: wrapper.path, adapter: fakeAdapter, path: "/usr/bin:/bin"))
  t.expect(InstalledCLI.accepts(agent: "codex", cli: mute.path, adapter: "/nowhere/.bin/x", path: nil), "Codex has no floor")

  try writeExecutable(node, "echo v20.0.0")
  try writeExecutable(npm, "echo ran > npm-ran")
  do {
    try AdapterInstaller.install(spec, dir: adapters)
    t.expect(false, "an old Node should block npm before it can run")
  } catch let e as AdapterInstaller.InstallError {
    t.expect(e.description.contains("v20.0.0"))
    t.expect(!fm.fileExists(atPath: adapters.path))
  }
  try writeExecutable(node, "echo v22.0.0")
  try AdapterInstaller.install(spec, dir: adapters)
  t.expect(fm.fileExists(atPath: adapters.appendingPathComponent("npm-ran").path))

  try writeExecutable(node, "echo unexpected")
  do {
    try AdapterInstaller.validateNodeRuntime(for: spec)
    t.expect(false, "malformed version output should block launch")
  } catch let e as AdapterInstaller.InstallError {
    t.expect(e.description.contains("invalid version: unexpected"))
  }
}

func agentReadinessTests(_ t: T) throws {
  // Built-ins show up only when installed. Claude/Codex count by their own CLI, since
  // Walrus pre-installs their adapters; native ACP agents count by either command.
  do {
    let onPath: Set<String> = ["claude", "cursor-agent"]
    let which: (String, String?) -> String? = { name, _ in onPath.contains(name) ? "/usr/local/bin/\(name)" : nil }
    let installed = AgentSpec.defaults.filter { AgentSpec.isInstalled($0, which: which) }.map(\.id)
    t.eq(installed, ["claude", "cursor"])
    var config = WalrusConfig(agents: AgentSpec.defaults)
    config.agents[0].enabled = false
    t.eq(config.availableAgents { AgentSpec.isInstalled($0, which: which) }.map(\.id), ["cursor"])
    let adapterOnly = AgentSpec.defaults.first { $0.id == "codex" }!
    t.expect(!AgentSpec.isInstalled(adapterOnly) { name, _ in name.hasSuffix("codex-acp") ? name : nil })
    let custom = AgentSpec(id: "mine", name: "Mine", command: ["~/bin/mine", "acp"])
    t.expect(AgentSpec.isInstalled(custom) { name, _ in name.hasSuffix("/bin/mine") ? name : nil })
    t.expect(!AgentSpec.isInstalled(custom) { _, _ in nil })
  }
  let noNode = SubagentCoordinator.probeReadiness(
    for: AgentSpec.defaults,
    resolveACP: { $0.id == "agy" },
    which: { name, _ in name == "claude" || name == "agy" ? "/opt/homebrew/bin/\(name)" : nil },
    hasSupportedNode: { _ in false })
  t.eq(noNode.first { $0.id == "claude" }?.acpReady, false)
  t.eq(noNode.first { $0.id == "claude" }?.nodeReady, false)
  t.eq(noNode.first { $0.id == "claude" }?.isInstalled, false)
  t.eq(noNode.first { $0.id == "agy" }?.isInstalled, true)

  let nodeOnly = SubagentCoordinator.probeReadiness(
    for: AgentSpec.defaults,
    resolveACP: { _ in false },
    which: { name, _ in name == "npm" || name == "codex" ? "/opt/homebrew/bin/\(name)" : nil },
    hasSupportedNode: { _ in true })
  t.eq(nodeOnly.first { $0.id == "claude" }?.acpReady, true)
  t.eq(nodeOnly.first { $0.id == "claude" }?.tuiInstalled, false)
  t.eq(nodeOnly.first { $0.id == "claude" }?.isInstalled, false)
  t.eq(nodeOnly.first { $0.id == "codex" }?.isInstalled, true)
  t.eq(nodeOnly.first { $0.id == "agy" }?.isInstalled, false)

  let custom = AgentSpec(id: "custom", name: "Custom", command: ["/tmp/custom agent", "acp"])
  var codex = AgentSpec.defaults[1]
  codex.env["PATH"] = "/tools/codex"
  var checkedPaths: [String?] = []
  let installed = SubagentCoordinator.probeReadiness(
    for: AgentSpec.defaults + [custom, codex],
    resolveACP: { $0.id == "claude" || $0.id == "custom" },
    which: { name, _ in name == "agy" ? "/tools/agy" : nil },
    hasSupportedNode: { path in
      checkedPaths.append(path)
      return path == nil
    })
  t.eq(checkedPaths, [nil, "/tools/codex"])
  t.eq(installed.map(\.nodeReady), [true, true, true, true, true, true, false])
  t.eq(installed.map(\.acpReady), [true, false, false, false, false, true, false])
  t.eq(installed.map(\.isInstalled), [true, false, false, false, false, true, false])
  t.eq(installed.map(\.tuiInstalled), [false, false, true, false, false, false, false])
}

func shellTests(_ t: T) throws {
  // A warm-up racing concurrent first reads yields one environment for everyone.
  Shell.warmEnvironment()
  nonisolated(unsafe) var paths: [String] = []
  let lock = NSLock()
  DispatchQueue.concurrentPerform(iterations: 8) { _ in
    let path = Shell.environment["PATH"] ?? ""
    lock.lock(); paths.append(path); lock.unlock()
  }
  t.eq(Set(paths).count, 1)
  t.expect(paths.first?.contains("/usr/bin") == true, "PATH has the fallback entries")
  t.eq(Shell.quote("abc"), "abc")
  t.eq(Shell.quote("a b"), "'a b'")
  t.eq(Shell.quote("it's"), "'it'\\''s'")
  t.expect(Shell.which("git") != nil, "git on PATH")
  t.expect(Shell.which("/bin") == nil, "an executable directory is not a command")
  let start = Date()
  let r = Shell.run(["sleep", "5"], timeout: 0.5)
  t.eq(r.status, 124)
  t.expect(Date().timeIntervalSince(start) < 3, "timeout honored")
  // A child that leaves a background descendant holding stdout must not hang us.
  let r2 = Shell.run(["sh", "-c", "sleep 5 & echo hi"], timeout: 2)
  t.eq(r2.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
  t.expect(Date().timeIntervalSince(start) < 6, "descendant doesn't block")
  let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
  t.eq(Shell.run(["/bin/echo"], cwd: missing).status, 126)
  t.eq(Shell.runWithInput(missing, [], input: "unused", cwd: nil, timeout: 1).status, 126)
  let input = String(repeating: "a long git entry\n", count: 16_384)
  let copied = Shell.runWithInput("/bin/sh", ["-c", "cat; echo complete >&2"], input: input, cwd: nil, timeout: 5)
  t.expect(copied.ok && copied.stdout == input && copied.stderr == "complete\n", "drain while feeding more than a pipe buffer")
  let closed = Shell.runWithInput("/bin/sh", ["-c", "exec 0<&-; echo done"], input: input, cwd: nil, timeout: 2)
  t.expect(closed.ok && closed.stdout == "done\n", "a tool may close its input before consuming a prompt")
  let stalled = Shell.runWithInput("/bin/sleep", ["5"], input: input, cwd: nil, timeout: 0.15)
  t.eq(stalled.status, 124)
  // A synchronous series of Git commands can run without a turn of the run loop.
  let before = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
  for _ in 0..<24 { _ = Shell.run(["/usr/bin/true"]) }
  let after = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
  t.expect(after < before + 12, "completed commands kept their pipes open: \(before) to \(after)")
  t.expect(Shell.environment["PATH"]?.contains("/opt/homebrew/bin") == true, "login PATH")
}

/// Transcripts are coded a row at a time (`TranscriptRows`): the result has to be what one call for
/// the whole array gives, for good files and bad ones.
private func transcriptRowChecks(_ t: T, _ store: Store) throws {
  let id = UUID(), file = store.threadsDir.appendingPathComponent("\(id.uuidString).json")
  let plain = JSONDecoder()
  plain.dateDecodingStrategy = .iso8601
  func save(_ rows: [ChatItem], _ note: String) throws {
    store.saveTranscript(id, rows)
    store.flush()
    t.eq(store.transcriptSaved(id), true)
    t.expect(store.loadTranscript(id) == rows, note)
    t.expect(try plain.decode([ChatItem].self, from: Data(contentsOf: file)) == rows, note)
  }

  let texts = ["plain", "quote \" and \\", "ends in a slash \\", "[{\"a\": 1}, ]", "\\\"", "naïve 🦭\n\t\0", ""]
  let rows = (0..<600).map { i in
    ChatItem(id: "r\(i)", kind: .tool, text: texts[i % texts.count],
      tool: ToolInfo(id: "t\(i)", title: texts[i % texts.count], rawOutput: texts[(i + 1) % texts.count]),
      date: Date(timeIntervalSince1970: Double(i)))
  }
  try save(rows, "more rows than one batch")
  try save([], "no rows")

  // Swift calls these equal, but the newer spelling is what has to be on disk.
  for text in ["caf\u{E9}", "cafe\u{301}"] {
    try save([ChatItem(id: "a", kind: .user, text: text, date: Date(timeIntervalSince1970: 0))], text)
    t.eq(store.loadTranscript(id).first.map { Array($0.text.utf8) }, Array(text.utf8))
  }

  // Coding recurses with the nesting, and background threads have small stacks.
  func nested(_ levels: Int) -> ChatItem {
    var item = ChatItem(id: "leaf", kind: .assistant, text: "done", date: Date(timeIntervalSince1970: 0))
    for level in 0..<levels {
      item = ChatItem(id: "n\(level)", kind: .tool, tool: ToolInfo(id: "n\(level)", title: "Agent",
        subagent: SubagentInfo(name: "Explore", startedAt: Date(timeIntervalSince1970: 0), children: [item])),
        date: Date(timeIntervalSince1970: 0))
    }
    return item
  }
  for levels in [1, 5, 6, 7, 8, 100] {
    try save((0..<20).map { _ in nested(levels) }, "\(levels) levels of subagents")
    var loaded = 0
    let done = DispatchSemaphore(value: 0)
    DispatchQueue(label: "load").async {
      loaded = store.loadTranscript(id).count
      done.signal()
    }
    done.wait()
    t.eq(loaded, 20)
  }

  // Good or bad, a file reads as it does in one call.
  let row = #"{"id":"a","kind":"user","text":"}\"]","date":"2026-01-01T00:00:00Z""#
  func deep(_ n: Int) -> String { row + ",\"x\":" + String(repeating: "[", count: n) + String(repeating: "]", count: n) + "}" }
  var files = [" [ ] ", "[\n \(row)} ]\n", "[\(row)},\(row)}]", "", "[", "[{}]", "[\(row)", "[\(row)}]x", "[\(row)},]", "[,\(row)}]",
    "[\(row)}\(row)}]", "[\(row)},1]", "[\(row)},{]", "[\(row)}", "{}", "[1]", "[" + Array(repeating: "{}", count: 100_000).joined(separator: ",") + "]"]
    .map { Data($0.utf8) }
  files += [28, 29, 30, 31, 32, 33, 508, 509, 510, 511, 512, 513, 600].map { Data("[\(deep($0))]".utf8) }
  files += [Data("[\(row)}]".utf16LittleEndian), Data("[".utf8) + Data("\(row)}".utf16LittleEndian) + Data("]".utf8)]
  var good = 0
  for (n, data) in files.enumerated() {
    try data.write(to: file)
    let expected = try? plain.decode([ChatItem].self, from: data)
    if expected != nil { good += 1 }
    t.expect((try? store.loadTranscriptIfPresent(id)) == expected, "file \(n)")
  }
  t.expect(good > 5 && good < files.count - 5, "\(good) good files")
}

private extension Data {
  init(_ units: [UInt16]) { self = units.reduce(into: Data()) { $0 += [UInt8($1 & 0xFF), UInt8($1 >> 8)] } }
}
private extension String {
  var utf16LittleEndian: [UInt16] { Array(utf16) }
}
