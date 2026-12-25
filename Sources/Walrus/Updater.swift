import Observation
import Sparkle
import SwiftUI

/// Sparkle auto-updates from GitHub Releases. The appcast is the latest release's `appcast.xml`
/// (SUFeedURL in Info.plist, written by scripts/bundle.sh) and every update zip is EdDSA-signed by
/// scripts/release.sh. Inactive when unbundled (`swift run`): there is no Info.plist feed.
@MainActor
@Observable
final class AppUpdater {
  static let shared = AppUpdater()

  /// Bundled builds only (Info.plist carries the feed URL and public key).
  let isAvailable: Bool
  private(set) var canCheckForUpdates = false
  @ObservationIgnored private let controller: SPUStandardUpdaterController?
  @ObservationIgnored private var observation: NSKeyValueObservation?

  @ObservationIgnored private let delegate = UpdateDelegate()

  enum RelaunchRequest { case commandLine, sparkle }

  func installFromCommandLine() {
    delegate.relaunchRequest = .commandLine
    NSApp.terminate(nil)
    delegate.relaunchRequest = nil
  }

  func takeRelaunchRequest() -> RelaunchRequest? {
    defer { delegate.relaunchRequest = nil }
    return delegate.relaunchRequest
  }

  var onSparkleRelaunchAborted: (() -> Void)? {
    get { delegate.onRelaunchAborted }
    set { delegate.onRelaunchAborted = newValue }
  }

  private init() {
    let info = Bundle.main.infoDictionary ?? [:]
    // The menu's update button creates this even in an isolated run: never start Sparkle there.
    isAvailable = !Snapshots.isIsolatedRun && info["SUFeedURL"] != nil && info["SUPublicEDKey"] != nil
    guard isAvailable else {
      controller = nil
      return
    }
    let c = SPUStandardUpdaterController(
      startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil)
    controller = c
    canCheckForUpdates = c.updater.canCheckForUpdates
    observation = c.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] u, _ in
      let can = u.canCheckForUpdates
      Task { @MainActor in self?.canCheckForUpdates = can }
    }
  }

  func checkForUpdates() { controller?.checkForUpdates(nil) }

  var automaticallyChecks: Bool {
    get {
      access(keyPath: \.automaticallyChecks)
      return controller?.updater.automaticallyChecksForUpdates ?? false
    }
    set {
      withMutation(keyPath: \.automaticallyChecks) {
        controller?.updater.automaticallyChecksForUpdates = newValue
      }
    }
  }

  var automaticallyDownloads: Bool {
    get {
      access(keyPath: \.automaticallyDownloads)
      return controller?.updater.automaticallyDownloadsUpdates ?? false
    }
    set {
      withMutation(keyPath: \.automaticallyDownloads) {
        controller?.updater.automaticallyDownloadsUpdates = newValue
      }
    }
  }

  var lastCheck: Date? { controller?.updater.lastUpdateCheckDate }

  static var currentVersion: String {
    let info = Bundle.main.infoDictionary ?? [:]
    let short = info["CFBundleShortVersionString"] as? String ?? "dev"
    let build = info["CFBundleVersion"] as? String
    // 0.x is beta until 1.0.
    let label = short.hasPrefix("0.") ? short + " beta" : short
    return build.map { "\(label) (\($0))" } ?? label
  }
}

/// Sent just before the installer requests termination; a mere download must not affect Quit.
@MainActor
private final class UpdateDelegate: NSObject, SPUUpdaterDelegate {
  var relaunchRequest: AppUpdater.RelaunchRequest?
  var onRelaunchAborted: (() -> Void)?
  func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunchRequest = .sparkle }
  func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { abortRelaunch() }
  func userDidCancelDownload(_ updater: SPUUpdater) { abortRelaunch() }

  private func abortRelaunch() {
    if relaunchRequest == .sparkle { relaunchRequest = nil }
    let cancel = onRelaunchAborted
    onRelaunchAborted = nil
    cancel?()
  }
}

struct CheckForUpdatesButton: View {
  @State private var updater = AppUpdater.shared
  var body: some View {
    Button("Check for Updates…") { updater.checkForUpdates() }
      .disabled(!updater.isAvailable || !updater.canCheckForUpdates)
  }
}
