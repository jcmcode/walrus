import SwiftUI

/// Logo sheet: every agent mark at 9–64pt, brand, tinted, and on a raised chip, in the active theme.
@MainActor
enum LogoSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    r.shot("logos", CGSize(width: 560, height: 520)) {
      VStack(alignment: .leading, spacing: 14) {
        ForEach(["claude", "codex", "agy", "grok", "cursor", "other"], id: \.self) { a in
          HStack(spacing: 18) {
            Text(a).font(Theme.mono(11)).foregroundStyle(Theme.textDim).frame(width: 50, alignment: .leading)
            ForEach([9, 12, 16, 24, 32, 64] as [CGFloat], id: \.self) { s in AgentLogo(agent: a, size: s) }
            Rectangle().fill(Theme.textMuted).frame(width: 1, height: 30)
            AgentLogo(agent: a, size: 24, color: Theme.textDim)
            AgentLogo(agent: a, size: 24)
              .padding(4).background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          }
        }
      }.padding(20)
    }
    // App icons: a sheet per group, every glyph in the classic colors with its menu bar glyph on
    // a light and a dark bar, then a few glyphs in every palette.
    for group in AppIconGlyph.groups {
      let rows = CGFloat((group.glyphs.count + 7) / 8)
      r.shot("app-icons-\(group.id)", CGSize(width: 900, height: 40 + rows * 132)) {
        AdaptiveGrid(minimum: 100, maximum: 110, spacing: 8) {
          ForEach(group.glyphs) { glyph in
            VStack(spacing: 4) {
              Image(nsImage: AppIconLook(AppIconPalette.classic).image(glyph, size: 80))
              HStack(spacing: 0) {
                ForEach([false, true], id: \.self) { dark in
                  Image(nsImage: glyph.menuBarIcon).renderingMode(.template)
                    .foregroundStyle(dark ? Color.white : Color.black)
                    .frame(width: 32, height: 22)
                    .background(dark ? Color(white: 0.15) : Color(white: 0.92))
                }
              }
              Text(glyph.name).font(Theme.mono(9.5)).foregroundStyle(Theme.textDim).lineLimit(1)
            }
          }
        }.padding(20)
      }
    }
    r.shot("app-icon-palettes", CGSize(width: 1900, height: 280)) {
      let samples = ["classic", "filled-kawaii", "cozy-scarf", "headphones"].map(AppIconGlyph.resolve)
      let palettes = AppIconPalette.presets + [AppIconLook.accentPalette("#7C9CFF")]
      VStack(alignment: .leading, spacing: 4) {
        ForEach(samples) { glyph in
          HStack(spacing: 2) {
            ForEach(palettes) { palette in
              Image(nsImage: AppIconLook(palette).image(glyph, size: 52))
            }
          }
        }
      }.padding(20)
    }
  }
}
