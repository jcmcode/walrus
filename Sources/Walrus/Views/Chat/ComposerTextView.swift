import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// Everything else edits text.
enum ComposerKey { case enter, tab, backtab, escape, up, down, deleteBackward }

/// What the `NSTextView` actually holds. A returned prompt waits for the next view update,
/// and never replaces an IME composition, so edits can be made to an older revision than the
/// model has (`AppModel.draftRestores`).
@MainActor
final class ComposerEditorSync {
  /// The draft revision whose text the view last installed (or already showed).
  var installed = 0
  /// A send or another editor can install text between frames. Keep Return from acting on
  /// that unseen draft until the next view update. A native edit here needs no such wait.
  var awaitingDisplay = false
  let suggestions = SuggestionState()
  weak var textView: ComposerNSTextView?
  var selection = NSRange(location: 0, length: 0)
  var completion: (text: String, cursor: Int)?

  /// Navigation can ask for the keyboard while the binding still says we have it.
  func requestFocus() {
    guard let textView else { return }
    textView.coordinator?.requestFocus(textView, explicit: true)
  }

  /// A command can be followed by another key before SwiftUI renders. Start that edit in the
  /// replacement text, with the same caret and undo history as after a regular view update.
  func install(_ text: String, revision: Int = 0) {
    guard let tv = textView, let coordinator = tv.coordinator else { return }
    if coordinator.install(text, revision: revision, in: tv) { coordinator.recomputeHeight(tv) }
  }

  func cursor(in text: String) -> Int {
    if let completion, ComposerText.matches(completion.text, text) { return completion.cursor }
    guard ComposerText.matches(text, buffer) else { return text.utf16.count }
    return selection.length == 0 ? selection.location : -1
  }

  /// The view's contents as of the last install or edit.
  var buffer = ""
  /// The view's contents just before the edit being reported to the binding.
  var editedFrom = ""
  /// Reloads after another composer of the same thread edited the draft (`ComposerPeers`).
  var adopt: (() -> Void)?
  /// The button acts on the current draft, even when the controls outlive many edits.
  var submit: (() -> Void)?
  /// A provider can outlive its original page. The current editor knows which draft,
  /// recalled prompt and device are actually on screen.
  var receiveNewChatDrop: ((DroppedContent) -> Void)?
}

/// A plain-text `NSTextView` that grows from one line to `maxLines` and then scrolls.
///
/// Not a SwiftUI `TextField`: its field editor swallows file and image drops (typing the path into
/// the message) and ignores pasted images. Here those go to `onAttach`, and the text being written
/// stays as it was.
struct ComposerTextView: NSViewRepresentable {
  @Binding var text: String
  /// Mirrors whether the editor is first responder. Setting it true asks for focus.
  @Binding var focused: Bool
  /// Height the text needs, clamped to 1…`maxLines` lines.
  @Binding var height: CGFloat
  /// True while an attachable drag hovers the editor (the pane shows its drop overlay).
  @Binding var dropTargeted: Bool
  /// The draft revision `text` belongs to, and where the view reports what it installed.
  var revision = 0
  var sync: ComposerEditorSync?
  private static let maxLines: CGFloat = 12
  /// Read when an event or delayed focus request lands, even if SwiftUI hasn't redrawn yet.
  var acceptsInput: () -> Bool
  /// Modifiers are only ⇧⌃⌥⌘. Returns true if it consumed the key.
  var onKey: (ComposerKey, NSEvent.ModifierFlags) -> Bool
  var onAttach: (DroppedContent) -> Void
  var onEarlyTyping: ((NSEvent) -> Void)?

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
    // Leave the popups and their Return / Escape keys to the file and command suggestions.
    tv.isAutomaticTextCompletionEnabled = false
    tv.inlinePredictionType = .no
    if #available(macOS 15, *) { tv.mathExpressionCompletionType = .no }
    tv.isAutomaticSpellingCorrectionEnabled = false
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
    let styleChanged = coordinator.applyStyleIfNeeded(tv)
    if tv.isEditable != isEnabled {
      tv.isEditable = isEnabled
      tv.isSelectable = isEnabled
    }
    if coordinator.install(text, revision: revision, in: tv) || styleChanged { coordinator.recomputeHeight(tv) }
    sync?.awaitingDisplay = false
    if !isEnabled || coordinator.covered {
      // Archived, handed off, or behind the editor while focused: don't keep taking keys. Any
      // composer may be put there, so it is handled here, not by each owner.
      if let window = tv.window, window.firstResponder === tv {
        DispatchQueue.main.async {
          if !coordinator.parent.isEnabled || coordinator.covered, window.firstResponder === tv { window.makeFirstResponder(nil) }
        }
      }
    } else if focused, tv.window?.firstResponder !== tv {
      // Only ever *take* focus here; losing it is `Coordinator.syncFocus`'s job.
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
    /// For requests that land later.
    var covered = false
    /// Per editor: with the window's shared manager, ⌘Z could wipe another pane's draft.
    let undo = UndoManager()
    private var style: (design: Font.Design, text: Color, accent: Color)?
    private var pendingHeight: CGFloat?
    private var deferredForComposition = false
    private var focusPending = false
    private var focusGeneration = 0

    init(_ parent: ComposerTextView) { self.parent = parent }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    /// An input method owns its marked text until it commits or cancels.
    @MainActor func install(_ text: String, revision: Int, in tv: NSTextView) -> Bool {
      let changed = !ComposerText.matches(tv.string, text)
      deferredForComposition = changed && tv.hasMarkedText()
      guard !deferredForComposition else { return false }
      let sync = parent.sync
      if changed {
        tv.breakUndoCoalescing()
        undo.removeAllActions()
        let cursor = sync?.completion.flatMap { ComposerText.matches($0.text, text) ? $0.cursor : nil } ?? text.utf16.count
        tv.string = text
        tv.setSelectedRange(NSRange(location: cursor, length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
      }
      if let sync {
        if changed || sync.installed != revision { sync.suggestions.pending = nil }
        sync.installed = revision
        sync.selection = tv.selectedRange()
        sync.completion = nil
        sync.buffer = text
      }
      return changed
    }

    /// Unmarking can leave the string unchanged. Neither textDidChange nor another view update
    /// will then arrive to install a draft that was returned during composition.
    func compositionEnded(_ tv: NSTextView) {
      guard deferredForComposition else { return }
      DispatchQueue.main.async { [weak tv] in
        guard let tv, self.deferredForComposition, self.parent.sync?.textView === tv else { return }
        self.parent.sync?.install(self.parent.text, revision: self.parent.revision)
      }
    }

    /// AppKit keeps these; reapplying them while typing can invalidate text layout for nothing.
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
      // Edits are recorded in textDidChange; an install sets the selection before updating buffer.
      guard let tv = notification.object as? NSTextView, let sync = parent.sync,
        sync.selection != tv.selectedRange(), ComposerText.matches(tv.string, sync.buffer) else { return }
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
      let value = tv.string
      if let sync = parent.sync {
        sync.selection = tv.selectedRange()
        sync.completion = nil
        sync.suggestions.pending = nil
        // The next Tab can land before the popup redraws for the new query.
        if sync.suggestions.index != 0 { sync.suggestions.index = 0 }
        if sync.suggestions.marked != tv.hasMarkedText() { sync.suggestions.marked = tv.hasMarkedText() }
        sync.editedFrom = sync.buffer
        sync.buffer = value
      }
      if !ComposerText.matches(parent.text, value) { parent.text = value }
      recomputeHeight(tv)
    }

    func recomputeHeight(_ tv: NSTextView) {
      // Before the first layout there is no width, and every character would wrap to its own line.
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

    /// Coalesce requests across renders. A click that lands before this block runs wins,
    /// including one that moved a shared field editor to another control.
    func requestFocus(_ tv: ComposerNSTextView, explicit: Bool = false) {
      // A new navigation request supersedes the previous one. An unrelated redraw while
      // a resignation is waiting to reach the binding must leave that resignation intact.
      if explicit {
        focusGeneration &+= 1
        focusPending = false
      }
      guard let window = tv.window, window.firstResponder !== tv, !focusPending else { return }
      let generation = focusGeneration
      let previous = window.firstResponder
      let field = (previous as? NSTextView)?.delegate
      focusPending = true
      Task { @MainActor [weak self, weak tv, weak window, weak previous, weak field] in
        let ready = await window?.readyForFocusAfterSheet() == true
        guard let self, generation == self.focusGeneration else { return }
        self.focusPending = false
        guard let tv, let window, tv.window === window, self.parent.focused, window.firstResponder !== tv else { return }
        let stayed = window.firstResponder === previous && (previous as? NSTextView)?.delegate === field
        guard ready, stayed || window.firstResponder === window || window.firstResponder == nil,
          tv.canReceiveInput, window.makeFirstResponder(tv)
        else { self.parent.focused = false; return }
      }
    }

    /// From the actual first responder. Deferred because a responder change can happen inside a
    /// SwiftUI update; read at run time so a burst of changes settles on the truth.
    func syncFocus(_ tv: NSTextView) {
      let generation = focusGeneration
      DispatchQueue.main.async { [weak tv] in
        let isFirst = tv.map { $0.window?.firstResponder === $0 } ?? false
        guard isFirst || generation == self.focusGeneration else { return }
        if self.parent.focused != isFirst { self.parent.focused = isFirst }
      }
    }

    func setDropTargeted(_ t: Bool) {
      guard parent.dropTargeted != t else { return }
      parent.dropTargeted = t
    }

    /// Staged off the main thread (file copies, HEIC/TIFF → PNG).
    func attach(_ payload: AttachmentPayload) {
      Task { @MainActor [onAttach = parent.onAttach] in
        onAttach(await payload.resolve())
      }
    }
  }
}

/// Files and images go to the tray, folders into the text (`AttachmentStaging.folderMentions`).
struct DroppedContent: Sendable {
  var attachments: [Attachment] = []
  var folders: [URL] = []
  var isEmpty: Bool { attachments.isEmpty && folders.isEmpty }
}

/// Read while the pasteboard is still valid; resolved into attachments off the main thread.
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

  /// Formats agents take as-is first.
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

  /// Files and folders first, else image data. With `preferText`, a pasteboard that also carries
  /// real text is left to the text path: Office puts a picture of copied text beside the text. A
  /// lone URL doesn't count as text, since browsers' "Copy Image" puts the image's address there.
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

final class ComposerNSTextView: NSTextView {
  weak var coordinator: ComposerTextView.Coordinator?
  /// The current drag is one we turn into attachments, so super never sees any of it.
  private var interceptingDrag = false

  /// Overridden rather than registered: NSTextView re-registers this list whenever it becomes
  /// editable, and its default would bring back RTF, HTML, PDF and friends.
  override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
    [.fileURL] + AttachmentPayload.imageTypes + [.string]
  }

  /// A click that brings the window forward also puts the caret here (as `WalrusTerminalView`).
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
    if ok {
      coordinator?.parent.sync?.suggestions.pending = nil
      coordinator?.syncFocus(self)
    }
    return ok
  }

  override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    coordinator?.parent.sync?.suggestions.marked = hasMarkedText()
  }

  override func unmarkText() {
    super.unmarkText()
    coordinator?.parent.sync?.suggestions.marked = false
    coordinator?.compositionEnded(self)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // A focus request made before the view had a window lands now.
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

  /// The previous responder can still have a key queued after an overlay took the screen.
  var canReceiveInput: Bool {
    guard let window, window.attachedSheet == nil, isEditable, !isHiddenOrHasHiddenAncestor else { return false }
    guard let coordinator else { return true }
    return !coordinator.covered && coordinator.parent.acceptsInput()
  }

  override func keyDown(with event: NSEvent) {
    guard canReceiveInput else {
      if !event.isARepeat, !hasMarkedText(), event.modifierFlags.intersection([.command, .control, .option, .function]).isEmpty,
        let characters = event.characters?.unicodeScalars, characters.count == 1, let scalar = characters.first,
        !CharacterSet.controlCharacters.contains(scalar), !(0xF700...0xF8FF).contains(scalar.value) {
        coordinator?.parent.onEarlyTyping?(event)
      }
      return
    }
    // Let an IME finish composing before Return/Escape/arrows mean anything to us.
    if !hasMarkedText(), let key = Self.key(for: event), let c = coordinator {
      let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
      // Holding Delete to clear the text must not also discard every staged attachment.
      if event.isARepeat, key == .deleteBackward, string.isEmpty, modifiers.isEmpty { return }
      // Held down, these would go on to send, or answer the next approval, unseen.
      if event.isARepeat, key == .enter || key == .escape, modifiers.isEmpty || modifiers == [.command, .option] {
        return
      }
      if c.parent.onKey(key, modifiers) { return }
    }
    super.keyDown(with: event)
  }

  /// NSTextView maps Escape to word completion; pass it up the chain like a text field would.
  override func cancelOperation(_ sender: Any?) {
    nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender)
  }

  /// Tab moves focus rather than typing a tab character.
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
    guard canReceiveInput else { return }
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
    // AppKit still offers it the drag under a file being read.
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
