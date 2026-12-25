import AppKit
import SwiftUI
import WalrusCore

/// What a project on another machine offers. Anything that reads a local checkout is refused here
/// in the model, where a shortcut, the palette or restored state can't get around it.
extension AppModel {
  /// Wider than `ThreadInfo.isRemote`: a damaged record can't bring local Git to a remote project.
  func isRemote(_ thread: ThreadInfo) -> Bool { thread.isRemote || project(for: thread)?.isRemote == true }

  /// Guards an action that needs files on this Mac.
  func refusesRemote(_ remote: Bool) -> Bool {
    if remote, !Snapshots.isIsolatedRun { NSSound.beep() }
    return remote
  }

  var localProjects: [Project] { projects.filter { !$0.isRemote } }

  /// Every project is on a device, so what this Mac has installed doesn't matter.
  var worksOnlyOnDevices: Bool { config.remoteDevicesEnabled && !projects.isEmpty && localProjects.isEmpty }

  // MARK: - Agents

  /// On a device: the agents the last check found, or every enabled one before any check.
  func availableAgents(in project: Project?) -> [AgentSpec] {
    guard let project, project.isRemote else { return availableAgents }
    return availableAgents(on: config.remoteDevicesEnabled ? device(for: project) : nil)
  }

  /// None on a device that was removed: a chat there couldn't start.
  func availableAgents(on device: RemoteDevice?) -> [AgentSpec] {
    guard let device else { return [] }
    return config.availableAgents { device.agents?.contains($0.id) ?? true }
  }

  /// Agents on the machine `thread` runs on.
  func availableAgents(for thread: ThreadInfo) -> [AgentSpec] {
    isRemote(thread) ? availableAgents(on: config.remoteDevicesEnabled ? device(for: thread) : nil) : availableAgents
  }

  /// Why a picker in `project` has nothing to offer.
  func noAgentMessage(in project: Project, on target: RemoteDevice? = nil) -> String {
    guard project.isRemote || target != nil else {
      return "No coding agent is installed and turned on. Install one (Claude Code, Codex, Antigravity, Cursor or Grok), or turn one on in Settings › Agents."
    }
    if target == nil {
      if !config.remoteDevicesEnabled {
        return "This project is on another device. Turn on Remote Devices in Settings › Devices to use it."
      }
      if device(for: project) == nil {
        return "This project’s device was removed. Its chats can still be read. To keep working there, add the device in Settings › Devices, then add the project again."
      }
    }
    return "No agent that is turned on was found on \(target?.displayName ?? deviceName(project)). Install one there and check the device again in Settings › Devices, or turn one on in Settings › Agents."
  }

  // MARK: - Panels

  /// The thread the Changes inspector is open on. A file being read takes its place. Being open is
  /// one saved setting for every thread, so a remote one just doesn't show it.
  var inspectorPlace: (cwd: String, thread: UUID?)? { showDiff && reader == nil && offersInspector ? workPlace : nil }

  var offersInspector: Bool { chromeThread.map(isRemote) != true }

  /// Code view edits files of the active project's checkout.
  var offersCode: Bool { newThreadTarget?.isRemote != true }

  /// A shell in an anchor would look like the project and be an empty folder on the wrong machine.
  func canOpenTerminal(in thread: ThreadInfo) -> Bool { !worktreeUnavailable(thread.id) && !isRemote(thread) }

  /// The project a new Ramble is for: its planner reads the checkout, and its tasks get worktrees.
  var rambleTarget: Project? { newThreadTarget.flatMap { $0.isRemote ? nil : $0 } }

  // MARK: - Where it is

  func deviceName(_ project: Project) -> String { device(for: project)?.displayName ?? "a removed device" }

  func deviceName(_ thread: ThreadInfo) -> String { device(for: thread)?.displayName ?? "a removed device" }

  /// The machine a thread runs on. Nil on this Mac, which is never named.
  func deviceLabel(_ thread: ThreadInfo) -> String? { isRemote(thread) ? deviceName(thread) : nil }

  /// `displayPath` plus the device: "/srv/app on Build box".
  func displayPlace(_ project: Project) -> String {
    project.isRemote ? "\(displayPath(project)) on \(deviceName(project))" : displayPath(project)
  }

  /// A project's name in lists: a checkout here and one on a server often share a name.
  func menuName(_ project: Project) -> String {
    project.isRemote ? "\(project.name) on \(deviceName(project))" : project.name
  }

  /// The folder a thread's agent works in, as that machine knows it.
  func folder(of thread: ThreadInfo) -> String {
    thread.isRemote ? thread.remotePath ?? location(of: thread)?.path ?? "Unknown folder" : thread.cwd
  }

  func displayPlace(_ thread: ThreadInfo) -> String {
    if thread.isRemote { return "\(folder(of: thread)) on \(deviceName(thread))" }
    return (folder(of: thread) as NSString).abbreviatingWithTildeInPath
  }
}

/// The machine a thread runs on, inline; nothing on this Mac. `DeviceBadge` is the chip form.
struct DeviceMark: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  var size: CGFloat = 10.5
  var color = Theme.textMuted
  var limit = 16

  var body: some View {
    if let name = model.deviceLabel(thread) { DeviceMarkLabel(name: name, size: size, color: color, limit: limit) }
  }
}

/// `DeviceMark` for a view that already has the name (the Island, a permission request).
struct DeviceMarkLabel: View {
  let name: String
  var size: CGFloat = 10.5
  var color = Theme.textMuted
  var limit = 16

  var body: some View {
    HStack(spacing: 3) {
      Image(systemName: DeviceBadge.symbol).font(.system(size: size - 2))
      Text(ThreadTitleCluster.middleTruncate(name, limit)).font(Theme.ui(size)).lineLimit(1)
    }
    .foregroundStyle(color)
    .fixedSize()
    .help("Runs on \(name)")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("On \(name)")
  }
}

/// Remote projects need the Devices page even if Settings last opened elsewhere.
struct AgentSettingsButton: View {
  @Environment(\.openSettings) private var openSettings
  let devices: Bool
  var title = "Settings…"

  var body: some View {
    let label = Text(title).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.accent)
    if devices {
      Button {
        UserDefaults.standard.set(SettingsTab.devices.rawValue, forKey: SettingsTab.selectionKey)
        openSettings()
      } label: { label }
      .buttonStyle(.plain)
    } else {
      SettingsLink { label }.buttonStyle(.plain)
    }
  }
}

struct DeviceBadge: View {
  static let symbol = "server.rack"
  @Environment(AppModel.self) private var model
  var project: Project?
  var thread: ThreadInfo?
  var limit = 22

  /// The name, and the whole place for the tooltip.
  private var place: (name: String, help: String)? {
    if let thread { return thread.isRemote ? (model.deviceName(thread), model.displayPlace(thread)) : nil }
    if let project, project.isRemote { return (model.deviceName(project), model.displayPlace(project)) }
    return nil
  }

  var body: some View {
    if let place {
      ChromeChip(text: ThreadTitleCluster.middleTruncate(place.name, limit), symbol: Self.symbol)
        .fixedSize()
        .help(place.help)
        .accessibilityLabel("On \(place.name)")
    }
  }
}
