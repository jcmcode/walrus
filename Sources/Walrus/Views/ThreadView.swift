import AppKit
import GhosttyTerminal
import SwiftUI
import WalrusCore

/// A thread: transcript + composer, or in Terminal UI mode the agent's own TUI. Inspector
/// (Diff / Files) lives beside the workspace, and its terminals in the panel under everything.
struct ThreadView: View {
  @Environment(AppModel.self) private var model
  @Bindable var session: ThreadSession
  /// The pane has room for the subagent panel (`SubagentPanelState.minimumPaneWidth`).
  var fitsSubagents = false
  /// A file/image drag is over the composer's editor (which takes it before SwiftUI does).
  @State private var composerDropTargeted = false

  var body: some View {
    let thread = session.thread
    let unavailable = model.unavailableAgentMessage(for: thread)
    let showTUI = OpenInTerminal.isTerminalUI(session) && !thread.archived && unavailable == nil
    let canCompose = !thread.archived && unavailable == nil && !session.handedOff
    /// Composer starts centered under the empty state and drops to the bottom on the first prompt.
    let empty = TranscriptView.showsEmptyState(session)
    let unified = model.isUnified(thread)
    // Only handed on, never read here, so subagents starting don't re-evaluate the chat.
    let subagents = SubagentPanelState.of(thread.id)
    VStack(spacing: 0) {
      MCPNotice(session: session, terminal: showTUI)
      if showTUI {
        AgentTUIView(session: session)
      } else {
        ChatBesidePanel {
          VStack(spacing: 0) {
            // A row of its own, not laid over the transcript: messages never run under it.
            HStack(spacing: 8) {
              Spacer(minLength: 0)
              SubagentButton(session: session, panel: subagents, wide: fitsSubagents)
              if !model.isRemote(thread) { ThreadModeSwitch(session: session).fixedSize() }
            }
            .padding(.horizontal, 10).frame(height: 38)
            TranscriptView(session: session)
              // Messages fade out at the header instead of being sliced by it.
              .overlay(alignment: .top) {
                if !Theme.isGlass {
                  LinearGradient(colors: [Theme.bg, Theme.bg.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 14).allowsHitTesting(false)
                }
              }
            if thread.archived {
              ArchivedBanner(thread: thread)
            } else if model.missingWorktrees.contains(thread.id) {
              WorktreeRemovedBanner(thread: thread)
            } else if model.worktreeWork.contains(thread.id) {
              WorktreeRemovingBanner()
            } else if let msg = unavailable {
              AgentUnavailableBanner(message: msg, devices: model.isRemote(thread))
            } else if session.isOffline {
              OfflineLine(device: model.deviceName(thread))
            }
            if model.bringingBranch.contains(thread.id) {
              BringingBranchLine(branch: thread.branch ?? "the branch", device: model.deviceName(thread))
            }
            ComposerView(session: session, dropTargeted: $composerDropTargeted, unified: unified)
              .disabled(!canCompose)
            EmptyComposerFooter(empty: empty, remote: thread.isRemote)
          }
          SubagentSidePanel(session: session, panel: subagents, wide: fitsSubagents)
        }
        .animation(.smooth(duration: 0.3), value: empty)
        .attachmentDropZone(enabled: canCompose, composerTargeted: composerDropTargeted) {
          model.attach($0, to: thread.id)
        }
      }
    }
    .frame(minWidth: WorkspaceGeometry.minimumPane.width)
    .task(id: thread.id) {
      // Connect so the pickers populate (idle sessions are reaped by AppModel). A brief
      // settle avoids spawning agent processes for threads the user only clicks past.
      guard Snapshots.requested == nil, !thread.archived, unavailable == nil, !session.handedOff,
        !session.isConnected
      else { return }
      try? await Task.sleep(for: .milliseconds(120))
      guard !Task.isCancelled, !session.thread.archived,
        model.unavailableAgentMessage(for: session.thread) == nil, !session.handedOff
      else { return }
      session.connect()
    }
    .onChange(of: thread.archived) { _, isArchived in
      if Snapshots.requested == nil && !isArchived && unavailable == nil && !session.handedOff { session.connect() }
    }
    .onChange(of: unavailable == nil) { _, available in
      if Snapshots.requested == nil && available && !thread.archived && !session.handedOff { session.connect() }  // agent enabled in Settings
    }
  }
}

struct InspectorPanel: View {
  let cwd: String
  let threadID: UUID?
  @Environment(AppModel.self) private var model

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        ForEach(AppModel.InspectorTab.allCases, id: \.self) { tab in
          InspectorTabButton(tab: tab, active: model.inspectorTab == tab) {
            model.openInspector(tab)
          }
        }
        Spacer()
        ChromeIconButton(symbol: "xmark", help: "Close inspector", size: 22, iconSize: 10) {
          model.showDiff = false
        }
        .padding(.trailing, 6)
      }
      .frame(height: 30)
      .background(Theme.chrome)

      Hairline()

      switch model.inspectorTab {
      case .diff:
        DiffPanel(model: model.changes(in: cwd), threadID: threadID)
      case .files:
        FilesPanel(cwd: cwd, threadID: threadID, state: model.filePanelState(for: cwd))
      }
    }
    .background(Theme.sidebar)
  }
}

private struct InspectorTabButton: View {
  let tab: AppModel.InspectorTab
  let active: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: tab.symbol)
          .font(.system(size: 10.5))
          .foregroundStyle(active ? Theme.accent : Theme.textMuted)
        Text(tab.title)
          .font(Theme.ui(11.5, .medium))
          .foregroundStyle(active ? Theme.text : (hover ? Theme.textDim : Theme.textMuted))
      }
      .padding(.horizontal, 12)
      .frame(maxHeight: .infinity)
      .overlay(alignment: .bottom) {
        Rectangle().fill(active ? Theme.accent : .clear).frame(height: 1.5)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

struct ArchivedBanner: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "archivebox").foregroundStyle(Theme.textMuted)
      Text(archivedText)
        .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
      Spacer()
      Button("Restore") { model.unarchiveThread(thread) }
        .font(Theme.ui(11.5, .medium))
        .foregroundStyle(Theme.onAccent)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius))
        .buttonStyle(.plain)
    }
    .slimBanner(border: Theme.borderStrong)
  }

  /// What happened to the checkout, worded like `WorktreeRemovedBanner`: only changes Walrus
  /// saved when it removed the worktree come back (one deleted outside Walrus kept nothing).
  private var archivedText: String {
    let missing = model.missingWorktrees.contains(thread.id)
    if model.worktreeWork.contains(thread.id) {
      return missing
        ? "This thread is archived. Its worktree is being recreated…"
        : "This thread is archived. Its worktree is being removed…"
    }
    guard missing else { return "This thread is archived" }
    let branch = model.worktreeOwner(of: thread)?.keptBranch.map { "branch “\($0)” is kept" } ?? "the thread stays"
    return "This thread is archived and its worktree is not on disk; \(branch). "
      + "Changes Walrus saved when removing it are put back when you recreate it."
  }
}

/// The thread's checkout is not on disk. The transcript above stays readable; continuing
/// the conversation needs the folder back, at the same path the agent knew it by.
struct WorktreeRemovedBanner: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    let working = model.worktreeWork.contains(thread.id)
    let branch = model.worktreeOwner(of: thread)?.keptBranch
    HStack(spacing: 8) {
      Image(systemName: "folder.badge.minus").foregroundStyle(Theme.textMuted)
      VStack(alignment: .leading, spacing: 1) {
        Text("This thread’s worktree is not on disk").font(Theme.ui(12)).foregroundStyle(Theme.text)
        Text((branch.map { "Branch “\($0)” is kept. " } ?? "")
          + "Recreate it to continue; changes Walrus saved when removing it are put back.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textDim)
      }
      Spacer()
      Button(working ? "Recreating…" : "Recreate Worktree") { model.recreateWorktree(for: thread) }
        .font(Theme.ui(11.5, .medium))
        .foregroundStyle(Theme.onAccent)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Theme.accent.opacity(working ? 0.5 : 1), in: RoundedRectangle(cornerRadius: Theme.radius))
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(working)
    }
    .slimBanner(border: Theme.borderStrong)
  }
}

/// Shown from the moment a removal starts until the folder is gone: nothing can be sent
/// into a checkout that is on its way out.
struct WorktreeRemovingBanner: View {
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "folder.badge.minus").foregroundStyle(Theme.textMuted)
      Text("Removing this thread’s worktree… The thread and its transcript stay.")
        .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
      Spacer()
    }
    .slimBanner(border: Theme.borderStrong)
  }
}

/// "Remove Worktree…" or "Recreate Worktree" for a thread's context menu, whichever applies.
/// Nothing for a thread on the project's own checkout.
struct WorktreeMenuItems: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    if model.missingWorktrees.contains(thread.id) {
      Button("Recreate Worktree") { model.recreateWorktree(for: thread) }
        .disabled(model.worktreeWork.contains(thread.id))
    } else if model.offersWorktreeRemoval(thread) {
      Button("Remove Worktree…") { model.worktreeRemovalRequest = thread.id }
    }
  }
}

/// The connection to a chat's device dropped. Nothing to do: it is made again by itself, and
/// what was said meanwhile arrives.
struct OfflineLine: View {
  let device: String
  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "wifi.slash").font(.system(size: 10.5))
      Text("Reconnecting to \(device)… The agent keeps working there.").lineLimit(1).truncationMode(.middle)
    }
    .font(Theme.ui(11.5))
    .foregroundStyle(Theme.textMuted)
    .padding(.horizontal, 26).padding(.vertical, 5)
    .frame(maxWidth: 832, alignment: .leading)
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .combine)
  }
}

/// While "Bring Branch to This Mac…" fetches. What it found comes in the merge question after.
struct BringingBranchLine: View {
  let branch: String
  let device: String
  var body: some View {
    HStack(spacing: 6) {
      ProgressView().controlSize(.mini)
      Text("Bringing “\(branch)” from \(device)…").lineLimit(1).truncationMode(.middle)
    }
    .font(Theme.ui(11.5))
    .foregroundStyle(Theme.textMuted)
    .padding(.horizontal, 26).padding(.vertical, 5)
    .frame(maxWidth: 832, alignment: .leading)
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .combine)
  }
}

struct AgentUnavailableBanner: View {
  let message: String
  /// What is wrong is put right on the Devices page.
  var devices = false
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
      Text(message).font(Theme.ui(12)).foregroundStyle(Theme.text)
      Spacer()
      if devices {
        DevicesSettingsButton()
      } else {
        SettingsLink {
          Text("Settings…")
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
      }
    }
    .slimBanner(border: Theme.amber.opacity(0.35))
  }
}

extension View {
  fileprivate func slimBanner(border: Color = Theme.border) -> some View {
    padding(.horizontal, 12).padding(.vertical, 8)
      .outlined(Theme.panel, stroke: border, radius: Theme.radiusLarge)
      .padding(.horizontal, 26).padding(.top, 4)
      .frame(maxWidth: 832)
      .frame(maxWidth: .infinity)
  }
}

