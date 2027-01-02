import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// Decoded off the main thread and cached by path, so a big screenshot doesn't stall typing.
@MainActor
enum Thumbnails {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 200
    return c
  }()

  static func cached(_ path: String, maxPixel: Int) -> NSImage? {
    cache.object(forKey: "\(maxPixel)|\(path)" as NSString)
  }

  static func load(_ path: String, maxPixel: Int) async -> NSImage? {
    if let hit = cached(path, maxPixel: maxPixel) { return hit }
    // CGImage crosses back to the main actor; NSImage is built here.
    let cg = await Task.detached(priority: .userInitiated) { () -> CGImage? in
      let url = URL(fileURLWithPath: path) as CFURL
      guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
      let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
      ]
      return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }.value
    guard let cg else { return nil }
    let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    cache.setObject(image, forKey: "\(maxPixel)|\(path)" as NSString)
    return image
  }
}

/// Fills its frame, with a neutral placeholder while decoding or if the file is gone.
struct AttachmentThumbnail: View {
  let path: String
  let maxPixel: Int
  @State private var image: NSImage?

  var body: some View {
    ZStack {
      Theme.raised
      if let image = image ?? Thumbnails.cached(path, maxPixel: maxPixel) {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
      } else {
        Image(systemName: "photo").font(.system(size: 13)).foregroundStyle(Theme.textFaint)
      }
    }
    // An aspect-filled wide screenshot would spill over its neighbours and take their clicks.
    .clipped()
    .contentShape(Rectangle())
    .task(id: path) {
      image = Thumbnails.cached(path, maxPixel: maxPixel)  // don't show the previous path's image
      image = await Thumbnails.load(path, maxPixel: maxPixel)
    }
  }
}

struct AttachmentTray: View {
  let attachments: [Attachment]
  let onOpenImage: (String) -> Void
  let onRemove: (Attachment) -> Void
  /// Files scrolled out of view past each edge, which then fades to show there are more.
  @State private var moreBefore = false
  @State private var moreAfter = false
  @State private var width: CGFloat = 0

  private static let space = "attachmentTray"

  var body: some View {
    // Stays clipped to the composer: many files would otherwise draw over the rest of the pane.
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(attachments) { a in
          TrayItem(attachment: a, onOpenImage: onOpenImage) { onRemove(a) }
            .transition(.scale(scale: 0.85).combined(with: .opacity))
        }
      }
      .padding(.top, 7).padding(.trailing, 7)  // room for the remove badge
      .padding(.leading, 1).padding(.bottom, 1)  // and for the chips' outlines
      .onGeometryChange(for: [Bool].self) { [width] proxy in
        let frame = proxy.frame(in: .named(Self.space))
        return [frame.minX < -1, width > 0 && frame.maxX > width + 1]
      } action: { more in
        if moreBefore != more[0] { moreBefore = more[0] }
        if moreAfter != more[1] { moreAfter = more[1] }
      }
    }
    .coordinateSpace(name: Self.space)
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if width != $0 { width = $0 } }
    .mask {
      HStack(spacing: 0) {
        LinearGradient(colors: [.black.opacity(moreBefore ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing)
          .frame(width: 24)
        Color.black
        LinearGradient(colors: [.black, .black.opacity(moreAfter ? 0 : 1)], startPoint: .leading, endPoint: .trailing)
          .frame(width: 24)
      }
    }
  }
}

private struct TrayItem: View {
  let attachment: Attachment
  let onOpenImage: (String) -> Void
  let onRemove: () -> Void
  @State private var hover = false
  /// A missing file (a volume not mounted yet) stays in the tray, dimmed and marked, and the
  /// composer won't send while it is (`DraftStore.probeAvailable`).
  @State private var available = true

  static let side: CGFloat = 52

  var body: some View {
    content
      .opacity(available ? 1 : 0.45)
      .overlay(alignment: .bottomLeading) {
        if !available {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.amber)
            .padding(4)
            .accessibilityLabel("Unavailable")
        }
      }
      .task(id: attachment.path) {
        // Off the main thread (a stalled network mount would freeze input), repeated only while
        // missing. No answer in time reads as missing.
        while !Task.isCancelled {
          let found = await DraftStore.probeAvailable([attachment])
          guard !Task.isCancelled else { return }
          available = found?.first ?? false
          if available { return }
          try? await Task.sleep(for: .seconds(2))
        }
      }
      .overlay(alignment: .topTrailing) {
        Button(action: onRemove) {
          Image(systemName: "xmark")
            .font(.system(size: 7.5, weight: .bold))
            .foregroundStyle(Theme.text)
            .frame(width: 16, height: 16)
            .background(Theme.panel, in: Circle())
            .overlay(Circle().stroke(Theme.borderStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .offset(x: 6, y: -6)
        .opacity(hover ? 1 : 0)
        .help("Remove \(attachment.name)")
      }
      .onHover { hover = $0 }
      .onTapGesture(count: 2, perform: open)
      .help(available
        ? attachment.name + "\nDouble-click to open"
        : attachment.name + "\nUnavailable: nothing at \(attachment.path). It is not sent while it is missing; remove it to send without it.")
      .contextMenu {
        Button("Open", action: open)
        Button("Show in Finder") {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: attachment.path)])
        }
        Divider()
        Button("Remove", action: onRemove)
      }
  }

  private func open() {
    if attachment.kind == .image { onOpenImage(attachment.path) }
    else { NSWorkspace.shared.open(URL(fileURLWithPath: attachment.path)) }
  }

  @ViewBuilder
  private var content: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.corner(8))
    if attachment.kind == .image {
      AttachmentThumbnail(path: attachment.path, maxPixel: 160)
        .frame(width: Self.side, height: Self.side)
        .clipShape(shape)
        .overlay(shape.stroke(hover ? Theme.accent.opacity(0.7) : Theme.borderStrong, lineWidth: 1))
    } else {
      HStack(spacing: 7) {
        Image(systemName: FileIcon.symbol(for: attachment.path))
          .font(.system(size: 14))
          .foregroundStyle(FileIcon.color(for: attachment.path))
        VStack(alignment: .leading, spacing: 1) {
          Text(attachment.name)
            .font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.text)
            .lineLimit(1).truncationMode(.middle)
          Text((attachment.path as NSString).pathExtension.uppercased())
            .font(Theme.mono(9)).foregroundStyle(Theme.textMuted)
        }
        .frame(maxWidth: 150, alignment: .leading)
      }
      .padding(.horizontal, 10)
      .frame(height: Self.side)
      .background(Theme.raised, in: shape)
      .overlay(shape.stroke(hover ? Theme.accent.opacity(0.7) : Theme.borderStrong, lineWidth: 1))
    }
  }
}

/// Attachments shown above a sent message in the transcript.
struct MessageAttachments: View {
  let attachments: [Attachment]
  var onOpenImage: ((String) -> Void)?

  var body: some View {
    let images = attachments.filter { $0.kind == .image }
    let files = attachments.filter { $0.kind == .file }
    VStack(alignment: .trailing, spacing: 6) {
      // Rows of three, so a handful of screenshots wraps in a narrow pane.
      ForEach(Array(stride(from: 0, to: images.count, by: 3)), id: \.self) { start in
        HStack(spacing: 6) {
          ForEach(images[start..<min(start + 3, images.count)]) { a in
            AttachmentThumbnail(path: a.path, maxPixel: 480)
              .frame(width: images.count == 1 ? 220 : 110, height: images.count == 1 ? 150 : 90)
              .clipShape(RoundedRectangle(cornerRadius: Theme.corner(10)))
              .overlay(RoundedRectangle(cornerRadius: Theme.corner(10)).stroke(Theme.borderStrong, lineWidth: 1))
              .contentShape(Rectangle())
              .onTapGesture { onOpenImage?(a.path) }
              .help(a.name + "\nClick to open")
          }
        }
      }
      ForEach(files) { a in
        HStack(spacing: 6) {
          Image(systemName: FileIcon.symbol(for: a.path))
            .font(.system(size: 11)).foregroundStyle(FileIcon.color(for: a.path))
          Text(a.name).font(Theme.ui(11.5)).foregroundStyle(Theme.textDim).lineLimit(1)
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .outlined(Theme.raised, radius: Theme.radius)
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: a.path)) }
        .help(a.path)
      }
    }
  }
}

struct AttachDropOverlay: View {
  var body: some View {
    RoundedRectangle(cornerRadius: Theme.radiusLarge)
      .fill(Theme.accent.opacity(0.08))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radiusLarge)
          .strokeBorder(Theme.accent.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
      .overlay {
        VStack(spacing: 8) {
          Image(systemName: "paperclip").font(.system(size: 26, weight: .medium))
          Text("Drop to attach").font(Theme.ui(13, .semibold))
        }
        .foregroundStyle(Theme.accent)
        .padding(.horizontal, 22).padding(.vertical, 16)
        .themedSurface(.popover, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
        .shadow(color: Theme.floatShadow(0.25), radius: 10, y: 3)
      }
      .padding(6)
      .allowsHitTesting(false)
      .transition(.opacity)
  }
}

/// Reads files and images out of SwiftUI drop providers (the pane-wide drop target).
enum AttachmentDrop {
  static let types: [UTType] = [.fileURL, .image]

  /// What every provider carries, in drop order. All load at once, so one slow item (an image still
  /// coming from a browser) doesn't hold up the rest. Staging runs off the main thread.
  @MainActor
  static func load(_ providers: [NSItemProvider]) async -> DroppedContent {
    let loads = providers.map { p in
      Task { @MainActor in await payload(p)?.resolve() ?? DroppedContent() }
    }
    var out = DroppedContent()
    for load in loads {
      let part = await load.value
      out.attachments += part.attachments
      out.folders += part.folders
    }
    return out
  }

  /// A file URL if it resolves, else the best image representation.
  @MainActor
  private static func payload(_ p: NSItemProvider) async -> AttachmentPayload? {
    if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      let url: URL? = await withCheckedContinuation { cont in
        _ = p.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
      }
      if let url, AttachmentStaging.isAttachableFile(url) || AttachmentStaging.isFolder(url) { return .files([url]) }
    }
    guard let type = imageType(of: p) else { return nil }
    let data: Data? = await withCheckedContinuation { cont in
      _ = p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in cont.resume(returning: data) }
    }
    return data.map { .image($0, typeIdentifier: type) }
  }

  /// Formats agents take as-is first.
  private static func imageType(of p: NSItemProvider) -> String? {
    let preferred: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .tiff, .image]
    for t in preferred {
      if let id = p.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: t) == true }) {
        return id
      }
    }
    return nil
  }
}

extension View {
  /// Makes the whole view a drop target that hands files, folders and images to `onAttach`.
  /// `composerTargeted` is the composer editor's own drag state (an AppKit view, it takes drags
  /// over it before SwiftUI sees them); either one shows the overlay.
  func attachmentDropZone(
    enabled: Bool = true, composerTargeted: Bool = false, onAttach: @escaping (DroppedContent) -> Void
  ) -> some View {
    modifier(AttachmentDropZone(enabled: enabled, composerTargeted: composerTargeted, onAttach: onAttach))
  }

  /// `url` is asked only when a drag starts; nil (a file outside the checkout) carries nothing.
  /// `opens` is what the editor shows, nil for a folder.
  func fileDragSource(
    name: String, symbol: String, opens: EditorFileDrag? = nil, url: @escaping () -> URL?
  ) -> some View {
    onDrag {
      EditorFileDrag.source = opens
      guard let url = url() else { return NSItemProvider() }
      let provider = NSItemProvider(object: url as NSURL)
      provider.registerDataRepresentation(forTypeIdentifier: UTType.walrusFile.identifier, visibility: .ownProcess) { done in
        done(Data(), nil)
        return nil
      }
      return provider
    } preview: {
      Label(name, systemImage: symbol)
        .font(Theme.ui(12)).foregroundStyle(Theme.text).lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
    }
  }
}

private struct AttachmentDropZone: ViewModifier {
  /// AppKit gives a drag only to the frontmost drop target under the pointer, which over a chat is
  /// this one, so a session dragged here is passed on to the workspace pane (see `PaneDropTarget`).
  @Environment(\.paneDropTarget) private var pane
  let enabled: Bool
  let composerTargeted: Bool
  let onAttach: (DroppedContent) -> Void
  @State private var targeted = false
  /// This zone's origin in the pane, to convert drop locations.
  @State private var origin: CGPoint = .zero

  private var showing: Bool { enabled && (targeted || composerTargeted) }

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGPoint.self) { [space = PaneDropTarget.space] proxy in
        proxy.frame(in: .named(space)).origin
      } action: {
        if origin != $0 { origin = $0 }
      }
      .onDrop(
        of: AttachmentDrop.types + (pane == nil ? [] : [.walrusSession]),
        delegate: Delegate(enabled: enabled, targeted: $targeted, pane: pane, origin: origin) { providers in
          Task { @MainActor in onAttach(await AttachmentDrop.load(providers)) }
        }
      )
      .overlay { if showing { AttachDropOverlay() } }
      .animation(.easeOut(duration: 0.12), value: showing)
      .task(id: targeted) {
        // SwiftUI can miss the exit of a cancelled drag; clear once the button is up.
        while targeted, !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(250))
          if NSEvent.pressedMouseButtons == 0 { targeted = false }
        }
      }
  }

  /// A delegate, so a disabled thread refuses the drag up front instead of showing a copy cursor
  /// and failing. A session drag goes to the pane whatever the thread's state.
  struct Delegate: DropDelegate {
    let enabled: Bool
    @Binding var targeted: Bool
    let pane: PaneDropTarget?
    let origin: CGPoint
    let perform: ([NSItemProvider]) -> Void

    private func session(_ info: DropInfo) -> PaneDropTarget? {
      info.hasItemsConforming(to: [.walrusSession]) ? pane : nil
    }

    private func inPane(_ info: DropInfo) -> CGPoint {
      CGPoint(x: info.location.x + origin.x, y: info.location.y + origin.y)
    }

    func validateDrop(info: DropInfo) -> Bool {
      session(info) != nil || (enabled && info.hasItemsConforming(to: AttachmentDrop.types))
    }
    func dropEntered(info: DropInfo) {
      if let pane = session(info) {
        _ = MainActor.assumeIsolated { pane.update(at: inPane(info), from: .content) }
      } else {
        targeted = true
      }
    }
    func dropExited(info: DropInfo) {
      if let pane = session(info) { MainActor.assumeIsolated { pane.exit(from: .content) } } else { targeted = false }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
      if let pane = session(info) {
        return DropProposal(operation: MainActor.assumeIsolated { pane.update(at: inPane(info), from: .content) })
      }
      return DropProposal(operation: .copy)
    }
    func performDrop(info: DropInfo) -> Bool {
      if let pane = session(info) {
        let providers = info.itemProviders(for: [.walrusSession])
        return MainActor.assumeIsolated { pane.perform(at: inPane(info), providers: providers) }
      }
      targeted = false
      perform(info.itemProviders(for: AttachmentDrop.types))
      return true
    }
  }
}
