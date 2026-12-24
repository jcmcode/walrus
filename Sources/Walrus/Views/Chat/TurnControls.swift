import AppKit
import SwiftUI
import WalrusCore

/// Elapsed time beside "Working…". It ticks once a second for as long as a turn runs, so
/// it must cost SwiftUI nothing: an AppKit view redraws its own string on a timer, with no
/// state change, no body pass and no layout. Its size is fixed (and the digits are
/// monospaced), so a new second can't move anything around it. A `TimelineView` here would
/// re-lay out the transcript on every tick (see `IslandEqualizer`).
struct TurnElapsedLabel: NSViewRepresentable {
  let started: Date
  static let size = CGSize(width: 64, height: 14)

  func makeNSView(context: Context) -> ElapsedView { ElapsedView(started: started) }

  func updateNSView(_ view: ElapsedView, context: Context) {
    view.started = started
    view.color = NSColor(Theme.textFaint)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ElapsedView, context: Context) -> CGSize? { Self.size }

  /// The string lives in a text layer that is set once a second. Drawing it in `draw(_:)`
  /// instead redrew it with every frame of the spinner beside it.
  final class ElapsedView: NSView {
    var started: Date { didSet { if started != oldValue { tick() } } }
    var color = NSColor(Theme.textFaint) { didSet { if color != oldValue { shown = ""; tick() } } }
    private var timer: Timer?
    private var shown = ""
    private let text = CATextLayer()

    init(started: Date) {
      self.started = started
      super.init(frame: NSRect(origin: .zero, size: TurnElapsedLabel.size))
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      text.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      text.fontSize = 11
      text.alignmentMode = .left
      text.actions = ["contents": NSNull(), "string": NSNull(), "foregroundColor": NSNull()]
      text.frame = CGRect(origin: .zero, size: TurnElapsedLabel.size)
      layer?.addSublayer(text)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { TurnElapsedLabel.size }

    /// Only a view in a window ticks: a transcript that is closed stops its timer.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      timer?.invalidate()
      timer = nil
      guard let window else { return }
      text.contentsScale = window.backingScaleFactor
      tick()
      let next = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.tick() }
      }
      next.tolerance = 0.2
      RunLoop.main.add(next, forMode: .common)
      timer = next
    }

    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      if let window { text.contentsScale = window.backingScaleFactor }
    }

    private func tick() {
      // A clock set back mid-turn gives a negative time: show zero rather than nothing.
      let label = TurnDuration.label(max(0, Date().timeIntervalSince(started))) ?? ""
      guard label != shown else { return }
      shown = label
      text.foregroundColor = color.cgColor
      text.string = label
    }
  }
}

/// Shown under the error that ended a turn, while it is the last thing in the transcript.
/// The label says what it does: the agent starts the prompt over, it does not resume.
struct RetryPromptBar: View {
  let action: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Button(action: action) {
        HStack(spacing: 5) {
          Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold))
          Text("Retry last message").font(Theme.ui(11.5, .medium))
        }
        .foregroundStyle(Theme.text)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.corner(6))
      }
      .buttonStyle(.plain)
      .help("Reconnect to the agent and send your last message again, with its attachments")
      Text("Sends it again from the start. Anything the agent already did in that turn may run twice.")
        .font(Theme.ui(11))
        .foregroundStyle(Theme.textMuted)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
  }
}

/// Send now, edit and remove for one waiting follow-up in the composer's queued bar.
struct QueuedRowControls: View {
  /// Nil when the agent can't take a follow-up mid-turn (or one is already on its way).
  let steer: (() -> Void)?
  let edit: () -> Void
  let remove: () -> Void

  var body: some View {
    HStack(spacing: 2) {
      if let steer {
        transcriptButton("arrow.up.forward", height: 16, help: "Send now: the agent reads it at its next step instead of after this turn", action: steer)
      }
      transcriptButton("pencil", height: 16, help: "Edit: move this message back into the composer", action: edit)
      transcriptButton("xmark", height: 16, help: "Remove this message from the queue", action: remove)
    }
  }
}

@MainActor
func transcriptButton(_ symbol: String, height: CGFloat = 18, help: String, action: @escaping () -> Void) -> some View {
  Button(action: action) {
    Image(systemName: symbol)
      .font(.system(size: 9.5, weight: .semibold))
      .foregroundStyle(Theme.textMuted)
      .frame(width: 18, height: height)
      .contentShape(Rectangle())
  }
  .buttonStyle(.plain)
  .help(help)
}
