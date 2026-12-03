import Observation
import Sparkle
import SwiftUI

/// Sparkle auto-updates from GitHub Releases. The appcast lives at the latest release's
/// `appcast.xml` (SUFeedURL in Info.plist, written by scripts/bundle.sh) and every update
/// zip is EdDSA-signed by scripts/release.sh.
///
/// Inactive when running unbundled (`swift run`): there is no Info.plist feed to read.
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
    // Isolated runs (snapshots, Status E2E) never start Sparkle, even from a bundled binary:
    // the menu's Check for Updates button creates this object on first render.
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

/// Sparkle sends this just before its installer requests termination. Merely
/// downloading an update must leave a subsequent user-initiated Quit alone.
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

/// App menu › Check for Updates…
struct CheckForUpdatesButton: View {
  @State private var updater = AppUpdater.shared
  var body: some View {
    Button("Check for Updates…") { updater.checkForUpdates() }
      .disabled(!updater.isAvailable || !updater.canCheckForUpdates)
  }
}

/// Settings › General › Updates.
struct UpdateSettingsSection: View {
  @State private var updater = AppUpdater.shared

  var body: some View {
    @Bindable var updater = updater
    Section("Updates") {
      LabeledContent("Version", value: AppUpdater.currentVersion)
      if updater.isAvailable {
        Toggle("Automatically check for updates", isOn: $updater.automaticallyChecks)
        Toggle("Automatically download and install updates", isOn: $updater.automaticallyDownloads)
          .disabled(!updater.automaticallyChecks)
        HStack {
          Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates)
          if let last = updater.lastCheck {
            Text("Last checked \(last.formatted(.relative(presentation: .named)))")
              .font(.callout).foregroundStyle(.secondary)
          }
        }
      } else {
        Text("Updates are available in the bundled app (scripts/bundle.sh), not `swift run` builds.")
          .font(.callout).foregroundStyle(.secondary)
      }
    }
  }
}
