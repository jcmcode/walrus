import SwiftUI
import WalrusCore

/// The top bar's Tools button: everything that isn't about the open chat, named and explained,
/// instead of a row of icons to memorize. The same commands stay in the menu bar and ⌘K.
struct ToolsButton: View {
  @Environment(AppModel.self) private var model
  @State private var open = false

  var body: some View {
    // Hidden Markdown documents with unsaved edits still have to show somewhere.
    let unsaved = model.markdownDock.map { !$0.isShown && $0.hasUnsaved } ?? false
    ChromeIconButton(
      symbol: "square.grid.2x2", help: unsaved ? "Tools: unsaved Markdown changes" : "Tools", active: open,
      badge: unsaved ? "•" : "", badgeColor: Theme.amber, size: 28, iconSize: 13.5
    ) { open.toggle() }
    .accessibilityLabel(unsaved ? "Tools, unsaved Markdown changes" : "Tools")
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
    let project = model.newThreadTarget
    VStack(alignment: .leading, spacing: 2) {
      SectionLabel("Plan").padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
      row("Ramble", "Think out loud, approve tasks", symbol: "waveform", key: "⇧⌘B",
          active: model.openRambleID != nil) { model.toggleRamble() }
      if model.statusFeatureOn {
        row(StatusFeature.name, "What's left to do in this project", symbol: StatusFeature.symbol, key: "⇧⌘U") {
          model.openStatus()
        }
      }
      if let project {
        row("Session Board", "Every chat, by what it's waiting on", symbol: "rectangle.split.3x1",
            active: model.kanbanProject != nil) {
          if model.kanbanProject != nil { model.kanbanProject = nil } else { model.openKanban(project) }
        }
      }
      SectionLabel("Repository").padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
      row("GitHub", "Issues and pull requests", symbol: "tray.full", key: "⇧⌘G", active: model.githubProject != nil) {
        if model.githubProject != nil {
          model.closeGitHub()
        } else if let p = model.githubTargetProject {
          model.openGitHub(p)
        }
      }
      row("Branch Graph", "Branches, commits and merges", symbol: "point.topleft.down.to.point.bottomright.curvepath",
          key: "⇧⌘Y", active: model.gitGraphProject != nil) {
        if model.gitGraphProject != nil {
          model.closeGitGraph()
        } else if let p = model.gitGraphTargetProject {
          model.openGitGraph(p)
        }
      }
      SectionLabel("Write").padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
      row("Markdown", "Documents beside the chat", symbol: "doc.richtext", key: "⇧⌘M",
          active: model.markdownDock?.isShown ?? false) { model.toggleMarkdownPanel() }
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
      .background(hover ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}
