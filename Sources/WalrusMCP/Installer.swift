import AppKit
import Foundation
import WalrusCore

/// Address only the installed copy being replaced. Older builds safely ignore the
/// request and the installer leaves their bundle and running work in place.
func prepareInstalledAppForUpdate(at path: String) throws {
  let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
  guard let identifier = Bundle(url: target)?.bundleIdentifier else { return }
  let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    .filter { $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == target.path }
  for app in running {
    let pid = app.processIdentifier
    try SessionHostClient.requestUpdate(for: pid)
    let deadline = Date().addingTimeInterval(20)
    while kill(pid, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
    if kill(pid, 0) == 0 || errno != ESRCH {
      throw NSError(domain: "Walrus", code: 1, userInfo: [NSLocalizedDescriptionKey:
        "Walrus is still running. If it predates session handoff, let its work finish, quit it, and run the installer again."])
    }
  }
}

/// A surviving host can launch another MCP helper while the GUI is closed. Swap complete
/// bundles on the destination volume so that executable path is always usable.
func replaceInstalledApp(from sourcePath: String, at destinationPath: String) throws {
  let fm = FileManager.default
  let source = URL(fileURLWithPath: sourcePath)
  let destination = URL(fileURLWithPath: destinationPath)
  guard let identifier = Bundle(url: source)?.bundleIdentifier,
    !fm.fileExists(atPath: destination.path) || Bundle(url: destination)?.bundleIdentifier == identifier else {
    throw CocoaError(.fileWriteInvalidFileName)
  }
  let temporary = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
    appropriateFor: destination, create: true)
  defer { try? fm.removeItem(at: temporary) }
  let staged = temporary.appendingPathComponent(destination.lastPathComponent)
  try fm.copyItem(at: source, to: staged)
  if fm.fileExists(atPath: destination.path) {
    guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  } else {
    try fm.moveItem(at: staged, to: destination)
  }
}
