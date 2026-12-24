import SwiftUI
import WalrusCore

/// Confirms switching a thread's agent mid-conversation. It says plainly what the new agent
/// will and won't get: a fitted text record of the chat goes with the next message, while
/// attachments, tool state and the old agent's reasoning stay behind. "Show handoff" is the
/// exact block the session will send (rebuilt at send time from the same rows).
struct AgentSwitchSheet: View {
  @Environment(AppModel.self) private var model
  let request: AgentSwitchRequest
  @State private var showText = false

  var body: some View {
    @Bindable var request = request
    let agents = (model.threadInfo(for: request.threadID).map(model.switchChoices) ?? []).filter { $0.id != request.from }
    VStack(spacing: 0) {
      Form {
        Section {
          HStack(spacing: 10) {
            AgentLogo(agent: request.from, size: 16)
            Image(systemName: "arrow.right").foregroundStyle(Theme.textMuted)
            AgentLogo(agent: request.to, size: 16)
            Text(threadTitle).font(.headline).lineLimit(1)
          }
          Picker("Continue with", selection: $request.to) {
            ForEach(agents) { Text($0.name).tag($0.id) }
            if !agents.contains(where: { $0.id == request.to }) {
              Text("\(model.agentName(request.to)) (unavailable)").tag(request.to)
            }
          }
          .onChange(of: request.to) { _, _ in model.refreshAgentSwitchPreview(request) }
        }
        Section("What \(model.agentName(request.to)) gets") {
          Text("The thread and its history stay here. \(model.agentName(request.to)) starts a new session\(model.threadInfo(for: request.threadID).flatMap(model.deviceLabel).map { " on \($0)" } ?? ""), and your next message is sent with a text handoff of this chat.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
          previewSummary
          if let preview = request.preview {
            DisclosureGroup("Show handoff", isExpanded: $showText) {
              ScrollView {
                Text(preview.text)
                  .font(Theme.mono(10.5))
                  .foregroundStyle(Theme.textDim)
                  .textSelection(.enabled)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(6)
              }
              .frame(height: 180)
              .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
            }
          }
        }
        Section("Limits") {
          ForEach(AgentHandoff.limitations.dropFirst(), id: \.self) { line in
            Label {
              Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.amber)
            }
          }
        }
      }
      .formStyle(.grouped)

      if let error = request.error {
        Text(error).foregroundStyle(Theme.red).font(.callout)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
      }
      HStack(spacing: 8) {
        Button("Cancel") { model.dismissAgentSwitch() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("Switch to \(model.agentName(request.to))") { model.confirmAgentSwitch(request) }
          .buttonStyle(.borderedProminent).tint(Theme.accent)
          .keyboardShortcut(.return, modifiers: .command)
          .disabled(!agents.contains { $0.id == request.to })
      }
      .padding(16)
    }
    .frame(width: 500)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var threadTitle: String { model.threadInfo(for: request.threadID)?.title ?? "" }

  @ViewBuilder private var previewSummary: some View {
    if !request.previewLoaded {
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("Measuring the handoff…").font(.caption).foregroundStyle(Theme.textDim)
      }
    } else if let preview = request.preview {
      VStack(alignment: .leading, spacing: 3) {
        Text(rowsLine(preview)).font(.callout)
        Text("About \(ByteCountFormatter.string(fromByteCount: Int64(preview.text.utf8.count), countStyle: .file)) of text.")
          .font(.caption).foregroundStyle(Theme.textDim)
        if preview.attachmentCount > 0 {
          Text("\(preview.attachmentCount) earlier message\(preview.attachmentCount == 1 ? "" : "s") had attachments: only their names and paths are included.")
            .font(.caption).foregroundStyle(Theme.amber)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    } else {
      Text("Nothing to hand over yet: the new agent starts from your next message.")
        .font(.callout).foregroundStyle(Theme.textDim)
    }
  }

  private func rowsLine(_ preview: AgentHandoff.Context) -> String {
    if !preview.trimmed { return "All \(preview.totalRows) transcript rows fit." }
    return "\(preview.keptRows) of \(preview.totalRows) transcript rows fit. The first request, your later messages and the newest activity were kept first; gaps are marked."
  }
}
