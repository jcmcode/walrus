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
  }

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
    } else if anchorMoved {
      anchorMoved = false
      guard let anchor, let frame = pages[anchor.page] else { return }
      let top: CGFloat
      if let row = anchor.row, let rect = rows[anchor.page]?[row.id] {
        top = frame.minY + rect.minY + min(row.offset, rect.height)
      } else {
        top = frame.minY + min(anchor.offset, frame.height)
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
