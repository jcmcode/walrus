import AppKit
import SwiftUI
import WalrusCore

/// Theme selection: the Settings → Appearance pane (theme picker, accent, density) and the
/// picker grid on its own, rendered in whichever theme `WALRUS_SNAPSHOT_THEME` selects.
@MainActor
enum ThemeSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-theme-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = AppModel(
      store: Store(
        stateURL: tmp.appendingPathComponent("state.json"), threadsDir: tmp.appendingPathComponent("threads")))
    // Mirror the snapshot theme into the preview config so the picker marks it selected.
    var cfg = m.config
    cfg.appearance = ThemeState.shared.selectedID
    cfg.accentHex = ThemePalette.resolve(cfg.appearance).accentHex
    m.config = cfg
    let pr = Snapshots.Renderer(dir: r.dir, model: m)
    let id = ThemeState.shared.selectedID

    // The Settings window draws a system background, not the theme's.
    pr.shot("settings-appearance-\(id)", CGSize(width: 660, height: 1600), settle: 0.3) {
      AppearanceSettings()
        .background(Color(nsColor: .windowBackgroundColor))
    }
    pr.shot("theme-picker-\(id)", CGSize(width: 600, height: 1300), settle: 0.3) {
      ThemePicker()
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor))
    }
    pr.shot("theme-mock-large-\(id)", CGSize(width: 480, height: 300)) {
      ThemeMock(palette: Theme.palette, accent: Theme.accent)
    }
  }
}
