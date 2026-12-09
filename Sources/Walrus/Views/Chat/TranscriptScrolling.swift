import AppKit
import SwiftUI
import WalrusCore

/// Keep high-frequency scroll and layout observations local to this pane. Only a change
/// in follow mode needs to update SwiftUI (to show or hide the jump button).
@MainActor
final class TranscriptScrolling: NSObject, ObservableObject {
  @Published private(set) var following = true

  private weak var scroll: NSScrollView?
  private var tracking = false
  private var suspended = false
  private var loops = FollowLoopDetector()
  private var scheduled = false
  private var layoutChanged = false
  private var pinRequested = false
  private var movingClip = false
  private var last: Position?
  private var afterGrowth: Position?
  private var pages: [Int: CGRect] = [:]
  private var rows: [Int: [String: CGRect]] = [:]
  private var anchor: ReadingAnchor?
  private var anchorMoved = false

  /// The page offset also covers a placeholder while its message views are mounting.
  private struct ReadingAnchor {
    let page: Int
    let offset: CGFloat
    var row: (id: String, offset: CGFloat)?
    /// Set while a requested row is still being brought into place (`reveal(row:)`).
    var reveal: Reveal?
  }

  /// A jump to a row that may sit in an unmounted page. Until its page and the pages
  /// around it have mounted and measured, every pass aims at the row again; after that
  /// the anchor holds an ordinary fixed offset like any reading position.
  private struct Reveal {
    /// How far into the row to aim, 0...1 of its height (0 puts the row's top in view).
    let fraction: CGFloat
    /// Extra room kept above the row, for a bar overlaid on the transcript.
    let margin: CGFloat
    let started: TimeInterval
    let token: Int
    /// The row has reported a frame, so the aim is no longer an estimate.
    var seen = false

    func offset(rowHeight: CGFloat, viewport: CGFloat, inset: CGFloat) -> CGFloat {
      let lead = inset + margin
      guard fraction > 0 else { return -lead }
      return max(-lead, fraction * rowHeight - max(lead, viewport * 0.3))
    }
  }
  private var reveals = 0
  /// Prompt jumps and find for this pane (`TranscriptTools`).
  var tools: TranscriptController?

  private struct Position {
    let document: CGSize
    let viewport: CGSize
    let top: CGFloat
    var gap: CGFloat { max(0, document.height - viewport.height) - top }

    @MainActor init(_ scroll: NSScrollView, _ doc: NSView) {
      document = doc.bounds.size
      viewport = scroll.contentView.bounds.size
      let visible = scroll.documentVisibleRect
      top = doc.isFlipped ? visible.minY - doc.bounds.minY : doc.bounds.maxY - visible.maxY
    }
  }

  func attach(_ view: NSScrollView?) {
    guard scroll !== view else { return }
    NotificationCenter.default.removeObserver(self)
    scroll = view
    tracking = false
    last = nil
    afterGrowth = nil
    anchor = nil
    anchorMoved = false
    guard let view, let doc = view.documentView else { return }
    let center = NotificationCenter.default
    doc.postsFrameChangedNotifications = true
    view.contentView.postsBoundsChangedNotifications = true
    center.addObserver(self, selector: #selector(documentChanged), name: NSView.frameDidChangeNotification, object: doc)
    center.addObserver(self, selector: #selector(clipChanged), name: NSView.boundsDidChangeNotification, object: view.contentView)
    center.addObserver(self, selector: #selector(began), name: NSScrollView.willStartLiveScrollNotification, object: view)
    center.addObserver(self, selector: #selector(moved), name: NSScrollView.didLiveScrollNotification, object: view)
    center.addObserver(self, selector: #selector(ended), name: NSScrollView.didEndLiveScrollNotification, object: view)
    layoutChanged = true
    schedule()
  }

  func jumpToLatest() {
    suspended = false
    setFollowing(true)
    loops.reset()
    pinRequested = true
    schedule()
  }

  func updatePage(_ id: Int, frame: CGRect) {
    let previous = pages.updateValue(frame, forKey: id)
    if anchor?.page == id && previous?.minY != frame.minY {
      anchorMoved = true
      schedule()
    }
  }

  func removePage(_ id: Int) {
    pages.removeValue(forKey: id)
    rows.removeValue(forKey: id)
    if anchor?.page == id { anchor = nil; anchorMoved = false }
  }

  func updateRow(_ id: String, in page: Int, frame: CGRect) {
    let previous = rows[page, default: [:]].updateValue(frame, forKey: id)
    guard let anchor, anchor.page == page else { return }
    if let row = anchor.row {
      if row.id == id, previous?.minY != frame.minY || row.offset > frame.height {
        anchorMoved = true
        schedule()
      }
    } else if frame.minY <= anchor.offset && anchor.offset < frame.maxY {
      self.anchor?.row = (id, anchor.offset - frame.minY)
    }
  }

  func removeRow(_ id: String, in page: Int) { rows[page]?.removeValue(forKey: id) }

  @objc private func documentChanged(_ note: Notification) {
    // AppKit can also deliver the resize first. Sample the stationary clip before
    // the deferred follow, so a subsequent request to reveal older text wins.
    let before = afterGrowth ?? last
    afterGrowth = nil
    if following, let scroll, let doc = scroll.documentView, let before {
      let now = Position(scroll, doc)
      if now.document.height > before.document.height, now.document.width == before.document.width,
        now.viewport == before.viewport, now.top == before.top {
        afterGrowth = now
      }
    }
    layoutChanged = true
    schedule()
  }

  @objc private func clipChanged(_ note: Notification) {
    // A request to reveal text can precede a document resize in the same run-loop
    // pass. Record that movement while it is still distinguishable from reflow.
    if !movingClip, let scroll, let doc = scroll.documentView, let previous = afterGrowth ?? last {
      let position = Position(scroll, doc)
      if (!layoutChanged || afterGrowth != nil), previous.document == position.document,
        previous.viewport == position.viewport {
        observeMovement(from: previous, to: position, afterGrowth: afterGrowth != nil)
      }
    }
    schedule()
  }
  @objc private func began(_ note: Notification) { tracking = true }

  @objc private func moved(_ note: Notification) {
    guard let scroll, let doc = scroll.documentView else { return }
    let position = Position(scroll, doc)
    if !suspended { setFollowing(position.gap <= 2) }
    if !following { remember(position) }
    last = position
  }

  @objc private func ended(_ note: Notification) {
    tracking = false
    pinRequested = following
    schedule()
  }

  private func setFollowing(_ value: Bool) {
    guard following != value else { return }
    following = value
    anchor = nil
    anchorMoved = false
    loops.reset()
  }

  private func remember(_ position: Position) {
    let page = pages.first { _, frame in
      frame.minY <= position.top && position.top < frame.maxY
    }
    anchor = page.map { id, frame in
      let offset = position.top - frame.minY
      let row = rows[id]?.first { _, rect in rect.minY <= offset && offset < rect.maxY }
      return ReadingAnchor(page: id, offset: offset, row: row.map { ($0.key, offset - $0.value.minY) })
    }
    anchorMoved = false
  }

  private func observeMovement(from previous: Position, to position: Position, afterGrowth: Bool = false) {
    guard !tracking, !pinRequested, !anchorMoved, !suspended, previous.top != position.top else { return }
    if abs(position.gap) <= 2 {
      setFollowing(true)
    } else if position.gap > 2 && (abs(previous.gap) <= 2 || (afterGrowth && position.top < previous.top)) {
      setFollowing(false)
    }
    if !following { remember(position) }
    last = position
  }

  /// The hosting view can measure pages several times before AppKit resizes its document.
  /// Read the document and clip together after layout and honor intervening user input.
  private func schedule() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.async { [weak self] in self?.settle() }
  }

  private func settle() {
    scheduled = false
    guard let scroll, let doc = scroll.documentView else { return }
    let position = Position(scroll, doc)
    let previous = last
    last = position
    let resized = previous?.viewport != position.viewport
    let reflow = layoutChanged || resized || previous?.document != position.document
    let pin = pinRequested
    layoutChanged = false
    afterGrowth = nil
    pinRequested = false
    if !suspended, position.document.height > 0, position.document.height <= position.viewport.height {
      setFollowing(true)
      return
    }

    // Keyboard and accessibility scrolling can move the clip without a live gesture.
    if !reflow, !pin, let previous {
      observeMovement(from: previous, to: position)
    }

    if following {
      guard !tracking, position.gap > 1 else { return }
      if loops.record(height: position.document.height, resized: resized, at: ProcessInfo.processInfo.systemUptime) {
        NSLog("walrus: transcript stopped following; its height kept returning to the same values")
        suspended = true
        setFollowing(false)
        return
      }
      move(to: position.document.height - position.viewport.height, scroll: scroll, doc: doc)
    } else if anchorMoved || anchor?.reveal != nil {
      anchorMoved = false
      guard let anchor, let frame = pages[anchor.page] else { return }
      var top: CGFloat
      if let row = anchor.row, let rect = rows[anchor.page]?[row.id] {
        var offset = row.offset
        if let reveal = anchor.reveal {
          offset = reveal.offset(
            rowHeight: rect.height, viewport: position.viewport.height, inset: scroll.contentInsets.top)
          self.anchor?.row?.offset = offset
          self.anchor?.reveal?.seen = true
        }
        top = frame.minY + rect.minY + min(offset, rect.height)
      } else {
        top = frame.minY + min(anchor.offset, frame.height)
      }
      if anchor.reveal != nil {
        // A row near the end can't reach the top. `move` doesn't constrain the clip.
        let limit = position.document.height - position.viewport.height
        top = max(-scroll.contentInsets.top, min(top, limit))
      }
      if abs(position.top - top) > 1 { move(to: top, scroll: scroll, doc: doc) }
    }
  }

  private func move(to top: CGFloat, scroll: NSScrollView, doc: NSView) {
    let clip = scroll.contentView
    let y = doc.isFlipped ? doc.bounds.minY + top : doc.bounds.maxY - top - clip.bounds.height
    movingClip = true
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
    scroll.reflectScrolledClipView(clip)
    movingClip = false
    last = Position(scroll, doc)
  }
}

// MARK: - Jumping to a row

extension TranscriptScrolling {
  /// How long a jump keeps re-aiming before its position becomes an ordinary anchor.
  /// Long enough for the target's page and its neighbours to mount and measure.
  private static let revealSettle: TimeInterval = 0.5
  /// A page that never reports the row (it left the transcript) gives up after this.
  private static let revealLimit: TimeInterval = 3

  /// Scroll so the row is at the top of the viewport, mounting its page if it is a
  /// placeholder. `page` is the page's first row index and `estimate` how far down the
  /// page the row starts (0...1), used until the row reports a real frame. A `fraction`
  /// above zero aims that far into a tall row instead of at its top.
  ///
  /// It stops following first: the follow loop detector only counts scrolls made while
  /// following, so a jump can never look like a layout loop to it.
  func reveal(row id: String, page: Int, estimate: CGFloat, fraction: CGFloat = 0, margin: CGFloat = 0) {
    guard let scroll, let doc = scroll.documentView, let frame = pages[page] else { return }
    let position = Position(scroll, doc)
    // Everything fits, so there is nowhere to scroll and nothing to stop following.
    guard position.document.height > position.viewport.height else { return }
    setFollowing(false)
    pinRequested = false
    reveals += 1
    anchor = ReadingAnchor(
      page: page, offset: frame.height * min(max(estimate, 0), 1), row: (id, 0),
      reveal: Reveal(
        fraction: min(max(fraction, 0), 1), margin: margin,
        started: ProcessInfo.processInfo.systemUptime, token: reveals))
    anchorMoved = true
    schedule()
    finishReveal(reveals, after: Self.revealSettle)
  }

  private func finishReveal(_ token: Int, after delay: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, let reveal = self.anchor?.reveal, reveal.token == token else { return }
      let waited = ProcessInfo.processInfo.systemUptime - reveal.started
      if !reveal.seen, waited < Self.revealLimit {
        self.finishReveal(token, after: Self.revealSettle)
        return
      }
      self.anchor?.reveal = nil
      // A row at the very end lands at the bottom, where new output should be followed.
      if let scroll = self.scroll, let doc = scroll.documentView, !self.suspended,
        Position(scroll, doc).gap <= 2
      {
        self.jumpToLatest()
      }
    }
  }

  /// The row under the top edge of the viewport as an index into `ids` (the transcript's
  /// rows in order), and whether it starts at that edge. Nil before the first layout.
  /// `margin` is the room `reveal` kept above a row (the find bar): the edge is taken
  /// that far down, or the row a jump just landed on would read as the one after the top.
  func topRow(in ids: [String], margin: CGFloat = 0) -> (index: Int, aligned: Bool)? {
    guard let scroll, let doc = scroll.documentView, !pages.isEmpty, !ids.isEmpty else { return nil }
    let edge = Position(scroll, doc).top + scroll.contentInsets.top + margin
    // Just inside the row, so a row pinned exactly at the edge is the one found.
    let line = edge + 3
    guard let (page, frame) = pages.first(where: { $0.value.minY <= line && line < $0.value.maxY }) else {
      // Above the first page is its top padding; below the last there is nothing to be on.
      return pages.values.allSatisfy({ line < $0.minY }) ? (0, true) : nil
    }
    let offset = line - frame.minY
    let mounted = rows[page] ?? [:]
    let under = mounted.first { $0.value.minY <= offset && offset < $0.value.maxY }
      ?? mounted.filter { $0.value.minY <= offset }.max { $0.value.minY < $1.value.minY }
    let slice = ids[min(page, ids.count)..<min(page + TranscriptLayout.pageSize, ids.count)]
    guard let under, let index = slice.firstIndex(of: under.key) else { return (min(page, ids.count - 1), false) }
    return (index, abs(frame.minY + under.value.minY - edge) <= 4)
  }

  /// The window this pane is in, for routing menu commands to the transcript in front.
  var window: NSWindow? { scroll?.window }

  /// Where a mounted row's top sits below the top of the visible transcript, for the
  /// layout soak. Nil while its page is a placeholder.
  func visibleOffset(ofRow id: String, in page: Int) -> CGFloat? {
    guard let scroll, let doc = scroll.documentView, let frame = pages[page], let rect = rows[page]?[id]
    else { return nil }
    return frame.minY + rect.minY - Position(scroll, doc).top - scroll.contentInsets.top
  }

  /// A mounted row's height, for the layout soak.
  func height(ofRow id: String, in page: Int) -> CGFloat? { rows[page]?[id]?.height }
}

/// A zero-size view inside the transcript identifies its own scroll view in a split workspace.
struct TranscriptScrollInput: NSViewRepresentable {
  let scrolling: TranscriptScrolling

  func makeNSView(context: Context) -> Observer {
    let view = Observer()
    view.scrolling = scrolling
    return view
  }

  func updateNSView(_ view: Observer, context: Context) {}

  final class Observer: NSView {
    weak var scrolling: TranscriptScrolling?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      scrolling?.attach(window == nil ? nil : enclosingScrollView)
    }
  }
}
