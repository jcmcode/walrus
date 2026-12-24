import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// Keys the composer intercepts (popups, send, history). Everything else edits text.
enum ComposerKey { case enter, tab, backtab, escape, up, down, deleteBackward }

/// What the `NSTextView` actually holds, for a composer whose draft can be rewritten from
/// outside (`AppModel.draftRestores`). The view installs a new `text` only on its next
/// update, and never over an IME composition, so for a while its edits are made to an
/// older revision of the draft than the model has.
@MainActor
final class ComposerEditorSync {
  /// The draft revision whose text the view last installed (or already showed).
  var installed = 0
  let suggestions = SuggestionState()
  weak var textView: NSTextView?
  var selection = NSRange(location: 0, length: 0)
  var completion: (text: String, cursor: Int)?

  func cursor(in text: String) -> Int {
    if completion?.text == text, let completion { return completion.cursor }
    guard text == buffer else { return text.utf16.count }
    return selection.length == 0 ? selection.location : -1
  }

  /// The view's contents as of the last install or edit.
  var buffer = ""
  /// The view's contents just before the edit being reported to the binding.
  var editedFrom = ""
  /// Reloads this composer from the model's draft after another composer of the same
  /// thread edited it (`ComposerPeers`).
  var adopt: (() -> Void)?
}

/// The composer's editor: a plain-text `NSTextView` that grows from one line to
/// `maxLines` and then scrolls.
///
/// It replaces a SwiftUI `TextField` because the field editor behind one swallows
/// file and image drops (typing the file's path into your message) and ignores
/// pasted images. Here a pasted screenshot, a Finder copy or a drop of files or
/// images goes to `onAttach` as attachments, and the text you're writing stays as it was.
struct ComposerTextView: NSViewRepresentable {
  @Binding var text: String
  /// Mirrors whether the editor is first responder. Setting it true asks for focus.
  @Binding var focused: Bool
  /// Height the text needs, clamped to 1…`maxLines` lines. Drives the SwiftUI frame.
  @Binding var height: CGFloat
  /// True while an attachable drag hovers the editor (the pane shows its drop overlay).
  @Binding var dropTargeted: Bool
  /// The draft revision `text` belongs to, and where the view reports what it installed.
  var revision = 0
  var sync: ComposerEditorSync?
  private static let maxLines: CGFloat = 12
  /// Gets the key and its modifiers (only ⇧⌃⌥⌘); returns true if it consumed the key.
  var onKey: (ComposerKey, NSEvent.ModifierFlags) -> Bool
  var onAttach: (DroppedContent) -> Void

  @Environment(\.isEnabled) private var isEnabled

  static let fontSize: CGFloat = 13

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder

    let tv = ComposerNSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
    tv.coordinator = context.coordinator
    tv.minSize = .zero
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainer?.widthTracksTextView = true
    tv.textContainer?.lineFragmentPadding = 0
    tv.textContainerInset = .zero
    tv.drawsBackground = false
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticLinkDetectionEnabled = false
    tv.delegate = context.coordinator
    tv.registerForDraggedTypes(tv.acceptableDragTypes)
    scroll.documentView = tv
    context.coordinator.applyStyleIfNeeded(tv)
    tv.string = text
    tv.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
    sync?.textView = tv
    sync?.selection = tv.selectedRange()
    sync?.installed = revision
    sync?.buffer = text
    context.coordinator.recomputeHeight(tv)
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    let coordinator = context.coordinator
    coordinator.parent = self
    coordinator.covered = context.environment.workspaceCovered
    guard let tv = scroll.documentView as? ComposerNSTextView else { return }
    var needsLayout = coordinator.applyStyleIfNeeded(tv)
    if tv.isEditable != isEnabled {
      tv.isEditable = isEnabled
      tv.isSelectable = isEnabled
    }
    // Never clobber an in-progress IME composition.
    if tv.string != text, !tv.hasMarkedText() {
      // Sent, cleared, or replaced (history, completion): earlier undo steps no longer apply.
      tv.breakUndoCoalescing()
      coordinator.undo.removeAllActions()
      let cursor = sync?.completion.flatMap { $0.text == text ? $0.cursor : nil } ?? text.utf16.count
      tv.string = text
      needsLayout = true
      tv.setSelectedRange(NSRange(location: cursor, length: 0))
      tv.scrollRangeToVisible(tv.selectedRange())
    }
    if tv.string == text, let sync {
      sync.installed = revision
      sync.selection = tv.selectedRange()
      sync.completion = nil
      sync.buffer = text
    }
    if needsLayout { coordinator.recomputeHeight(tv) }
    if !isEnabled || coordinator.covered {
      // Archived / handed off while focused, or behind the editor: don't keep taking keys. Any
      // composer may be put there, so it is seen to here and not left to each owner.
      if let window = tv.window, window.firstResponder === tv {
        DispatchQueue.main.async {
          if !coordinator.parent.isEnabled || coordinator.covered, window.firstResponder === tv { window.makeFirstResponder(nil) }
        }
      }
    } else if focused, tv.window?.firstResponder !== tv {
      // Only ever *take* focus here; losing it happens when something else becomes first
      // responder (see `Coordinator.syncFocus`).
      coordinator.requestFocus(tv)
    }
  }

  /// The AppKit twin of `Theme.ui(13)`, honoring the theme's UI design (mono / rounded).
  static func nsFont() -> NSFont {
    let base = NSFont.systemFont(ofSize: fontSize)
    let design: NSFontDescriptor.SystemDesign
    switch Theme.palette.uiDesign {
    case .monospaced: design = .monospaced
    case .rounded: design = .rounded
    case .serif: design = .serif
    default: design = .default
    }
    guard let d = base.fontDescriptor.withDesign(design) else { return base }
    return NSFont(descriptor: d, size: fontSize) ?? base
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: ComposerTextView
    /// `workspaceCovered`, for requests that land later.
    var covered = false
    /// Per-editor undo. The window's shared manager would let ⌘Z in one split pane
    /// walk back into (and wipe) another pane's draft.
    let undo = UndoManager()
    private var style: (design: Font.Design, text: Color, accent: Color)?
    private var pendingHeight: CGFloat?

    init(_ parent: ComposerTextView) { self.parent = parent }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    /// AppKit keeps these attributes between updates. Reapplying them while typing
    /// can invalidate text layout even when only the surrounding transcript changed.
    @MainActor @discardableResult
    func applyStyleIfNeeded(_ tv: NSTextView) -> Bool {
      let next = (design: Theme.palette.uiDesign, text: Theme.text, accent: Theme.accent)
      if let style, style == next { return false }
      style = next
      let font = ComposerTextView.nsFont()
      let color = NSColor(next.text)
      let accent = NSColor(next.accent)
      let para = NSMutableParagraphStyle()
      para.lineSpacing = 2
      tv.font = font
      tv.defaultParagraphStyle = para
      tv.textColor = color
      tv.typingAttributes = [.font: font, .foregroundColor: color, .paragraphStyle: para]
      tv.insertionPointColor = accent
      tv.selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.28)]
      return true
    }

    func textViewDidChangeSelection(_ notification: Notification) {
      // During an edit textDidChange records the new selection with the text.
      // An install from SwiftUI also sets the selection before updating buffer.
      guard let tv = notification.object as? NSTextView, let sync = parent.sync,
        tv.string == sync.buffer, sync.selection != tv.selectedRange() else { return }
      let previous = sync.cursor(in: sync.buffer)
      sync.selection = tv.selectedRange()
      sync.suggestions.pending = nil
      if Mentions.active(in: sync.buffer, cursor: previous) != nil
        || Mentions.active(in: sync.buffer, cursor: sync.cursor(in: sync.buffer)) != nil
      {
        sync.suggestions.index = 0
        sync.suggestions.selectionRevision += 1
      }
    }

    func textDidChange(_ notification: Notification) {
      guard let tv = notification.object as? NSTextView else { return }
      if let sync = parent.sync {
        sync.selection = tv.selectedRange()
        sync.completion = nil
        sync.suggestions.pending = nil
        sync.editedFrom = sync.buffer
        sync.buffer = tv.string
      }
      if parent.text != tv.string { parent.text = tv.string }
      recomputeHeight(tv)
    }

    func recomputeHeight(_ tv: NSTextView) {
      // Before the first layout pass the view has no width, and wrapping against zero
      // would report every character on its own line.
      guard tv.bounds.width >= 1, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
      lm.ensureLayout(for: tc)
      let line = lm.defaultLineHeight(for: tv.font ?? ComposerTextView.nsFont()) + 2
      let used = max(lm.usedRect(for: tc).height, line)
      let h = ceil(min(used, line * ComposerTextView.maxLines))
      if pendingHeight != nil {
        pendingHeight = h
        return
      }
      guard abs(h - parent.height) > 0.5 else { return }
      pendingHeight = h
      DispatchQueue.main.async {
        guard let latest = self.pendingHeight else { return }
        self.pendingHeight = nil
        if abs(latest - self.parent.height) > 0.5 { self.parent.height = latest }
      }
    }

    /// Make `tv` first responder once it's in a window, unless the request went stale
    /// (focus moved elsewhere, or the composer was disabled) by the time this runs.
    func requestFocus(_ tv: NSTextView) {
      DispatchQueue.main.async { [weak tv] in
        guard let tv, self.parent.focused, !self.covered, tv.isEditable, let window = tv.window,
          window.firstResponder !== tv
        else { return }
        window.makeFirstResponder(tv)
      }
    }

    /// Sets `focused` from AppKit's actual first responder. Deferred because a responder
    /// change can happen inside a SwiftUI update (a pane being torn down), and read at
    /// run time so a burst of changes settles on the truth.
    func syncFocus(_ tv: NSTextView) {
      DispatchQueue.main.async { [weak tv] in
        let isFirst = tv.map { $0.window?.firstResponder === $0 } ?? false
        if self.parent.focused != isFirst { self.parent.focused = isFirst }
      }
    }

    func setDropTargeted(_ t: Bool) {
      guard parent.dropTargeted != t else { return }
      parent.dropTargeted = t
    }

    /// Stage off the main thread (file copies, HEIC/TIFF → PNG), then hand to the composer.
    func attach(_ payload: AttachmentPayload) {
      Task { @MainActor in
        self.parent.onAttach(await payload.resolve())
      }
    }
  }
}

/// What a paste or drop adds to a message: files and images for the tray, and folders, which
/// go into the text as paths (`AttachmentStaging.folderMentions`).
struct DroppedContent: Sendable {
  var attachments: [Attachment] = []
  var folders: [URL] = []
  var isEmpty: Bool { attachments.isEmpty && folders.isEmpty }
}

/// What a paste or drop carried, read synchronously while the pasteboard is still valid
/// and resolved into attachments later, off the main thread.
enum AttachmentPayload: Sendable {
  case files([URL])
  case image(Data, typeIdentifier: String)

  func resolve() async -> DroppedContent {
    await Task.detached(priority: .userInitiated) { () -> DroppedContent in
      switch self {
      case .files(let urls):
        return DroppedContent(
          attachments: AttachmentStaging.attachments(for: urls), folders: urls.filter(AttachmentStaging.isFolder))
      case .image(let data, let type):
        guard let (bytes, ext) = AttachmentStaging.normalized(data, typeIdentifier: type),
          let a = try? AttachmentStaging.stage(imageData: bytes, ext: ext)
        else { return DroppedContent() }
        return DroppedContent(attachments: [a])
      }
    }.value
  }

  /// Image types worth attaching, formats agents take as-is first.
  static let imageTypes: [NSPasteboard.PasteboardType] = [
    .png, .init(UTType.jpeg.identifier), .init(UTType.gif.identifier), .init(UTType.webP.identifier),
    .init(UTType.heic.identifier), .tiff,
  ]

  /// A menu opening or drag entering the window should never materialize image bytes.
  static func canAttach(from pb: NSPasteboard) -> Bool {
    pb.availableType(from: imageTypes) != nil || !fileURLs(in: pb).isEmpty
  }

  private static func fileURLs(in pb: NSPasteboard) -> [URL] {
    let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    return urls.filter { AttachmentStaging.isAttachableFile($0) || AttachmentStaging.isFolder($0) }
  }

  /// The attachable content of a pasteboard: files and folders first, else image data.
  /// With `preferText`, a pasteboard that also carries real text is left to the text
  /// path: Office and friends put a picture of copied text beside the text. A lone URL
  /// doesn't count as text, since browsers' "Copy Image" puts the image's address there.
  static func read(_ pb: NSPasteboard, preferText: Bool) -> AttachmentPayload? {
    let urls = fileURLs(in: pb)
    if !urls.isEmpty { return .files(urls) }
    guard let type = pb.availableType(from: imageTypes) else { return nil }
    if preferText, let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !s.isEmpty, !isLoneURL(s)
    {
      return nil
    }
    guard let data = pb.data(forType: type) else { return nil }
    return .image(data, typeIdentifier: type.rawValue)
  }

  private static func isLoneURL(_ s: String) -> Bool {
    guard !s.contains(where: \.isWhitespace), let url = URL(string: s), let scheme = url.scheme else { return false }
    return ["http", "https", "file", "data"].contains(scheme.lowercased())
  }
}

/// Routes keys to the composer and turns pastes/drops of files or images into attachments.
final class ComposerNSTextView: NSTextView {
  weak var coordinator: ComposerTextView.Coordinator?
  /// The current drag is one we turn into attachments (so super never sees any of it).
  private var interceptingDrag = false

  /// Files and images become attachments; plain text still drags in as text. Overridden
  /// rather than just registered: NSTextView re-registers this list whenever it becomes
  /// editable again, and its default would bring back RTF, HTML, PDF and friends.
  override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
    [.fileURL] + AttachmentPayload.imageTypes + [.string]
  }

  /// A click that brings the window forward also puts the caret here, like a click on a
  /// terminal (`WalrusTerminalView`): otherwise the keyboard stayed wherever it was before.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isEditable }

  override func mouseDown(with event: NSEvent) {
    TranscriptCommands.shared.userActed()
    super.mouseDown(with: event)
  }

  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    if ok { coordinator?.syncFocus(self) }
    return ok
  }

  override func resignFirstResponder() -> Bool {
    let ok = super.resignFirstResponder()
    if ok { coordinator?.syncFocus(self) }
    return ok
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // A focus request made before the view had a window (first appearance) lands now.
    if window != nil, let c = coordinator, c.parent.focused { c.requestFocus(self) }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil, interceptingDrag {
      interceptingDrag = false
      coordinator?.setDropTargeted(false)
    }
  }

  override func setFrameSize(_ newSize: NSSize) {
    let widthChanged = abs(newSize.width - frame.width) > 0.5
    super.setFrameSize(newSize)
    // Pane resizes rewrap the text without going through SwiftUI's update.
    if widthChanged { coordinator?.recomputeHeight(self) }
  }

  override func keyDown(with event: NSEvent) {
    // Let an IME finish composing before Return/Escape/arrows mean anything to us.
    if isEditable, !hasMarkedText(), let key = Self.key(for: event), let c = coordinator,
      c.parent.onKey(key, event.modifierFlags.intersection([.shift, .control, .option, .command]))
    {
      return
    }
    super.keyDown(with: event)
  }

  /// NSTextView maps Escape to word completion; pass it up the chain like a text field would.
  override func cancelOperation(_ sender: Any?) {
    nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender)
  }

  /// Tab moves focus, as it did in the text field, rather than typing a tab character.
  override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
  override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }

  private static func key(for e: NSEvent) -> ComposerKey? {
    switch e.keyCode {
    case 36, 76: return .enter  // return, keypad enter
    case 48: return e.modifierFlags.contains(.shift) ? .backtab : .tab
    case 53: return .escape
    case 126: return .up
    case 125: return .down
    case 51: return .deleteBackward
    default: return nil
    }
  }

  // MARK: Paste

  override func paste(_ sender: Any?) {
    guard isEditable else { return }
    if let payload = AttachmentPayload.read(.general, preferText: true) {
      coordinator?.attach(payload)
      return
    }
    // Rich text from other apps arrives as plain text in our typing attributes.
    pasteAsPlainText(sender)
  }

  override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
    if item.action == #selector(paste(_:)), isEditable,
      AttachmentPayload.canAttach(from: .general)
    {
      return true
    }
    return super.validateUserInterfaceItem(item)
  }

  // MARK: Drop
  // A drag is either entirely ours (files / images → attachments) or entirely super's
  // (text), decided once on entry so the AppKit callbacks stay paired.

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    // Under a file being read, AppKit still offers it the drag.
    guard coordinator?.covered != true else { return [] }
    interceptingDrag = isEditable && AttachmentPayload.canAttach(from: sender.draggingPasteboard)
    guard interceptingDrag else { return isEditable ? super.draggingEntered(sender) : [] }
    coordinator?.setDropTargeted(true)
    return .copy
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard isEditable, coordinator?.covered != true else { return [] }
    return interceptingDrag ? .copy : super.draggingUpdated(sender)
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    if interceptingDrag {
      coordinator?.setDropTargeted(false)
    } else {
      super.draggingExited(sender)
    }
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    if interceptingDrag {
      interceptingDrag = false
      coordinator?.setDropTargeted(false)
    } else {
      super.draggingEnded(sender)
    }
  }

  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard isEditable else { return false }
    return interceptingDrag || super.prepareForDragOperation(sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard isEditable else { return false }
    guard interceptingDrag else { return super.performDragOperation(sender) }
    coordinator?.setDropTargeted(false)
    guard let payload = AttachmentPayload.read(sender.draggingPasteboard, preferText: false) else { return false }
    coordinator?.attach(payload)
    window?.makeFirstResponder(self)
    return true
  }

  override func concludeDragOperation(_ sender: NSDraggingInfo?) {
    if !interceptingDrag { super.concludeDragOperation(sender) }
  }
}
