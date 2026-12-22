import AppKit
import SwiftUI
import WalrusCore

/// Theme selection: the Settings → Appearance pane (theme picker, accent, density) and the
/// picker grid on its own, rendered in whichever theme `WALRUS_SNAPSHOT_THEME` selects.
@MainActor
enum ThemeSnapshots: SnapshotArea {
  /// Check both ends of the tint and desktop ranges. With bounded sRGB mixing, any
  /// other tint or wallpaper lies between these luminance extremes.
  static func checkContrast() {
    var minimumText = Double.infinity
    var minimumSecondary = Double.infinity
    for base in ThemePalette.all where base.adjustableSurfaces || base.artwork != nil {
      let materials = base.adjustableSurfaces ? WindowMaterial.allCases : [base.material]
      let tints: [String?] = base.adjustableSurfaces ? [nil, "#000000", "#FFFFFF"] : [nil]
      for material in materials {
        for tint in tints {
          let p = base.applying(ThemeSurfaceOptions(material: material, tintHex: tint))
          var surfaces = [p.bg, p.sidebar, p.panel, p.raised, p.selected]
          for desktop in [Color.white, .black] {
            surfaces.append(desktop.mixed(with: p.bg, fraction: p.windowOpacity))
            if material == .glass {
              for role in [SurfaceRole.floating, .panel, .popover, .controls] {
                surfaces.append(desktop.mixed(with: role.chromeFill(in: p), fraction: role.chromeOpacity(in: p)))
              }
            }
          }
          let accents = [p.defaultAccent, .white, .black].map(p.readableAccent)
          let foregrounds = [p.textDim, p.textMuted, p.textFaint, p.green, p.red, p.amber, p.blue, p.purple, p.cyan] + accents
          let syntax = p.isLight ? SyntaxHighlight.Colors.light : .dark
          let codeInks = [syntax.keyword, syntax.string, syntax.comment, syntax.number, syntax.type, syntax.attr,
                          syntax.key, syntax.inlineCode]
          func ratio(_ ink: Color, over surface: Color) -> Double {
            let l = ink.luminance, background = surface.luminance
            return (max(l, background) + 0.05) / (min(l, background) + 0.05)
          }
          let codeMinimum = [p.bg, p.sidebar, p.panel, p.raised, p.selected].flatMap { surface in
            codeInks.map { ratio($0, over: surface) }
          }.min()!
          for surface in surfaces {
            let body = ratio(p.text, over: surface)
            let chips = accents.map { ratio($0, over: surface.mixed(with: $0, fraction: 0.18)) }
            let secondary = (foregrounds.map { ratio($0, over: surface) } + chips).min()!
            minimumSecondary = min(minimumSecondary, secondary, codeMinimum)
            guard body >= 7, secondary >= 4.5, codeMinimum >= 4.5 else {
              print("theme-contrast failed for \(p.name) \(material) \(tint ?? "original"): \(body), \(secondary), code \(codeMinimum)")
              exit(1)
            }
            minimumText = min(minimumText, body)
          }
        }
      }
    }
    print(String(format: "theme-contrast minimum: primary %.2f, secondary/status/accent/code %.2f", minimumText, minimumSecondary))
  }

  static func render(_ r: Snapshots.Renderer) {
    let id = ThemeState.shared.selectedID

    // The Settings window draws a system background, not the theme's.
    r.shot("settings-appearance-\(id)", CGSize(width: 660, height: 2700), settle: 0.3) {
      AppearanceSettings()
        .background(Color(nsColor: .windowBackgroundColor))
    }
    // App icon with custom colors: the color rows, gradient and glow controls.
    let savedIcon = r.model.config.appIcon
    var custom = AppIconSettings()
    custom.glyph = "headphones"
    custom.palette = AppIconSettings.customPalette
    custom.background = "#6E56CF"
    custom.backgroundEnd = "#2A1F5C"
    custom.ink = "#7CFFB2"
    custom.glow = 0.5
    r.model.config.appIcon = custom
    r.shot("settings-app-icon-custom-\(id)", CGSize(width: 660, height: 1000), settle: 0.3) {
      Form { AppIconSettingsSections() }.formStyle(.grouped)
        .background(Color(nsColor: .windowBackgroundColor))
    }
    r.model.config.appIcon = savedIcon
    r.shot("theme-picker-\(id)", CGSize(width: 600, height: 1300), settle: 0.3) {
      ThemePicker()
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor))
    }
    r.shot("theme-mock-large-\(id)", CGSize(width: 480, height: 300)) {
      ThemeMock(palette: Theme.palette, accent: Theme.accent)
    }
  }
}
