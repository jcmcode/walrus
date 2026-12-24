import AppKit
import WalrusCore

/// A project's copy on a device that is still set up.
struct DeviceCopy: Identifiable, Equatable {
  var copy: RemoteCopy
  var device: RemoteDevice
  var id: UUID { copy.id }
}

/// Where a new thread on a device works: its own worktree there, and this Mac's stand-in for it.
struct DevicePlacement: Equatable {
  var anchor: String
  var path: String?
  var branch: String?
  var baseSHA: String?
  var baselineSHA: String?

  init(anchor: String, worktree: RemoteGit.Worktree) {
    self.anchor = anchor
    path = worktree.path
    branch = worktree.branch
    baseSHA = worktree.baseSHA
    baselineSHA = worktree.baselineSHA
  }

  /// Beside `thread`, in the same folder. Nil for a thread on this Mac.
  init?(sharing thread: ThreadInfo) {
    guard thread.isRemote else { return nil }
    anchor = thread.cwd
    path = thread.remotePath
    branch = thread.branch
    baseSHA = thread.worktreeBaseSHA
    baselineSHA = thread.worktreeBaselineSHA
  }

  func apply(to thread: inout ThreadInfo) {
    thread.cwd = anchor
    thread.remotePath = path
    thread.branch = branch
    thread.worktreeBaseSHA = baseSHA
    thread.worktreeBaselineSHA = baselineSHA
  }
}

/// One project on two machines. Its checkout here and its copies on devices never share a
/// working folder: each chat there gets a worktree and branch of its own, cut from a commit
/// sent from this Mac, and its commits are fetched back when the user asks.
extension AppModel {
  private var anchorDir: URL { store.stateURL.deletingLastPathComponent() }

  /// The copies new chats of `project` can run in. None while the feature is off.
  func copies(of project: Project) -> [DeviceCopy] {
    let current = projects.first { $0.id == project.id } ?? project
    guard config.remoteDevicesEnabled, !current.isRemote else { return [] }
    return (current.copies ?? []).compactMap { copy in
      config.devices.first { $0.id == copy.location.deviceID }.map { DeviceCopy(copy: copy, device: $0) }
    }
  }

  /// Whether "Copies on Devices…" makes sense for `project`.
  func offersCopies(of project: Project) -> Bool { config.remoteDevicesEnabled && !project.isRemote }

  // MARK: - Managing copies

  /// Links the project to its repository on a device, setting it up there first when `folder`
  /// is empty or missing. Returns why it couldn't, or nil.
  func addCopy(of project: Project, on device: RemoteDevice, folder: String) async -> RemoteError? {
    let path = project.path
    let result = await Task.detached(priority: .userInitiated) {
      RemoteGit.createCopy(of: path, on: device, folder: folder)
    }.value
    switch result {
    case .failure(let e): return e
    case .success(var copy):
      guard let current = projects.first(where: { $0.id == project.id }) else { return RemoteError(message: "The project was removed.") }
      if current.copies?.contains(where: { $0.location == copy.location }) == true {
        return RemoteError(message: "That folder is already a copy of \(current.name).")
      }
      // Chats of a copy that was unlinked name it by its anchor. The same folder gets the
      // same one again, so they come back: archived ones and subagents too, which the
      // sidebar's list leaves out.
      if let old = Set(threads.filter { $0.projectID == current.id }.map(\.cwd)).first(where: { copyNote($0) == copy.location }),
        let id = UUID(uuidString: (old as NSString).lastPathComponent) {
        copy.id = id
      }
      do {
        let anchor = try RemoteAnchor.prepare(copy, in: anchorDir)
        try JSONEncoder().encode(copy.location).write(to: URL(fileURLWithPath: anchor + ".json"), options: .atomic)
      } catch { return RemoteError(message: error.localizedDescription) }
      editSidebar(in: project.id) { $0.setCopies(($0.copies ?? []) + [copy]) }
      return nil
    }
  }

  private func copyNote(_ anchor: String) -> RemoteLocation? {
    guard RemoteAnchor.isAnchor(anchor), let data = try? Data(contentsOf: URL(fileURLWithPath: anchor + ".json"))
    else { return nil }
    return try? JSONDecoder().decode(RemoteLocation.self, from: data)
  }

  /// Forgets the link. Nothing on the device changes, and linking the folder again brings its
  /// chats back.
  func removeCopy(_ copy: RemoteCopy, from project: Project) {
    editSidebar(in: project.id) { $0.setCopies(($0.copies ?? []).filter { $0.id != copy.id }) }
  }

  func threads(using copy: RemoteCopy, in project: Project) -> [ThreadInfo] {
    threads.filter { $0.projectID == project.id && !$0.isHidden && $0.isRemote
      && ($0.cwd as NSString).lastPathComponent == copy.id.uuidString }
  }

  // MARK: - Starting there

  /// Branches a new device chat of `project` can't use: this repository's, and those of its
  /// other device chats. Two devices would otherwise both make the same name from the same
  /// message, and only one of them could be brought back here.
  func deviceBranches(of project: Project) -> [String] {
    threads.filter { $0.projectID == project.id && $0.isRemote }.compactMap(\.branch)
  }

  /// A worktree on the device for a new thread, on `branch` (settled against this Mac's
  /// branches by the caller; `spare` is tried once if the device already has that one).
  func placeOnDevice(_ target: DeviceCopy, project: Project, branch: String, spare: String, includingEdits: Bool)
    async -> Result<DevicePlacement, RemoteError> {
    let repo = project.path, support = anchorDir, skills = projectSkills.store
    return await Task.detached(priority: .userInitiated) {
      func make(_ branch: String) -> Result<DevicePlacement, RemoteError> {
        RemoteGit.createWorktree(repo: repo, copy: target.copy, device: target.device, branch: branch,
          changes: includingEdits ? .all : .none, skills: skills).flatMap { wt in
          do { return .success(DevicePlacement(anchor: try RemoteAnchor.prepare(target.copy, in: support), worktree: wt)) }
          catch {
            _ = RemoteGit.removeWorktree(wt, on: target.device)
            return .failure(RemoteError(message: error.localizedDescription))
          }
        }
      }
      let first = make(branch)
      if case .failure(let e) = first, e.message.contains("already exists"), spare != branch { return make(spare) }
      return first
    }.value
  }

  /// Takes back a placement whose thread was never made.
  func discard(_ placement: DevicePlacement, on target: DeviceCopy) async -> String? {
    guard let path = placement.path, let branch = placement.branch, let base = placement.baseSHA,
      let start = placement.baselineSHA else { return nil }
    let wt = RemoteGit.Worktree(copy: target.copy, path: path, branch: branch, baseSHA: base, baselineSHA: start)
    if case .failure(let e) = await Task.detached(operation: { RemoteGit.removeWorktree(wt, on: target.device) }).value {
      return e.message
    }
    return nil
  }

  // MARK: - Bringing work back

  /// The worktree made on a device for `thread`, and the device. Nil for any other thread.
  func deviceWorktree(of thread: ThreadInfo) -> (worktree: RemoteGit.Worktree, device: RemoteDevice)? {
    guard thread.isRemote, let path = thread.remotePath, let branch = thread.branch, let base = thread.worktreeBaseSHA,
      let start = thread.worktreeBaselineSHA, let device = device(for: thread),
      let copy = project(for: thread)?.copies?.first(where: { $0.id.uuidString == (thread.cwd as NSString).lastPathComponent })
    else { return nil }
    return (RemoteGit.Worktree(copy: copy, path: path, branch: branch, baseSHA: base, baselineSHA: start), device)
  }

  /// Subagents' work lands through their parent (`finish_agent_worktree`).
  func canBringBranchHere(_ thread: ThreadInfo) -> Bool {
    config.remoteDevicesEnabled && !thread.isSubagent && deviceWorktree(of: thread) != nil && !bringingBranch.contains(thread.id)
  }

  /// Whether anything but `leaving` works in `wt`: a project open on it (its own, or one that has
  /// it as a copy), or a thread, archived ones and subagents included. By device and path, since
  /// the same folder has another anchor in each project.
  private func isUsed(_ wt: RemoteGit.Worktree, on device: RemoteDevice, besides leaving: Set<UUID>) -> Bool {
    func inside(_ place: RemoteLocation?, _ path: String?) -> Bool {
      // Two entries in Settings can be one machine.
      guard let place, place.deviceID == device.id
        || config.devices.contains(where: { $0.id == place.deviceID && $0.isSameMachine(as: device) }) else { return false }
      let path = path ?? place.path
      return path == wt.path || path.hasPrefix(wt.path + "/")
    }
    return projects.contains { p in inside(p.remote, nil) || (p.copies ?? []).contains { inside($0.location, nil) } }
      || threads.contains { !leaving.contains($0.id) && $0.isRemote && inside(location(of: $0), $0.remotePath) }
  }

  /// Device worktrees that go with `leaving`: only ones nothing that stays still works in.
  func deviceWorktrees(leavingWith leaving: [ThreadInfo]) -> [(thread: ThreadInfo, worktree: RemoteGit.Worktree, device: RemoteDevice)] {
    let ids = Set(leaving.map(\.id))
    var seen: Set<String> = []
    return leaving.compactMap { thread in
      guard let (wt, device) = deviceWorktree(of: thread), seen.insert("\(device.id)\n" + wt.path).inserted,
        !isUsed(wt, on: device, besides: ids)
      else { return nil }
      return (thread, wt, device)
    }
  }

  /// What deleting `leaving` does on devices, for a confirmation. Empty when nothing.
  func deviceDeletionNote(for leaving: [ThreadInfo]) -> String {
    let there = deviceWorktrees(leavingWith: leaving)
    guard !there.isEmpty else { return "" }
    let names = Set(there.map(\.device.displayName)).sorted().joined(separator: ", ")
    let what = there.count == 1 ? "1 worktree" : "\(there.count) worktrees"
    guard config.remoteDevicesEnabled else {
      return " \(what) on \(names) \(there.count == 1 ? "is" : "are") left there, because Remote Devices is off."
    }
    return " It also removes \(what) on \(names). Branches are kept there, and uncommitted work is saved to a walrus-wt-delete branch."
  }

  /// The device itself makes sure that the `deleted` threads' agents are gone. The branch stays on the device, and so do uncommitted edits, on
  /// a branch of their own. The threads are gone by now, so anything left behind is only
  /// known from the notification. With Remote Devices off nothing may connect: the worktrees
  /// stay, said once for the whole batch.
  func removeDeviceWorktrees(
    _ targets: [(thread: ThreadInfo, worktree: RemoteGit.Worktree, device: RemoteDevice)], of deleted: [UUID] = [],
    after stopped: [Task<Void, Never>]
  ) {
    guard !targets.isEmpty else { return }
    guard config.remoteDevicesEnabled else { return noteLeft(targets) }
    guard !Snapshots.isIsolatedRun else { return }
    Task {
      for task in stopped { await task.value }
      for (n, (thread, wt, device)) in targets.enumerated() {
        // The agents took a while to stop, and each removal takes a while too.
        guard config.remoteDevicesEnabled else { return noteLeft(Array(targets[n...])) }
        guard config.devices.contains(where: { $0.id == device.id && $0.destination == device.destination && $0.port == device.port }),
          !isUsed(wt, on: device, besides: [])
        else { continue }
        switch await Task.detached(priority: .utility, operation: { RemoteGit.removeWorktree(wt, on: device, endingAgentsOf: deleted) }).value {
        case .success(nil): break
        case .success(let saved?):
          postNotification(AppNotification(
            kind: .finished, title: "Saved work from “\(thread.title)”",
            body: "Branch \(saved) in \(wt.copy.location.path) on \(device.displayName) has its uncommitted changes.",
            agent: thread.agent))
        case .failure(let e) where e.message.contains("worktree is missing"): break  // removed already
        case .failure(let e):
          postNotification(AppNotification(
            kind: .error, title: "“\(thread.title)” left its worktree on \(device.displayName)",
            body: "\(wt.path)\n\(e.message)", agent: thread.agent))
        }
      }
    }
  }

  private func noteLeft(_ targets: [(thread: ThreadInfo, worktree: RemoteGit.Worktree, device: RemoteDevice)]) {
    let paths = targets.map { "\($0.worktree.path) on \($0.device.displayName)" }
    postNotification(AppNotification(
      kind: .finished,
      title: targets.count == 1 ? "“\(targets[0].thread.title)” left its worktree on \(targets[0].device.displayName)"
        : "\(targets.count) worktrees were left on your devices",
      body: "Remote Devices is off, so Walrus didn’t connect. " + paths.joined(separator: ", "),
      agent: targets[0].thread.agent))
  }

  // MARK: - Turns that kept going

  /// Turns the agent went on with while Walrus was closed. Connecting shows one that is still
  /// running, and finishes (and notifies about) one that has ended.
  func reconnectDeviceTurns() {
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    for thread in threads where thread.remoteTurn == true && !thread.archived && !thread.isHidden
      && unavailableAgentMessage(for: thread) == nil {
      Task { await loadSession(for: thread, priority: .utility)?.connect() }
    }
  }
}
