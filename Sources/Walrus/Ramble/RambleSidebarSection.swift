import SwiftUI
import WalrusCore

/// The active project's rambles above its threads: each row opens the board and shows
/// how far its sessions have got.
struct RambleSidebarSection: View {
  @Environment(AppModel.self) private var model
  let project: Project

  var body: some View {
    let rambles = model.rambles(in: project.id)
    if !rambles.isEmpty {
      VStack(alignment: .leading, spacing: 2) {
        ForEach(rambles) { d in RambleSidebarRow(ramble: d, selected: model.openRambleID == d.id) }
      }
      .padding(.bottom, 6)
    }
  }
}

private struct RambleSidebarRow: View {
  @Environment(AppModel.self) private var model
  let ramble: Ramble
  let selected: Bool
  @State private var confirmDelete = false

  private var running: Int {
    ramble.tasks.compactMap { model.taskThread($0) }.filter { model.status(of: $0) != .idle }.count
  }

  var body: some View {
    Button { model.openRamble(ramble.id) } label: {
      HStack(spacing: 7) {
        Image(systemName: "megaphone")
          .font(.system(size: 11))
          .foregroundStyle(Theme.purple)
          .frame(width: 14)
        Text(ramble.title)
          .font(Theme.ui(12, selected ? .semibold : .regular))
          .foregroundStyle(selected ? Theme.text : Theme.textDim)
          .lineLimit(1)
        Spacer(minLength: 4)
        if running > 0 {
          Circle().fill(Theme.accent).frame(width: 5, height: 5)
        }
        Text(progress)
          .font(Theme.mono(9.5))
          .foregroundStyle(Theme.textFaint)
      }
      .padding(.horizontal, 8).padding(.vertical, 5)
      .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Open") { model.openRamble(ramble.id) }
      Button("Delete Ramble…", role: .destructive) { confirmDelete = true }
    }
    .confirmationDialog("Delete “\(ramble.title)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("Delete", role: .destructive) { model.deleteRamble(ramble.id) }
    } message: {
      Text("Sessions it started keep running as normal threads.")
    }
  }

  /// "done/started" once anything launched, else the number of proposals.
  private var progress: String {
    let started = ramble.startedCount
    if started > 0 { return "\(ramble.completedCount)/\(started)" }
    let n = ramble.visibleTasks.count
    return n > 0 ? "\(n)" : ""
  }
}

/// Marks a thread started from a ramble. The label outlives the ramble (it deletes itself
/// once every task has started); while it still exists, clicking opens it.
struct RambleThreadChip: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    if let title = thread.rambleTitle {
      let live = model.ramble(thread.rambleID)
      Button {
        if let live { model.openRamble(live.id) }
      } label: {
        Image(systemName: "megaphone")
          .font(.system(size: 8.5))
          .foregroundStyle(Theme.purple.opacity(0.85))
      }
      .buttonStyle(.plain)
      .disabled(live == nil)
      .help("From ramble “\(title)”")
    }
  }
}
