import AppKit
import SwiftUI
import WalrusCore

/// Offscreen snapshots for Settings › Devices and Add Remote Project. Uses synthetic data
/// only and refuses all live SSH connections.
@MainActor
enum DevicesSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    RemoteConnection.refuse("Snapshots must not connect over SSH.")
    defer { RemoteConnection.refuse(nil) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-devices-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }

    let m = Snapshots.scratchModel(in: dir)
    var config = WalrusConfig()
    config.appearance = r.model.config.appearance
    config.accentHex = ThemePalette.resolve(config.appearance).accentHex
    config.remoteDevicesEnabled = false
    m.config = config
    let theme = config.appearance
    let s = Snapshots.Renderer(dir: r.dir, model: m)

    // 1. Settings › Devices page when off (default): only the switch and its explanation show.
    s.shot(
      "devices-settings-off-\(theme)",
      CGSize(width: SettingsView.size.width, height: SettingsView.size.height), settle: 0.4
    ) {
      SettingsView(previewTab: .devices)
    }

    // Verify search finds the switch while off, and hides deviceList.
    for query in ["ssh", "server", "remote"] {
      let hits = SettingID.search(query, in: m.config)
      check(hits.contains(.remoteDevices), "off: “\(query)” finds remoteDevices")
      check(!hits.contains(.deviceList), "off: “\(query)” hides deviceList")
    }

    // Turn Remote Devices on for the rest of the setup flow snapshots.
    m.config.remoteDevicesEnabled = true

    // 2. Empty Settings › Devices page (enabled, no devices yet).
    s.shot(
      "devices-settings-empty-\(theme)",
      CGSize(width: SettingsView.size.width, height: SettingsView.size.height), settle: 0.4
    ) {
      SettingsView(previewTab: .devices)
    }

    // Populate synthetic devices (RFC 5737 TEST-NET-3 addresses and example.com only).
    var buildBox = RemoteDevice(
      name: "Build Box", destination: "dev@build.example.com", port: 2222, identityFile: "~/.ssh/id_ed25519")
    buildBox.agents = ["claude", "codex"]
    buildBox.lastChecked = Date().addingTimeInterval(-300)

    var gpuBox = RemoteDevice(name: "GPU Runner", destination: "dev@203.0.113.42")
    gpuBox.agents = []
    gpuBox.lastChecked = Date().addingTimeInterval(-7200)

    let staging = RemoteDevice(destination: "staging.example.com")
    m.config.devices = [buildBox, gpuBox, staging]

    // 3. Settings › Devices page with devices.
    s.shot(
      "devices-settings-list-\(theme)",
      CGSize(width: SettingsView.size.width, height: SettingsView.size.height), settle: 0.4
    ) {
      SettingsView(previewTab: .devices)
    }

    // 4. Editor open (idle).
    s.shot("devices-settings-editor-\(theme)", CGSize(width: 624, height: 520), settle: 0.4) {
      DevicesSettings(expanded: buildBox.id)
    }

    // 5. Unknown host key confirmation ("Don’t Trust" instead of duplicate "Cancel").
    let unknownKey = RemoteHostKey(
      fingerprint: "SHA256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0",
      prompt: "The authenticity of host 'staging.example.com (203.0.113.17)' can't be established.\n"
        + "ED25519 key fingerprint is SHA256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0.\n"
        + "Are you sure you want to continue connecting (yes/no/[fingerprint])?")
    s.shot("devices-settings-unknown-host-\(theme)", CGSize(width: 624, height: 740), settle: 0.4) {
      DevicesSettings(expanded: staging.id, previewCheckState: .unknownHost(unknownKey))
    }

    // 6. Check succeeded: agents found, sign-in hint, informational older-Node note, collapsed install guide.
    let checkOK = RemoteCheck(
      os: "Linux", home: "/home/dev", node: "v18.19.0", hasNpm: true, agents: ["claude", "codex"])
    s.shot("devices-settings-check-ok-\(theme)", CGSize(width: 624, height: 740), settle: 0.4) {
      DevicesSettings(expanded: buildBox.id, previewCheckState: .succeeded(checkOK))
    }

    // 7. Check succeeded on a fresh VPS: no agents, no Node.js/npm → expanded install commands + npm note.
    let checkFreshVPS = RemoteCheck(
      os: "Linux", home: "/home/dev", node: nil, hasNpm: false, agents: [])
    s.shot("devices-settings-check-fresh-vps-\(theme)", CGSize(width: 624, height: 870), settle: 0.4) {
      DevicesSettings(expanded: gpuBox.id, previewCheckState: .succeeded(checkFreshVPS))
    }

    // 8. Check succeeded with Node 24 installed but npm missing → amber npm warning.
    let checkNoNpm = RemoteCheck(
      os: "Linux", home: "/home/dev", node: "v24.1.0", hasNpm: false, agents: ["claude"])
    s.shot("devices-settings-check-no-npm-\(theme)", CGSize(width: 624, height: 740), settle: 0.4) {
      DevicesSettings(expanded: buildBox.id, previewCheckState: .succeeded(checkNoNpm))
    }

    // 9. Check failed (authentication error).
    let checkFail = RemoteError(
      kind: .authentication,
      message: """
        GPU Runner didn’t accept a key from this Mac. Walrus signs in with SSH keys, not passwords. Check the user name in dev@203.0.113.42. If you sign in with a password now, run these in Terminal once:
        ssh-keygen -t ed25519
        ssh-copy-id dev@203.0.113.42
        If your key has a passphrase, also run: ssh-add --apple-use-keychain
        """)
    s.shot("devices-settings-check-failed-\(theme)", CGSize(width: 624, height: 720), settle: 0.4) {
      DevicesSettings(expanded: gpuBox.id, previewCheckState: .failed(checkFail))
    }

    // 10. Add Remote Project sheet with browsed folders.
    let folder = RemoteFolder(
      path: "/home/dev/projects/walrus-api",
      isRepository: true,
      folders: ["cmd", "docs", "internal", "migrations", "scripts"])
    s.shot("devices-add-sheet-\(theme)", CGSize(width: 520, height: 470), settle: 0.4) {
      AddRemoteProjectSheet(
        preview: .init(deviceID: buildBox.id, path: folder.path, folder: folder))
    }

    // 11. Add Remote Project sheet when folder is already in Walrus → "Already in Walrus" + "Open Project".
    let existingRemote = Project.remote(on: buildBox, folder: folder.path, in: dir)
    m.projects = [existingRemote]
    s.shot("devices-add-sheet-already-added-\(theme)", CGSize(width: 520, height: 470), settle: 0.4) {
      AddRemoteProjectSheet(
        preview: .init(deviceID: buildBox.id, path: folder.path, folder: folder))
    }
    m.projects = []

    // 12. Add Remote Project sheet with inline unknown host key card.
    s.shot("devices-add-sheet-unknown-host-\(theme)", CGSize(width: 520, height: 430), settle: 0.4) {
      AddRemoteProjectSheet(
        preview: .init(deviceID: staging.id, path: "~", unknownHostKey: unknownKey))
    }

    // 13. Add Remote Project sheet with disabled Add Project button (verifies light-theme contrast).
    s.shot("devices-add-sheet-disabled-add-\(theme)", CGSize(width: 520, height: 470), settle: 0.4) {
      AddRemoteProjectSheet(
        preview: .init(deviceID: buildBox.id, path: ""))
    }

    // 14. Add Remote Project sheet inline device creation (shows why Add Device is disabled).
    s.shot("devices-add-sheet-new-device-\(theme)", CGSize(width: 520, height: 340), settle: 0.4) {
      AddRemoteProjectSheet(preview: .init(addingDevice: true))
    }

    // Verify search keywords find both remoteDevices and deviceList when enabled.
    for query in ["ssh", "server", "remote"] {
      let hits = SettingID.search(query, in: m.config)
      check(hits.contains(.remoteDevices), "on: “\(query)” finds remoteDevices")
      check(hits.contains(.deviceList), "on: “\(query)” finds deviceList")
    }
  }

  private static func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL") devices: \(what)")
    if !ok { Snapshots.record("devices: \(what)") }
  }
}
