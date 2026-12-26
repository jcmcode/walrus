import SwiftUI
import WalrusCore

@MainActor
@Observable
final class SettingsNavigator {
  /// Shared by the live Settings window so Help › Keyboard Shortcuts and ⌘K can open a Docs topic.
  static let shared = SettingsNavigator()
  var target: SettingID?
  var highlighted: SettingID?
  /// Stays highlighted until another doc entry is opened.
  var doc: DocEntry?
  /// Expands and scrolls to this Docs topic title, then clears once opened.
  var docTopic: String?
  @ObservationIgnored private var fade: Task<Void, Never>?

  func arrived(at id: SettingID) {
    target = nil
    highlighted = id
    fade?.cancel()
    fade = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1.8))
      guard !Task.isCancelled else { return }
      withAnimation(.easeOut(duration: 0.4)) { self?.highlighted = nil }
    }
  }
}

/// Native grouped form (for keyboard and VoiceOver behavior) styled in app colors.
struct SettingsPage<Content: View>: View {
  @Environment(SettingsNavigator.self) private var navigator: SettingsNavigator?
  @ViewBuilder let content: Content

  var body: some View {
    ScrollViewReader { proxy in
      Form { content }
        .settingsForm()
        .onChange(of: navigator?.target, initial: true) { _, target in
          guard let target, let navigator else { return }
          // A page that was just switched to has no layout to scroll in until the next pass.
          DispatchQueue.main.async {
            withAnimation(Theme.snappy) { proxy.scrollTo(target, anchor: .center) }
            navigator.arrived(at: target)
          }
        }
    }
  }
}

struct SettingsSection<Content: View>: View {
  let title: String?
  var note: String?
  let content: Content

  init(_ title: String? = nil, note: String? = nil, @ViewBuilder content: () -> Content) {
    self.title = title
    self.note = note
    self.content = content()
  }

  var body: some View {
    Section {
      content
    } header: {
      if let title { SectionLabel(title) }
    } footer: {
      if let note { Text(note).settingsNote() }
    }
  }
}

extension View {
  /// The look of `SettingsPage` for a form elsewhere (the Status popover).
  func settingsForm() -> some View {
    formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .font(Theme.ui(13))
      .foregroundStyle(Theme.text)
      .tint(Theme.accent)
  }

  func setting(_ id: SettingID) -> some View { modifier(SettingAnchor(id: id)) }

  /// Outlined text field for rows where the form's borderless field wouldn't read as editable.
  func settingsField() -> some View {
    textFieldStyle(.plain).padding(.horizontal, 7).frame(minHeight: 24).outlined(Theme.raised)
  }

  func settingsNote(_ color: Color = Theme.textMuted) -> some View {
    font(Theme.ui(11)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
  }

  /// Explicit placeholder drawn over a `TextField` whose native prompt color is ignored by
  /// `settingsForm()`. Pass `prompt: Text(verbatim: "")` to the field.
  func placeholderOverlay(_ text: String, shown: Bool, font: Font) -> some View {
    overlay(alignment: .leading) {
      if shown {
        Text(text).font(font).foregroundStyle(Theme.textMuted)
          .lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
      }
    }
  }
}

private struct SettingAnchor: ViewModifier {
  let id: SettingID
  @Environment(SettingsNavigator.self) private var navigator: SettingsNavigator?

  func body(content: Content) -> some View {
    content
      .background {
        if navigator?.highlighted == id {
          RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.accent.opacity(0.2))
            .padding(.horizontal, -7).padding(.vertical, -5)
        }
      }
      .id(id)
      .onAppear { if Snapshots.isIsolatedRun { SettingsSnapshots.mounted.insert(id) } }
  }
}

@MainActor
func settingDisclosure(
  expanded: Bool, toggle: @escaping () -> Void, @ViewBuilder label: () -> some View
) -> some View {
  Button(action: toggle) {
    HStack(spacing: 10) {
      Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .rotationEffect(.degrees(expanded ? 90 : 0))
      label()
    }
    .contentShape(Rectangle())
  }
  .buttonStyle(.plain)
  .accessibilityValue(expanded ? "Expanded" : "Collapsed")
}

@MainActor
func editorField(
  _ title: String, width: CGFloat, help: String = "", alignment: VerticalAlignment = .firstTextBaseline,
  @ViewBuilder control: () -> some View
) -> some View {
  HStack(alignment: alignment, spacing: 10) {
    Text(title).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
      .frame(width: width, alignment: .leading)
      .accessibilityHidden(true)
    control().labelsHidden()
  }
  .help(help)
}

struct SettingLabel: View {
  let title: String
  var detail: String?

  init(_ id: SettingID, _ detail: String? = nil) {
    title = id.title
    self.detail = detail
  }

  init(_ title: String, _ detail: String? = nil) {
    self.title = title
    self.detail = detail
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title).foregroundStyle(Theme.text)
      if let detail { Text(detail).settingsNote() }
    }
  }
}

struct SettingToggle: View {
  let id: SettingID
  var detail: String?
  @Binding var isOn: Bool

  init(_ id: SettingID, _ detail: String? = nil, isOn: Binding<Bool>) {
    self.id = id
    self.detail = detail
    _isOn = isOn
  }

  var body: some View {
    Toggle(isOn: $isOn) { SettingLabel(id, detail) }.setting(id)
  }
}

struct SettingPicker<Value: Hashable, Content: View>: View {
  let id: SettingID
  var detail: String?
  @Binding var selection: Value
  let content: Content

  init(_ id: SettingID, _ detail: String? = nil, selection: Binding<Value>, @ViewBuilder content: () -> Content) {
    self.id = id
    self.detail = detail
    _selection = selection
    self.content = content()
  }

  var body: some View {
    Picker(selection: $selection) { content } label: { SettingLabel(id, detail) }.setting(id)
  }
}

struct SettingCodeField: View {
  let title: String
  @Binding var text: String
  var prompt: String

  var body: some View {
    LabeledContent {
      TextField(title, text: $text, prompt: Text(prompt))
        .labelsHidden()
        .font(Theme.mono(12))
        .multilineTextAlignment(.trailing)
        .autocorrectionDisabled()
    } label: {
      SettingLabel(title)
    }
  }
}

struct SettingSizeSlider: View {
  let id: SettingID
  @Binding var value: Double
  let range: ClosedRange<Double>

  var body: some View {
    LabeledContent {
      HStack(spacing: 8) {
        Slider(value: $value, in: range, step: 1) { Text(id.title) }.labelsHidden().frame(width: 170)
        Text("\(Int(value)) pt").font(Theme.ui(12)).monospacedDigit().foregroundStyle(Theme.textMuted)
          .fixedSize().frame(minWidth: 36, alignment: .trailing)
      }
    } label: {
      SettingLabel(id)
    }
    .setting(id)
  }
}
