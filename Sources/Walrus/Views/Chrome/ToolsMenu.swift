import SwiftUI
import WalrusCore

/// The top bar's Tools button: everything that isn't about the open chat, named and explained,
/// instead of a row of icons to memorize. The same commands stay in the menu bar and ⌘K.
struct ToolsButton: View {
  @Environment(AppModel.self) private var model
  @State private var open = false

  var body: some View {
    ChromeIconButton(
      symbol: "square.grid.2x2", help: "Tools", active: open, size: 28, iconSize: 13.5
    ) { open.toggle() }
    .accessibilityLabel("Tools")
    .disabled(model.projects.isEmpty)
    .popover(isPresented: $open, arrowEdge: .bottom) {
      ToolsList { open = false }.environment(model)
    }
  }
}

struct ToolsList: View {
  @Environment(AppModel.self) private var model
  let dismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      SectionLabel("Plan").padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
      row("Ramble", "Think out loud, approve tasks", symbol: "waveform", key: "⇧⌘B",
          active: model.openRambleID != nil) { model.toggleRamble() }
        .disabled(model.rambleTarget == nil)
      if model.statusFeatureOn {
        row(StatusFeature.name, "What's left to do in this project", symbol: StatusFeature.symbol, key: "⇧⌘U") {
          model.openStatus()
        }
      }
      row("All Threads", "Every open thread, newest first", symbol: SidebarModeSwitch.threadsSymbol, key: "⇧⌘K",
          active: model.threadsTabSelected) { model.toggleThreadList() }
      SectionLabel("Write").padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
      row("Markdown File", "Write a new document beside the chat", symbol: "doc.richtext") { model.newMarkdown() }
        .disabled(!model.offersCode)
      SectionLabel("Repository").padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
      row("GitHub", "Issues and pull requests", symbol: "tray.full", key: "⇧⌘G", active: model.githubProject != nil) {
        if model.githubProject != nil {
          model.closeGitHub()
        } else if let p = model.githubTargetProject {
          model.openGitHub(p)
        }
      }
      .disabled(model.githubTargetProject == nil)
      row("Branch Graph", "Branches, commits and merges", symbol: "point.topleft.down.to.point.bottomright.curvepath",
          key: "⇧⌘Y", active: model.branchGraphShown) {
        if model.branchGraphShown {
          model.closeGitGraph()
        } else if let p = model.gitGraphTargetProject {
          model.openGitGraph(p)
        }
      }
      .disabled(model.gitGraphTargetProject == nil)
      row("Code Map", "How files, functions and types connect", symbol: "map", key: "⌥⌘Y", active: model.codeMapShown) {
        model.toggleCodeMap(model.gitGraphTargetProject)
      }
      .disabled(model.gitGraphTargetProject == nil)
    }
    .padding(8)
    .frame(width: 310)
  }

  private func row(
    _ title: String, _ detail: String, symbol: String, key: String? = nil, active: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    ToolsRow(title: title, detail: detail, symbol: symbol, key: key, active: active) {
      dismiss()
      // After the popover has closed: Status opens a popover of its own from the same bar.
      DispatchQueue.main.async(execute: action)
    }
  }
}

private struct ToolsRow: View {
  let title: String
  let detail: String
  let symbol: String
  let key: String?
  let active: Bool
  let action: () -> Void
  @State private var hover = false
  @Environment(\.isEnabled) private var enabled

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .foregroundStyle(active ? Theme.accent : Theme.textDim)
          .frame(width: 28, height: 28)
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text)
          Text(detail).font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        Spacer(minLength: 6)
        if let key { KeyHint(key) }
      }
      .padding(.horizontal, 8).padding(.vertical, 5)
      .background(hover && enabled ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
      .contentShape(Rectangle())
      .opacity(enabled ? 1 : 0.5)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(enabled ? "" : "Works in projects on this Mac")
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}
