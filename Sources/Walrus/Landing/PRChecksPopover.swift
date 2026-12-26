import AppKit
import SwiftUI
import WalrusCore

/// A pull request's CI checks, fetched when this appears (the PR poll keeps only the roll-up).
/// "Send Failures to Agent" puts the failed logs in the thread's composer for the user to send.
struct PRChecksPopover: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  /// Checkout or project folder `gh` runs in.
  let repo: String
  let number: Int
  let title: String
  /// Whose composer receives the failures; nil when no thread works on this PR.
  let thread: UUID?
  /// Sample rows for design snapshots, which must not run `gh`.
  var preview: [PRCheck]?

  @State private var checks: [PRCheck]?
  @State private var error: String?
  @State private var loading = false
  @State private var sending = false
  /// Cancelled when the popover closes, so a dismissed request can't switch threads later.
  @State private var sendTask: Task<Void, Never>?
  /// Stops the `gh` log download itself when the popover closes.
  @State private var fetch: CILogFetch?

  private var failed: [PRCheck] { CIFailures.failed(checks ?? []) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        Text("Checks").font(Theme.ui(12.5, .semibold))
        Text("#\(number)").font(Theme.mono(11)).foregroundStyle(Theme.textDim)
        Spacer()
        if let checks, !checks.isEmpty {
          Text(summary(checks)).font(Theme.ui(11)).foregroundStyle(Theme.textDim)
        }
        ChromeIconButton(symbol: "arrow.clockwise", help: "Refresh checks", size: 22, iconSize: 10.5, busy: loading) {
          Task { await load(force: true) }
        }
        .disabled(loading || sending || preview != nil)
        .accessibilityLabel(loading ? "Refreshing checks" : "Refresh checks")
      }
      .padding(.horizontal, 12).padding(.vertical, 9)
      Divider()
      content
      Divider()
      footer
    }
    .frame(width: 360)
    .task { await load() }
    .onDisappear {
      sendTask?.cancel()
      fetch?.cancel()
    }
  }

  @ViewBuilder
  private var content: some View {
    if let checks {
      if checks.isEmpty {
        Text("No checks have been reported for this pull request.")
          .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
          .padding(12).frame(maxWidth: .infinity, alignment: .leading)
      } else {
        // Fixed-height rows, rarely more than a few dozen: an eager stack.
        ScrollView {
          VStack(spacing: 0) {
            ForEach(checks) { row($0) }
          }
          .padding(.vertical, 4)
        }
        .frame(height: min(CGFloat(checks.count) * Self.rowHeight + 8, 300))
      }
      if checks != nil, let error {
        Text("Couldn't refresh: \(error)")
          .font(Theme.ui(10.5)).foregroundStyle(Theme.amber)
          .lineLimit(2)
          .padding(.horizontal, 12).padding(.bottom, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else if let error {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(error).font(Theme.ui(12)).foregroundStyle(Theme.red)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        Button("Try Again") { Task { await load(force: true) } }
          .controlSize(.small)
          .disabled(loading || sending)
      }
      .padding(12).frame(maxWidth: .infinity, alignment: .leading)
    } else {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Loading checks…").font(Theme.ui(12)).foregroundStyle(Theme.textDim)
      }
      .padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private static let rowHeight: CGFloat = 26

  private func row(_ c: PRCheck) -> some View {
    HStack(spacing: 7) {
      Image(systemName: Self.symbol(c.outcome))
        .font(.system(size: 11)).foregroundStyle(Self.color(c.outcome)).frame(width: 14)
      Text(c.displayName).font(Theme.ui(12)).lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 6)
      Text(Self.label(c)).font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
      if let url = URL(string: c.link), !c.link.isEmpty {
        Button {
          NSWorkspace.shared.open(url)
        } label: {
          Image(systemName: "arrow.up.right").font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(Theme.textDim).frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this check on GitHub")
      }
    }
    .padding(.horizontal, 12)
    .frame(height: Self.rowHeight)
  }

  private var footer: some View {
    HStack(spacing: 8) {
      if sending { ProgressView().controlSize(.small) }
      Text(footerNote).font(Theme.ui(11)).foregroundStyle(Theme.textDim)
        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 6)
      Button("Send Failures to Agent") { send() }
        .controlSize(.small)
        .disabled(failed.isEmpty || thread == nil || sending)
        .help("Puts the failed checks and the end of their logs in the thread's message box. Nothing is sent until you send it.")
    }
    .padding(.horizontal, 12).padding(.vertical, 8)
  }

  private var footerNote: String {
    if sending { return "Reading the failed logs…" }
    guard checks != nil else { return "" }
    if failed.isEmpty { return "Nothing is failing." }
    if thread == nil { return "Assign this pull request to an agent first." }
    return "Adds a draft message. You send it."
  }

  private func summary(_ checks: [PRCheck]) -> String {
    let counts: [(PRCheck.Outcome, String)] = [(.failing, "failing"), (.pending, "running"), (.passing, "passing")]
    return counts.compactMap { outcome, word in
      let n = checks.filter { $0.outcome == outcome }.count
      return n > 0 ? "\(n) \(word)" : nil
    }.joined(separator: " · ")
  }

  private func load(force: Bool = false) async {
    guard !loading else { return }
    if !force, checks != nil { return }
    if let preview {
      checks = preview
      return
    }
    guard Snapshots.requested == nil else { return }
    if force { error = nil }
    loading = true
    defer { loading = false }
    let repo = repo
    let number = number
    let result = await Task.detached(priority: .userInitiated) { GitHub.checks(repo: repo, number: number) }.value
    guard !Task.isCancelled else { return }
    switch result {
    case .success(let list):
      checks = list
      error = nil
    case .failure(let e):
      // Keep previously loaded checks visible when a manual refresh fails.
      error = e.message
    }
  }

  /// One `gh run view --log-failed` per failed run, capped by `CIFailures.maxRuns`. Only the end of
  /// each log is ever held, and the prompt keeps a byte budget of that.
  private func send() {
    guard let thread, let checks, !failed.isEmpty, !sending, preview == nil else { return }
    let repo = repo
    let number = number
    let title = title
    let fetch = CILogFetch()
    self.fetch = fetch
    sending = true
    sendTask = Task {
      let prompt = await Task.detached(priority: .userInitiated) { () -> String? in
        guard let logs = GitHub.failedLogs(repo: repo, checks: checks, fetch: fetch) else { return nil }
        return CIFailures.prompt(number: number, title: title, checks: checks, logs: logs)
      }.value
      sending = false
      guard let prompt, !Task.isCancelled else { return }
      model.stageInComposer(prompt, thread: thread)
      dismiss()
    }
  }

  static func symbol(_ o: PRCheck.Outcome) -> String {
    switch o {
    case .failing: "xmark.circle.fill"
    case .pending: "clock"
    case .passing: "checkmark.circle.fill"
    case .skipped: "minus.circle"
    }
  }

  static func color(_ o: PRCheck.Outcome) -> Color {
    switch o {
    case .failing: Theme.red
    case .pending: Theme.amber
    case .passing: Theme.green
    case .skipped: Theme.textMuted
    }
  }

  /// gh's state word in plain lower case ("timed out", "in progress").
  static func label(_ c: PRCheck) -> String {
    c.state.replacingOccurrences(of: "_", with: " ").lowercased()
  }
}
