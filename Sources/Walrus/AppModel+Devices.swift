import Foundation
import WalrusCore

/// Projects on other machines. Their files and Git repository are out of reach from here, so
/// features that work on a checkout ask `isRemote` first; `Project.path` is an empty
/// `RemoteAnchor`, which keeps anything that forgets to ask away from real folders.
extension AppModel {
  /// Agents still to be ended on a device that couldn't be reached are followed up by a process
  /// that can outlive Walrus. It stops when Remote Devices is off.
  func allowDeviceErrands() {
    guard !Snapshots.isIsolatedRun else { return }
    RemoteLink.setAllowed(config.remoteDevicesEnabled, in: store.stateURL.deletingLastPathComponent())
  }

  /// The device a project is on; nil for a local project, or when the device was removed.
  func device(for project: Project?) -> RemoteDevice? {
    guard let id = project?.remote?.deviceID else { return nil }
    return config.devices.first { $0.id == id }
  }

  /// Where a thread on a device works. A local project can have threads on several.
  func location(of thread: ThreadInfo) -> RemoteLocation? { project(for: thread)?.location(ofAnchor: thread.cwd) }

  /// The device `thread` runs on; nil on this Mac, or when that device or its copy was removed.
  func device(for thread: ThreadInfo) -> RemoteDevice? {
    guard let id = location(of: thread)?.deviceID else { return nil }
    return config.devices.first { $0.id == id }
  }

  /// The project's folder as the user knows it: here, or on its device.
  func displayPath(_ project: Project) -> String {
    project.isRemote ? project.remote?.path ?? "Unknown device" : (project.path as NSString).abbreviatingWithTildeInPath
  }

  /// Adds the project for `folder` (absolute, from `RemoteConnection.folder`) on `device`, or
  /// opens the one that is already there. Throws when its anchor can't be created.
  func addRemoteProject(on device: RemoteDevice, folder: String) throws {
    let place = RemoteLocation(deviceID: device.id, path: folder)
    if let existing = projects.first(where: { $0.remote == place }) {
      // Only that: this comes from a sheet, and a second one can't open over it.
      switchProject(existing.id)
      return
    }
    var p = Project.remote(on: device, folder: folder, in: store.stateURL.deletingLastPathComponent())
    try RemoteAnchor.prepare(p)
    p.color = ProjectColors.next(for: projects)
    projects.append(p)
    switchProject(p.id)
    persist()
  }

  /// Projects that stop working if `device` is removed.
  func projects(on device: RemoteDevice) -> [Project] { projects.filter { $0.remote?.deviceID == device.id } }
}
