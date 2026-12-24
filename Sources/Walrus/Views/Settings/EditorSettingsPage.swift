import AppKit
import SwiftUI
import WalrusCore

/// The built-in code editor's text and habits, with a few lines set the way it will set them.
/// (Which app files open in from Walrus is on the General page.)
struct EditorSettingsPage: View {
  @Environment(AppModel.self) private var model

  /// "12.5 pt", "13 pt".
  static func points(_ size: Double) -> String { "\(size.formatted(.number.precision(.fractionLength(0...1)))) pt" }

  var body: some View {
    @Bindable var model = model
    SettingsPage {
      SettingsSection("Text", note: "In the editor, ⌘+ and ⌘− change the size and ⌘0 puts it back.") {
        EditorTextSample(settings: model.config.editor)
        SettingCodeField(
          title: SettingID.editorFont.title, text: $model.config.editor.fontFamily,
          prompt: "Same as the code font")
          .setting(.editorFont)
        slider(.editorFontSize, $model.config.editor.fontSize, EditorSettings.sizes, step: 0.5, Self.points)
        slider(.editorLineHeight, $model.config.editor.lineHeight, EditorSettings.lineHeights, step: 0.05) {
          $0.formatted(.number.precision(.fractionLength(1...2))) + "×"
        }
      }
      SettingsSection("Lines") {
        SettingToggle(.editorWraps, isOn: $model.config.editor.wraps)
        SettingToggle(.editorLineNumbers, isOn: $model.config.editor.lineNumbers)
        SettingToggle(.editorCurrentLine, isOn: $model.config.editor.highlightsLine)
      }
      SettingsSection("Indentation") {
        Picker(selection: $model.config.editor.indent) {
          Text("What the file uses").tag(EditorSettings.Indent.automatic)
          Text("Spaces").tag(EditorSettings.Indent.spaces)
          Text("Tabs").tag(EditorSettings.Indent.tabs)
        } label: {
          SettingLabel(.editorIndent)
        }
        .setting(.editorIndent)
        Stepper(value: $model.config.editor.tabWidth, in: EditorSettings.tabWidths) {
          HStack {
            SettingLabel(.editorTabWidth, "How wide a tab is drawn, and how many spaces Tab types when indenting with spaces.")
            Spacer(minLength: 8)
            Text("\(model.config.editor.tabWidth)").monospacedDigit().foregroundStyle(Theme.textMuted)
          }
        }
        .setting(.editorTabWidth)
      }
      SettingsSection(
        "When you save", note: "Code files only, and only when you save one yourself. ⌘Z takes it back."
      ) {
        SettingToggle(.editorTrims, isOn: $model.config.editor.trimsOnSave)
        SettingToggle(.editorFinalNewline, isOn: $model.config.editor.endsWithNewline)
      }
    }
  }

  private func slider(
    _ id: SettingID, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double,
    _ label: (Double) -> String
  ) -> some View {
    LabeledContent {
      HStack(spacing: 8) {
        // Rounded here rather than with `step:`, which draws a mark for each of them.
        Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 / step).rounded() * step }), in: range) {
          Text(id.title)
        }
        .labelsHidden().frame(width: 170)
        Text(label(value.wrappedValue)).font(Theme.ui(12)).monospacedDigit().foregroundStyle(Theme.textMuted)
          .fixedSize().frame(minWidth: 44, alignment: .trailing)
      }
    } label: {
      SettingLabel(id)
    }
    .setting(id)
  }
}

/// A few lines in the editor's font, size and spacing, with its colors.
private struct EditorTextSample: View {
  let settings: EditorSettings
  private static let code = ["func widest(_ rows: [String]) -> Int {", "  // The longest row decides.", "  rows.map(\\.count).max() ?? 0", "}"]

  var body: some View {
    let font = CodeEditorHost.font(settings)
    let row = NSLayoutManager().defaultLineHeight(for: font) * settings.lineHeight
    ScrollView(.horizontal) {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Self.code.indices, id: \.self) { i in line(i, font).frame(height: row) }
      }
      .padding(.vertical, 8).padding(.horizontal, 10)
    }
    .scrollIndicators(.never)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.bg, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border, lineWidth: 1) }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Sample of the editor’s text")
  }

  private func line(_ i: Int, _ font: NSFont) -> some View {
    var text = SyntaxHighlight.highlight(Self.code[i], language: "swift")
    text.font = Font(font as CTFont)
    let number = CGFloat(max(8, settings.fontSize - 2))
    return HStack(spacing: 12) {
      if settings.lineNumbers {
        Text("\(i + 1)").font(.system(size: number).monospacedDigit()).foregroundStyle(Theme.textFaint)
      }
      Text(text).fixedSize()
    }
  }
}

extension AppModel {
  /// A change made in the editor itself rather than in Settings, which saves its own.
  func changeEditor(_ change: (inout EditorSettings) -> Void) {
    var next = config.editor
    change(&next)
    guard next != config.editor else { return }
    config.editor = next
    saveConfig()
  }

  /// ⌘+ and ⌘- by a point, ⌘0 (nil) back to the default, in every open editor.
  func zoomEditor(_ step: Double?) { changeEditor { $0.zoom(step) } }

  /// The one editor setting there was before Settings > Editor. Read once.
  func adoptOldEditorWraps() {
    let key = "editorWraps"
    guard !Snapshots.isIsolatedRun, let old = UserDefaults.standard.object(forKey: key) as? Bool else { return }
    UserDefaults.standard.removeObject(forKey: key)
    changeEditor { $0.wraps = old }
  }
}
