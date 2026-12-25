import Foundation
import WalrusCore

/// Projects on other machines. Features that work on a checkout ask `isRemote` first;
/// `Project.path` is an empty `RemoteAnchor`, so anything that forgets stays out of real folders.
extension AppModel {
  /// Ends agents on an unreachable device later, from a process that can outlive Walrus.
  func allowDeviceErrands() {
    guard !Snapshots.isIsolatedRun else { return }
    RemoteLink.setAllowed(config.remoteDevicesEnabled, in: stateDir)
  }

  /// The device a project is on; nil for a local project, or when the device was removed.
  func device(for project: Project?) -> RemoteDevice? { device(at: project?.remote) }

  /// A local project can have threads on several devices.
  func location(of thread: ThreadInfo) -> RemoteLocation? { project(for: thread)?.location(ofAnchor: thread.cwd) }

  /// Nil on this Mac, or when the device or its copy was removed.
  func device(for thread: ThreadInfo) -> RemoteDevice? { device(at: location(of: thread)) }

  private func device(at place: RemoteLocation?) -> RemoteDevice? {
    guard let id = place?.deviceID else { return nil }
    return config.devices.first { $0.id == id }
  }

  /// The project's folder as the user knows it: here, or on its device.
  func displayPath(_ project: Project) -> String {
    project.isRemote ? project.remote?.path ?? "Unknown device" : (project.path as NSString).abbreviatingWithTildeInPath
  }

  /// `folder` is absolute, from `RemoteConnection.folder`. Throws when its anchor can't be created.
  func addRemoteProject(on device: RemoteDevice, folder: String) throws {
    let place = RemoteLocation(deviceID: device.id, path: folder)
    if let existing = projects.first(where: { $0.remote == place }) {
      // Called from a sheet, and a second one can't open over it.
      switchProject(existing.id)
      return
    }
    var p = Project.remote(on: device, folder: folder, in: stateDir)
    try RemoteAnchor.prepare(p)
    p.color = ProjectColors.next(for: projects)
    projects.append(p)
    switchProject(p.id)
    persist()
  }

  func projects(on device: RemoteDevice) -> [Project] { projects.filter { $0.remote?.deviceID == device.id } }
}
