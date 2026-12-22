import SwiftUI
import WalrusCore

/// Text first, then the active theme's colors, then the themes themselves: the short controls
/// people come back to stay above the long grid.
struct AppearanceSettings: View {
  @Environment(AppModel.self) private var model

  /// The active theme's own accent first, then the presets (minus any duplicate of it).
  private var swatches: [(name: String, hex: String)] {
    let theme = ThemePalette.resolve(model.config.appearance)
    let own = (name: "\(theme.name) default", hex: theme.accentHex)
    return [own] + Theme.accentPresets.filter { $0.hex.caseInsensitiveCompare(own.hex) != .orderedSame }
  }

  var body: some View {
    @Bindable var model = model
    let palette = Theme.palette
    let system = model.config.appearance == ThemePalette.systemID
    SettingsPage {
      SettingsSection("Text and spacing") {
        SettingSizeSlider(id: .chatFontSize, value: $model.config.chatFontSize, range: 10...20)
        SettingCodeField(
          title: SettingID.codeFont.title, text: $model.config.monoFont,
          prompt: ThemeState.shared.ghosttyDetectedFont ?? "SF Mono (system default)")
          .setting(.codeFont)
        SettingToggle(.compactSidebar, isOn: $model.config.compact)
      }

      SettingsSection("Colors") {
        LabeledContent {
          HStack(spacing: 8) {
            ForEach(Array(swatches.enumerated()), id: \.element.hex) { i, swatch in
              let active = model.config.accentHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
              Button {
                model.config.accentHex = swatch.hex
              } label: {
                Circle()
                  .fill(Color(hexString: swatch.hex) ?? Theme.accent)
                  .frame(width: 18, height: 18)
                  .overlay(Circle().strokeBorder(Theme.text.opacity(0.15), lineWidth: 1))
                  .overlay(
                    Circle().strokeBorder(active ? Theme.text.opacity(0.75) : .clear, lineWidth: 1.5)
                      .padding(-3.5)
                  )
                  .padding(3.5)
              }
              .buttonStyle(.plain)
              .help(swatch.name)
              .accessibilityLabel(swatch.name)
              .accessibilityAddTraits(active ? .isSelected : [])
              if i == 0 { Hairline(vertical: true).frame(height: 16) }
            }
            TextField("Accent hex", text: $model.config.accentHex, prompt: Text("#7C9CFF"))
              .labelsHidden()
              .font(Theme.mono(12))
              .multilineTextAlignment(.trailing)
              .frame(width: 70)
          }
        } label: {
          SettingLabel(.accentColor)
        }
        .setting(.accentColor)
        if palette.adjustableSurfaces {
          ThemeSurfaceControls(themeID: model.config.appearance).id(model.config.appearance)
        }
        Picker(selection: Binding(
          get: { ComponentFinish(rawValue: model.config.componentFinish)?.rawValue ?? "automatic" },
          set: { model.config.componentFinish = $0 }
        )) {
          Text("Theme default").tag("automatic")
          ForEach(ComponentFinish.allCases, id: \.self) { finish in
            Text(finish.rawValue.capitalized).tag(finish.rawValue)
          }
        } label: {
          SettingLabel(.componentFinish)
        }
        .setting(.componentFinish)
      }

      SettingsSection(
        SettingID.theme.title,
        note: system
          ? "Follows macOS: Walrus when it's dark, Daylight when it's light. Now showing \(palette.name)."
          : "\(palette.name): \(palette.tagline)"
      ) {
        ThemePicker().setting(.theme)
      }
    }
  }
}
