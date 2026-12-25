import Foundation

/// What Walrus needs that the app bundle doesn't carry: a coding agent, Node.js for the Claude and
/// Codex adapters, git and tmux. A disk image install skips the one-line installer, so the app
/// checks for itself instead of failing later with "node was not found on PATH".
public struct SetupReport: Equatable, Sendable {
  public enum Tool: String, Sendable, CaseIterable {
    case agent, node, git, tmux, gh
  }

  public enum State: Equatable, Sendable {
    /// The detail is a version or the agents' names, when there is one to show.
    case ready(String?)
    case missing
    /// The version found is too old.
    case outdated(String)
  }

  /// How much a missing tool takes away.
  public enum Need: Sendable {
    /// Walrus can't start a chat without it.
    case required
    /// Chats work, some features don't.
    case recommended
    case optional
  }

  public struct Item: Equatable, Sendable, Identifiable {
    public var tool: Tool
    public var state: State
    public var need: Need
    public var id: Tool { tool }

    public var isReady: Bool {
      if case .ready = state { return true }
      return false
    }

    public var title: String {
      switch tool {
      case .agent: "Coding agent"
      case .node: "Node.js \(AdapterInstaller.minimumNodeMajor)+"
      case .git: "git"
      case .tmux: "tmux"
      case .gh: "GitHub CLI"
      }
    }

    /// What was found, or what its absence costs.
    public var detail: String {
      switch (tool, state) {
      case (_, .ready(let detail)): detail ?? "Installed"
      case (.agent, _):
        "Walrus runs agents you already use. Install Claude Code, Codex or another one and sign in."
      case (.node, .outdated(let found)):
        "Found \(found). Claude and Codex chats need version \(AdapterInstaller.minimumNodeMajor) or later."
      case (.node, _): "Claude and Codex chats run through adapters that need it."
      case (.git, _): "Needed for diffs, worktrees and file search. It comes with Apple's Command Line Tools."
      case (.tmux, _): "Chats work without it. Terminals that survive restarts, Terminal UI mode and usage limits need it."
      case (.gh, _): "Shows pull requests, issues and CI status."
      }
    }

    /// For people who would rather not run the installer.
    public var fixCommand: String? {
      guard !isReady else { return nil }
      switch tool {
      case .agent: return "curl -fsSL https://claude.ai/install.sh | bash"
      case .node:
        if case .outdated = state { return "brew upgrade node" }
        return "brew install node"
      case .git: return "xcode-select --install"
      case .tmux: return "brew install tmux"
      case .gh: return "brew install gh"
      }
    }
  }

  public var items: [Item]

  public var problems: [Item] { items.filter { !$0.isReady } }

  public var needsAttention: [Item] { problems.filter { $0.need != .optional } }

  public var isBlocked: Bool { items.contains { $0.need == .required && !$0.isReady } }

  /// "Walrus needs a coding agent, Node.js 22+ and git", or nil when nothing needs attention. While
  /// something required is missing it names only that.
  public var headline: String? {
    let attention = needsAttention
    let required = attention.filter { $0.need == .required }
    let shown = required.isEmpty ? attention : required
    let names = shown.map { item -> String in
      item.tool == .agent ? "a coding agent" : item.title
    }
    guard let last = names.last else { return nil }
    let list = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
    return (required.isEmpty ? "Walrus works better with " : "Walrus needs ") + list
  }
}

public enum SetupCheck {
  /// Injectable so tests can describe any Mac.
  public struct Probe: Sendable {
    /// Resolve a program on the login PATH.
    public var which: @Sendable (String) -> String?
    /// Whether Apple's Command Line Tools (or Xcode) are installed.
    public var hasDeveloperTools: @Sendable () -> Bool
    /// Nil when node isn't there or doesn't run.
    public var nodeVersion: @Sendable () -> String?

    public init(
      which: @escaping @Sendable (String) -> String?,
      hasDeveloperTools: @escaping @Sendable () -> Bool,
      nodeVersion: @escaping @Sendable () -> String?
    ) {
      self.which = which
      self.hasDeveloperTools = hasDeveloperTools
      self.nodeVersion = nodeVersion
    }

    public static let live = Probe(
      which: { Shell.which($0) },
      hasDeveloperTools: {
        Shell.run(["/usr/bin/xcode-select", "-p"], timeout: 5).ok
      },
      nodeVersion: { try? AdapterInstaller.nodeVersion(path: nil).raw })
  }

  /// Runs programs; call off the main thread. `installedAgents` are the enabled ones found
  /// (`WalrusConfig.availableAgents`).
  public static func run(installedAgents: [AgentSpec], probe: Probe = .live) -> SetupReport {
    let names = installedAgents.map(\.name)
    // With no agent yet, the likely first one needs an npm adapter.
    let usesAdapters = names.isEmpty || installedAgents.contains { $0.npmPackage != nil }
    return SetupReport(items: [
      .init(tool: .agent, state: names.isEmpty ? .missing : .ready(names.joined(separator: ", ")), need: .required),
      .init(tool: .node, state: nodeState(probe), need: usesAdapters ? .required : .optional),
      .init(tool: .git, state: gitReady(probe) ? .ready(nil) : .missing, need: .required),
      .init(tool: .tmux, state: probe.which("tmux") != nil ? .ready(nil) : .missing, need: .recommended),
      .init(tool: .gh, state: probe.which("gh") != nil ? .ready(nil) : .missing, need: .optional),
    ])
  }

  private static func nodeState(_ probe: Probe) -> SetupReport.State {
    guard let raw = probe.nodeVersion(), let major = AdapterInstaller.parseNodeMajor(raw) else { return .missing }
    guard major >= AdapterInstaller.minimumNodeMajor else { return .outdated(raw) }
    // The adapters are installed with npm.
    return probe.which("npm") != nil ? .ready(raw) : .missing
  }

  /// Without the Command Line Tools `/usr/bin/git` is a stub that only puts up Apple's install
  /// dialog, so its presence says nothing.
  private static func gitReady(_ probe: Probe) -> Bool {
    guard let path = probe.which("git") else { return false }
    return path != "/usr/bin/git" || probe.hasDeveloperTools()
  }
}
