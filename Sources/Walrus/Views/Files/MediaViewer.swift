import AppKit
import PDFKit
import SwiftUI
import WalrusCore

/// A picture or PDF read off the main thread. `PDFDocument` isn't `Sendable`; the reader makes
/// it and lets go of it, so only one thread ever has it.
struct MediaRead: @unchecked Sendable {
  enum Content {
    case picture(NSImage)
    case pdf(PDFDocument)
    case failed(String, missing: Bool)
  }
  let content: Content
  let bytes: Int

  nonisolated static func read(_ url: URL) -> MediaRead {
    let name = url.lastPathComponent
    let (preview, bytes) = FilePreview.read(url, displayPath: url.path)
    // Rewritten again meanwhile: don't parse a version nobody will see.
    guard !Task.isCancelled else { return MediaRead(content: .failed("Cancelled", missing: false), bytes: bytes) }
    switch preview {
    case .image(let image, let pixels):
      return MediaRead(content: .picture(NSImage(cgImage: image, size: pixels)), bytes: bytes)
    case .pdf(let data):
      guard let pdf = PDFDocument(data: data) else {
        return MediaRead(content: .failed("\(name) can't be read as a PDF", missing: false), bytes: bytes)
      }
      return MediaRead(content: .pdf(pdf), bytes: bytes)
    case .unavailable(let reason):
      let missing = !FileManager.default.fileExists(atPath: url.path)
      let text = missing ? "\(name) doesn't exist yet, or was deleted" : "\(name): \(reason)"
      return MediaRead(content: .failed(text, missing: missing), bytes: bytes)
    case .text:
      return MediaRead(content: .failed("\(name) can't be shown", missing: false), bytes: bytes)
    }
  }
}

/// The view a picture or PDF is shown in. It belongs to the document, like the code editor's, so
/// a tab keeps its page, zoom and position.
@MainActor
@Observable
final class MediaViewer {
  /// Points on screen per pixel (or PDF point).
  private(set) var scale: CGFloat = 1
  /// The size follows the panel until the user zooms.
  private(set) var fits = true
  private(set) var page = 1
  private(set) var pages = 0
  /// "1800 × 900 · 240 KB", or a PDF's size.
  private(set) var detail = ""
  @ObservationIgnored private(set) var view: NSView
  @ObservationIgnored private let observers = Observers()

  private var picture: PictureScrollView? { view as? PictureScrollView }
  private var pdf: PageView? { view as? PageView }
  var isPicture: Bool { picture != nil }

  init(pdf: Bool) {
    view = pdf ? PageView() : PictureScrollView()
    if let page = self.pdf {
      for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewVisiblePagesChanged] {
        observe(name, page)
      }
      page.zoom = { [weak self] in self?.zoom($0) }
    } else if let picture {
      observe(NSView.boundsDidChangeNotification, picture.contentView)
      picture.zoom = { [weak self] in self?.zoom($0) }
    }
  }

  /// Goes with the viewer, and takes its observers off.
  private final class Observers {
    var tokens: [NSObjectProtocol] = []
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
  }

  private func observe(_ name: Notification.Name, _ object: NSView) {
    observers.tokens.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
      // These also come from inside a layout pass, which must not change what SwiftUI is drawing.
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.sync() } }
    })
  }

  /// Copy what the view shows to the toolbar. Only what changed: it runs on every scroll.
  private func sync() {
    if let picture {
      if scale != picture.magnification { scale = picture.magnification }
      if fits != picture.fits { fits = picture.fits }
    } else if let pdf {
      pdf.lockForms()
      if scale != pdf.scaleFactor { scale = pdf.scaleFactor }
      if fits != pdf.autoScales { fits = pdf.autoScales }
      let count = pdf.document?.pageCount ?? 0
      let at = pdf.currentPage.flatMap { pdf.document?.index(for: $0) }.map { $0 + 1 } ?? 1
      if pages != count { pages = count }
      if page != at { page = at }
    }
  }

  func show(_ image: NSImage, bytes: Int?) {
    picture?.show(image)
    let size = "\(Int(image.size.width.rounded())) × \(Int(image.size.height.rounded()))"
    detail = [size, bytes.map(Self.size)].compactMap { $0 }.joined(separator: " · ")
    sync()
  }

  func show(_ document: PDFDocument, bytes: Int) {
    pdf?.show(document)
    detail = Self.size(bytes)
    sync()
  }

  private static func size(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }

  enum Zoom { case larger, smaller, fit, actual }

  func zoom(_ zoom: Zoom) {
    if let picture {
      picture.apply(zoom)
    } else if let pdf {
      switch zoom {
      case .larger: pdf.zoomIn(nil)
      case .smaller: pdf.zoomOut(nil)
      case .fit: pdf.autoScales = true
      case .actual: pdf.scaleFactor = 1
      }
    }
    sync()
  }

  func takeKeyboard() {
    // A scroll view hands the keyboard on to what it shows, or drops it.
    let target = picture?.canvas ?? view
    target.window?.makeFirstResponder(target)
  }

  func copyPicture() { picture?.copy(nil) }

  func move(into container: NSView) {
    view.removeFromSuperview()
    view.frame = container.bounds
    view.autoresizingMask = [.width, .height]
    container.addSubview(view)
  }

  /// ⌘+, ⌘− and ⌘0, only while the keyboard is in `view`: elsewhere they size the text.
  fileprivate static func zoom(for event: NSEvent, in view: NSView) -> Zoom? {
    guard event.modifierFlags.intersection([.command, .option, .control]) == .command,
      let holder = view.window?.firstResponder as? NSView, holder.isDescendant(of: view)
    else { return nil }
    switch event.charactersIgnoringModifiers {
    case "+", "=": return .larger
    case "-": return .smaller
    case "0": return .fit
    default: return nil
    }
  }
}

struct MediaViewerView: NSViewRepresentable {
  let viewer: MediaViewer
  /// Whether to take the keyboard when shown. Asked again when it is taken: the user can have
  /// moved on by then. Later requests are the panel's (`MarkdownPanelFocus`).
  let wantsKeyboard: () -> Bool

  func makeNSView(context: Context) -> NSView {
    // A container per mount, for the same reason as `CodeEditorView`.
    let container = Container()
    viewer.move(into: container)
    // Not from here: it may be a while before there is a window to ask.
    let wantsKeyboard = wantsKeyboard
    container.arrived = { DispatchQueue.main.async { if wantsKeyboard() { viewer.takeKeyboard() } } }
    return container
  }

  private final class Container: NSView {
    var arrived: (() -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard window != nil else { return }
      arrived?()
      arrived = nil
    }
  }

  func updateNSView(_ view: NSView, context: Context) {
    if viewer.view.superview !== view, view.window != nil, viewer.view.window == nil { viewer.move(into: view) }
    let background = NSColor(Theme.bg)
    if let picture = viewer.view as? PictureScrollView { picture.backgroundColor = background }
    if let pages = viewer.view as? PageView { pages.backgroundColor = background }
  }
}

/// An SVG drawn from its text, so unsaved edits show too.
struct SVGPreview: View {
  let doc: MarkdownDocument
  let wantsKeyboard: () -> Bool

  var body: some View {
    let viewer = doc.drawing, broken = doc.drawingFailed
    ZStack {
      // Unseen, it must not take clicks or the keyboard either.
      MediaViewerView(viewer: viewer, wantsKeyboard: { !doc.drawingFailed && wantsKeyboard() })
        .opacity(broken ? 0 : 1).allowsHitTesting(!broken).accessibilityHidden(broken)
      if broken {
        VStack(spacing: 8) {
          Image(systemName: "photo").font(.system(size: 18))
          Text("This SVG can't be drawn").font(Theme.ui(12.5))
          Button("Show Code") { doc.mode = .edit }.font(Theme.ui(11.5))
        }
        .foregroundStyle(Theme.textMuted)
      }
    }
    .background(Theme.bg)
    .onChange(of: doc.textRevision, initial: true) {
      let image = NSImage(data: Data(doc.text.utf8)).flatMap { $0.size.width > 0 && $0.size.height > 0 ? $0 : nil }
      if doc.drawingFailed != (image == nil) { doc.drawingFailed = image == nil }
      if let image { viewer.show(image, bytes: nil) }
    }
  }
}

// MARK: - Picture

/// Shows the whole picture until the user zooms. Pinch, ⌘+ and ⌘−, double-click for full size,
/// and drag to move around.
final class PictureScrollView: NSScrollView {
  fileprivate let canvas = PictureCanvas()
  private(set) var fits = true
  var zoom: ((MediaViewer.Zoom) -> Void)?
  private static let margin: CGFloat = 16

  init() {
    super.init(frame: .zero)
    contentView = CenteringClipView()
    contentView.postsBoundsChangedNotifications = true
    documentView = canvas
    hasVerticalScroller = true
    hasHorizontalScroller = true
    autohidesScrollers = true
    // Scrollers that take room would change the size the picture is fitted to.
    scrollerStyle = .overlay
    allowsMagnification = true
    minMagnification = 0.01
    maxMagnification = 32
    NotificationCenter.default.addObserver(
      self, selector: #selector(pinched), name: NSScrollView.willStartLiveMagnifyNotification, object: self)
  }

  required init?(coder: NSCoder) { nil }

  func show(_ image: NSImage) {
    let resized = canvas.image?.size != image.size
    canvas.image = image
    canvas.setAccessibilityLabel("Picture, \(Int(image.size.width)) by \(Int(image.size.height))")
    // The same picture written again keeps the user's place in it.
    if resized {
      canvas.setFrameSize(image.size)
      fits = true
    }
    canvas.needsDisplay = true
    refit()
  }

  func apply(_ zoom: MediaViewer.Zoom) {
    let middle = NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    fits = zoom == .fit
    switch zoom {
    case .larger: setMagnification(magnification * 1.25, centeredAt: middle)
    case .smaller: setMagnification(magnification / 1.25, centeredAt: middle)
    case .actual: setMagnification(1, centeredAt: middle)
    case .fit: refit()
    }
  }

  @objc private func pinched() { fits = false }

  override func setFrameSize(_ size: NSSize) {
    super.setFrameSize(size)
    refit()
  }

  /// The magnification that shows all of it. Small pictures stay at their own size.
  private var fitting: CGFloat {
    guard let size = canvas.image?.size, size.width > 0, size.height > 0 else { return 1 }
    let room = CGSize(width: max(1, frame.width - 2 * Self.margin), height: max(1, frame.height - 2 * Self.margin))
    return min(1, room.width / size.width, room.height / size.height)
  }

  private func refit() {
    guard fits, frame.width > 0, frame.height > 0 else { return }
    if magnification != fitting { magnification = fitting }
    // Centered by the clip view, which is only asked when it scrolls.
    contentView.scroll(to: contentView.constrainBoundsRect(contentView.bounds).origin)
    reflectScrolledClipView(contentView)
  }

  func toggleActualSize(at point: NSPoint) {
    guard fits else { return apply(.fit) }
    fits = false
    setMagnification(fitting < 1 ? 1 : 2, centeredAt: point)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard let asked = MediaViewer.zoom(for: event, in: self) else { return super.performKeyEquivalent(with: event) }
    zoom?(asked)
    return true
  }

  @objc func copy(_ sender: Any?) {
    guard let image = canvas.image else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([image])
  }
}

/// Keeps a picture smaller than the panel in the middle of it.
private final class CenteringClipView: NSClipView {
  override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
    var rect = super.constrainBoundsRect(proposed)
    guard let size = documentView?.frame.size else { return rect }
    if size.width < rect.width { rect.origin.x = (size.width - rect.width) / 2 }
    if size.height < rect.height { rect.origin.y = (size.height - rect.height) / 2 }
    return rect
  }
}

private final class PictureCanvas: NSView {
  var image: NSImage?
  override var acceptsFirstResponder: Bool { true }
  private var scroller: PictureScrollView? { enclosingScrollView as? PictureScrollView }

  override func draw(_ dirtyRect: NSRect) {
    guard let image else { return }
    // The rect can reach past the view: views don't clip by default since macOS 14.
    drawChecks(dirtyRect.intersection(bounds))
    // Pixels stay sharp when enlarged; shrunk, they are smoothed.
    NSGraphicsContext.current?.imageInterpolation = (scroller?.magnification ?? 1) >= 2 ? .none : .high
    image.draw(in: bounds)
  }

  /// Behind the see-through parts, so a dark icon still shows on a dark theme. The squares keep
  /// their size on screen at any zoom.
  private func drawChecks(_ dirty: NSRect) {
    guard !dirty.isEmpty else { return }
    let side = 8 / max(0.01, scroller?.magnification ?? 1)
    NSColor(white: 0.62, alpha: 1).setFill()
    dirty.fill()
    // AppKit can ask for far more than is on screen of a picture zoomed a long way in.
    guard dirty.width / side * (dirty.height / side) < 200_000 else { return }
    NSColor(white: 0.54, alpha: 1).setFill()
    var squares: [NSRect] = []
    for row in Int(dirty.minY / side)...max(Int(dirty.minY / side), Int(dirty.maxY / side)) {
      for column in Int(dirty.minX / side)...max(Int(dirty.minX / side), Int(dirty.maxX / side)) where (row + column) % 2 == 0 {
        squares.append(NSRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side).intersection(bounds))
      }
    }
    squares.fill()
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    if event.clickCount == 2 { scroller?.toggleActualSize(at: convert(event.locationInWindow, from: nil)) }
  }

  override func mouseDragged(with event: NSEvent) {
    guard let scroller else { return }
    let clip = scroller.contentView
    var origin = clip.bounds.origin
    origin.x -= event.deltaX / scroller.magnification
    origin.y += event.deltaY / scroller.magnification
    clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
    scroller.reflectScrolledClipView(clip)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = NSMenu()
    let item = menu.addItem(withTitle: "Copy Image", action: #selector(PictureScrollView.copy(_:)), keyEquivalent: "")
    item.target = scroller
    return menu
  }

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .image }
}

// MARK: - PDF

/// PDFKit's own view: continuous pages, text to select and copy, links, pinch and page keys.
final class PageView: PDFView {
  // Not the view itself: PDFKit asks its delegate what it would do on its own, without end.
  private let links = PageLinks()
  var zoom: ((MediaViewer.Zoom) -> Void)?

  init() {
    super.init(frame: .zero)
    displayMode = .singlePageContinuous
    autoScales = true
    delegate = links
    // It would take a file dragged over the page and do nothing with it: the editor opens those.
    unregisterDraggedTypes()
  }

  required init?(coder: NSCoder) { nil }

  /// A PDF written again (an agent rebuilding it) stays on the page being read, at its zoom.
  func show(_ next: PDFDocument) {
    let fitted = autoScales, scale = scaleFactor
    let place = currentDestination
    let index = place?.page.flatMap { document?.index(for: $0) }
    document = next
    if fitted { autoScales = true } else { scaleFactor = scale }
    // An empty or locked document has no page to go to.
    if let place, let index, index != NSNotFound, next.pageCount > 0, let page = next.page(at: min(index, next.pageCount - 1)) {
      go(to: PDFDestination(page: page, at: place.point))
    }
  }

  /// Form fields could be filled in, but nothing here saves them.
  func lockForms() {
    for page in visiblePages {
      for field in page.annotations where field.type == "Widget" && !field.isReadOnly { field.isReadOnly = true }
    }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard let asked = MediaViewer.zoom(for: event, in: self) else { return super.performKeyEquivalent(with: event) }
    zoom?(asked)
    return true
  }
}

@MainActor
private final class PageLinks: NSObject, @preconcurrency PDFViewDelegate {
  /// A PDF can link to anything, including files and other apps' schemes. Only the web opens.
  func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
    guard !Snapshots.isIsolatedRun, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else {
      return NSSound.beep()
    }
    NSWorkspace.shared.open(url)
  }
}

// MARK: - Toolbar

/// What the file is, and how large it is shown.
struct MediaControls: View {
  let viewer: MediaViewer
  let width: CGFloat

  var body: some View {
    HStack(spacing: 8) {
      if width >= 440 {
        Text([viewer.pages > 0 ? "Page \(viewer.page) of \(viewer.pages)" : nil, viewer.detail].compactMap { $0 }.joined(separator: " · "))
          .font(Theme.ui(11)).monospacedDigit()
          .foregroundStyle(Theme.textMuted)
      }
      HStack(spacing: 0) {
        button("minus", "Zoom out (⌘−)") { viewer.zoom(.smaller) }
        Button { viewer.zoom(viewer.fits ? .actual : .fit) } label: {
          Text("\(Int((viewer.scale * 100).rounded()))%")
            .font(Theme.ui(11, .medium)).monospacedDigit()
            .foregroundStyle(viewer.fits ? Theme.textMuted : Theme.text)
            .frame(width: 44, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(viewer.fits ? "Show at full size" : "Fit in the panel (⌘0)")
        button("plus", "Zoom in (⌘+)") { viewer.zoom(.larger) }
      }
      .padding(.horizontal, 2)
      .outlined(Theme.bg, radius: Theme.corner(5))
    }
    .lineLimit(1)
    .fixedSize()
  }

  private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.textMuted)
        .frame(width: 22, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
  }
}
