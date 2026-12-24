import SwiftUI
import WalrusBrowser

/// A page can outlive its pane, so its owner always has a way back to the live browser.
struct ShowBrowserButton: View {
  @Environment(AppModel.self) private var model
  let page: BrowserPage
  var compact = false

  private var details: String {
    var lines = [page.title, page.url?.absoluteString ?? ""].filter { !$0.isEmpty }
    if let action = page.activity {
      lines.append((page.busy ? "Now: " : "Last action: ") + action.text + (action.failed ? " (failed)" : ""))
    }
    return lines.joined(separator: "\n")
  }

  var body: some View {
    Button { model.showBrowser(page) } label: {
      BrowserGlobe(busy: page.busy, size: compact ? 11 : 13)
        .frame(width: compact ? 18 : 22, height: compact ? 18 : 22)
        .background(page.busy ? Theme.accent.opacity(0.14) : .clear, in: Circle())
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Show browser for \(page.thread.title)")
    .accessibilityValue(details)
    .help(["Show browser", details].filter { !$0.isEmpty }.joined(separator: "\n"))
  }
}

/// The button's globe, which pulses while an agent works in the page.
struct BrowserGlobe: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let busy: Bool
  let size: CGFloat

  var body: some View {
    AnimatedSymbol(
      name: "globe", size: size, weight: .medium, color: busy ? Theme.accent : Theme.textMuted,
      effect: busy && !reduceMotion ? .pulse : nil)
  }
}
