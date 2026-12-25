import AppKit
import SwiftUI
import WalrusCore

/// A layer-backed clock so a tick never invalidates the surrounding transcript.
struct TurnElapsedLabel: NSViewRepresentable {
  let started: Date
  var font: NSFont = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
  var color = Theme.textFaint
  /// “Working…” reserves a fixed width. Subagent chips hug their text.
  var fixedSize: CGSize? = CGSize(width: 64, height: 14)
  var format: (TimeInterval) -> String = { TurnDuration.label($0) ?? "" }
  /// A width change asks SwiftUI to measure a chip again.
  var revision = 0
  var onResize: (() -> Void)?

  func makeNSView(context: Context) -> ElapsedView { ElapsedView(label: self) }

  func updateNSView(_ view: ElapsedView, context: Context) { view.update(self) }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ElapsedView, context: Context) -> CGSize? {
    nsView.intrinsicContentSize
  }

  final class ElapsedView: NSView {
    private let text = CATextLayer()
    private var timer: Timer?
    private var label: TurnElapsedLabel
    private var ink: NSColor
    private var shown = ""
    private var measured = CGSize.zero

    init(label: TurnElapsedLabel) {
      self.label = label
      ink = NSColor(label.color)
      super.init(frame: CGRect(origin: .zero, size: label.fixedSize ?? .zero))
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      text.alignmentMode = .left
      text.actions = ["contents": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(text)
      tick(force: true)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { label.fixedSize ?? measured }

    func update(_ next: TurnElapsedLabel) {
      let color = NSColor(next.color)
      let changed = label.started != next.started || label.font != next.font || ink != color || label.fixedSize != next.fixedSize
      label = next
      ink = color
      if changed { tick(force: true) }
    }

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

    private func tick(force: Bool = false) {
      let value = label.format(max(0, Date().timeIntervalSince(label.started)))
      guard force || value != shown else { return }
      shown = value
      text.string = value
      if force {
        text.font = label.font
        text.fontSize = label.font.pointSize
        text.foregroundColor = ink.cgColor
      }
      if let fixed = label.fixedSize {
        text.frame = CGRect(origin: .zero, size: fixed)
      } else {
        let size = (value as NSString).size(withAttributes: [.font: label.font])
        let fit = CGSize(width: ceil(size.width), height: ceil(size.height))
        guard fit != measured else { return }
        let widthChanged = fit.width != measured.width
        measured = fit
        text.frame = CGRect(origin: .zero, size: fit)
        invalidateIntrinsicContentSize()
        if widthChanged { DispatchQueue.main.async { [weak self] in self?.label.onResize?() } }
      }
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
