import AppKit
import SwiftUI
import WalrusCore

/// Settings › App icon: pick a glyph (classic or a mascot) and its colors, from a preset
/// palette, the theme accent, or custom colors. Changes apply live to the Dock and menu bar.
struct AppIconSettingsPage: View {
  @Environment(AppModel.self) private var model

  private var settings: AppIconSettings { model.config.appIcon }
  private var look: AppIconLook { AppIconLook(settings, accentHex: model.config.accentHex) }

  var body: some View {
    SettingsPage {
      SettingsSection(note: "Shown in the Dock, Finder, the app switcher and the menu bar.") {
        AppIconPreview(glyph: AppIconGlyph.resolve(settings.glyph), look: look)
      }

      SettingsSection(SettingID.iconColors.title) {
        PaletteRow().setting(.iconColors)
        if settings.palette == AppIconSettings.customPalette {
          CustomIconColors()
        }
      }

      let selected = AppIconGlyph.resolve(settings.glyph)
      ForEach(AppIconGlyph.groups, id: \.id) { group in
        SettingsSection(group.name) {
          let grid = GlyphGrid(glyphs: group.glyphs, look: look, selected: selected) {
            model.config.appIcon.glyph = $0.id
          }
          // Search lands on the first group.
          if group.id == AppIconGlyph.groups.first?.id { grid.setting(.iconGlyph) } else { grid }
        }
      }
    }
  }
}

/// The current icon large, with the menu bar glyph on a light and a dark bar.
private struct AppIconPreview: View {
  let glyph: AppIconGlyph
  let look: AppIconLook

  var body: some View {
    HStack(spacing: 16) {
      Image(nsImage: look.image(glyph, size: 80)).frame(width: 80, height: 80)
      VStack(alignment: .leading, spacing: 6) {
        Text(glyph.name).font(Theme.ui(14, .semibold))
        Text(glyph.detail).settingsNote()
        HStack(spacing: 0) {
          ForEach([false, true], id: \.self) { dark in
            Image(nsImage: glyph.menuBarIcon).renderingMode(.template)
              .foregroundStyle(dark ? Color.white : Color.black)
              .frame(width: 44, height: 24)
              .background(dark ? Color(white: 0.16) : Color(white: 0.92))
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .padding(.top, 2)
        .help("Menu bar icon")
      }
      Spacer()
    }
  }
}

private struct GlyphGrid: View {
  let glyphs: [AppIconGlyph]
  let look: AppIconLook
  let selected: AppIconGlyph
  let select: (AppIconGlyph) -> Void

  var body: some View {
    AdaptiveGrid(minimum: 68, maximum: 92, spacing: 8) {
      ForEach(glyphs) { glyph in
        GlyphTile(glyph: glyph, look: look, selected: glyph == selected) { select(glyph) }
      }
    }
    .padding(.vertical, 4)
  }
}

private struct GlyphTile: View {
  let glyph: AppIconGlyph
  let look: AppIconLook
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      VStack(spacing: 4) {
        Image(nsImage: look.image(glyph, size: 56))
          .frame(width: 56, height: 56)
          .padding(3)
          .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
              .strokeBorder(selected ? Theme.accent : hovering ? Theme.text.opacity(0.2) : .clear, lineWidth: 2)
          )
        Text(glyph.name).font(Theme.ui(10)).lineLimit(1).truncationMode(.tail)
          .foregroundStyle(selected ? Theme.text : Theme.textMuted)
      }
      .frame(maxWidth: .infinity)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("\(glyph.name): \(glyph.detail)")
    .accessibilityLabel("\(glyph.name) icon")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// Preset palettes, the theme accent and Custom, as swatches.
private struct PaletteRow: View {
  @Environment(AppModel.self) private var model

  private var entries: [(id: String, name: String, look: AppIconLook?)] {
    AppIconPalette.presets.map { ($0.id, $0.name, AppIconLook($0)) }
      + [
        (AppIconSettings.accentPalette, "Theme accent", AppIconLook(AppIconLook.accentPalette(model.config.accentHex))),
        (AppIconSettings.customPalette, "Custom", nil),
      ]
  }

  var body: some View {
    let current = model.config.appIcon.palette
    let known = AppIconPalette.preset(current) != nil
      || current == AppIconSettings.accentPalette || current == AppIconSettings.customPalette
    AdaptiveGrid(minimum: 30, maximum: 34, spacing: 2) {
      ForEach(entries, id: \.id) { entry in
        let selected = entry.id == current || (!known && entry.id == AppIconPalette.classic.id)
        Button { select(entry.id) } label: {
          PaletteSwatch(look: entry.look, selected: selected)
        }
        .buttonStyle(.plain)
        .help(entry.name)
        .accessibilityLabel("\(entry.name) colors")
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .padding(.vertical, 4)
  }

  /// Switching to Custom starts from the colors on screen, so it reads as "edit these".
  private func select(_ id: String) {
    var icon = model.config.appIcon
    if id == AppIconSettings.customPalette, icon.palette != id {
      let look = AppIconLook(icon, accentHex: model.config.accentHex)
      icon.background = look.background.first.map(ColorHex.string) ?? icon.background
      icon.backgroundEnd = look.background.count > 1 ? ColorHex.string(look.background[1]) : ""
      icon.ink = ColorHex.string(look.ink)
      icon.glow = look.glow
    }
    icon.palette = id
    model.config.appIcon = icon
  }
}

private struct PaletteSwatch: View {
  /// nil draws the Custom swatch.
  let look: AppIconLook?
  let selected: Bool

  var body: some View {
    ZStack {
      if let look {
        Circle().fill(LinearGradient(colors: look.background.count > 1 ? look.background : [look.background[0], look.background[0]], startPoint: .top, endPoint: .bottom))
        Circle().fill(look.ink).frame(width: 8, height: 8)
      } else {
        Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple, .red], center: .center))
        Image(systemName: "slider.horizontal.3").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
      }
    }
    .frame(width: 24, height: 24)
    .overlay(Circle().strokeBorder(Theme.text.opacity(0.15), lineWidth: 1))
    .overlay(Circle().strokeBorder(selected ? Theme.text.opacity(0.75) : .clear, lineWidth: 1.5).padding(-3.5))
    .padding(3.5)
  }
}

/// Background, optional gradient, glyph color and glow, each with quick tint swatches.
private struct CustomIconColors: View {
  @Environment(AppModel.self) private var model

  static let backgroundTints: [UInt32] = [
    0x121212, 0x2C2C2E, 0xF5F5F7, 0x0A2540, 0x1565C0, 0x6E56CF, 0xD63E78, 0xE8502E, 0xE39B1B, 0x2E7D4F, 0x0F766E,
  ]
  static let inkTints: [UInt32] = [
    0xFFFFFF, 0xFFF3E6, 0x121212, 0x16324D, 0x7CFFB2, 0x7CD4FF, 0xFF8FB8, 0xFFD976, 0xC3B5FF,
  ]

  var body: some View {
    @Bindable var model = model
    colorRow("Background", hex: $model.config.appIcon.background, tints: Self.backgroundTints)
    Toggle("Gradient", isOn: Binding(
      get: { !model.config.appIcon.backgroundEnd.isEmpty },
      set: { on in
        model.config.appIcon.backgroundEnd = on ? ColorHex.string(Self.darker(model.config.appIcon.background)) : ""
      }))
    if !model.config.appIcon.backgroundEnd.isEmpty {
      colorRow("Gradient end", hex: $model.config.appIcon.backgroundEnd, tints: Self.backgroundTints)
    }
    colorRow("Walrus drawing", hex: $model.config.appIcon.ink, tints: Self.inkTints)
    LabeledContent("Glow") {
      Slider(value: $model.config.appIcon.glow, in: 0...1).frame(maxWidth: 220)
    }
  }

  private func colorRow(_ label: String, hex: Binding<String>, tints: [UInt32]) -> some View {
    LabeledContent(label) {
      HStack(spacing: 6) {
        ForEach(tints, id: \.self) { tint in
          let active = hex.wrappedValue.caseInsensitiveCompare(ColorHex.string(tint)) == .orderedSame
          Button { hex.wrappedValue = ColorHex.string(tint) } label: {
            Circle().fill(Color(hex: tint)).frame(width: 16, height: 16)
              .overlay(Circle().strokeBorder(Theme.text.opacity(0.15), lineWidth: 1))
              .overlay(Circle().strokeBorder(active ? Theme.text.opacity(0.75) : .clear, lineWidth: 1.5).padding(-3))
              .padding(3)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(ColorHex.string(tint))
        }
        ColorPicker(label, selection: Binding(
          get: { Color(hexString: hex.wrappedValue) ?? .black },
          set: { hex.wrappedValue = ColorHex.string($0) }
        ), supportsOpacity: false)
        .labelsHidden()
      }
    }
  }

  private static func darker(_ hex: String) -> Color {
    let base = NSColor(Color(hexString: hex) ?? .black).usingColorSpace(.sRGB) ?? .black
    return Color(nsColor: base.blended(withFraction: 0.4, of: .black) ?? base)
  }
}

enum ColorHex {
  static func string(_ hex: UInt32) -> String { String(format: "#%06X", hex & 0xFFFFFF) }

  static func string(_ color: Color) -> String {
    guard let c = NSColor(color).usingColorSpace(.sRGB) else { return "#000000" }
    func byte(_ v: CGFloat) -> UInt32 { UInt32((min(1, max(0, v)) * 255).rounded()) }
    return string(byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent))
  }
}
