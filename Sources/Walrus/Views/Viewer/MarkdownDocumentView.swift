import AppKit
import SwiftUI
import WalrusCore

/// The chat's markdown renderer plus images, in a scrollable, selectable page.
struct MarkdownDocumentView: View {
  let text: String
  /// Relative links and images resolve from here.
  let directory: String
  /// See `FileLinkContext.acceptsLine`.
  var acceptsLine: Bool = false
  /// For a Markdown file, whose wrapped lines join. See `MarkdownView.joinsLines`.
  var joinsLines = false
  /// A stable owner avoids re-rendering every block when the opener is unchanged.
  let linkOwner: String
  /// Bumped when the document reloads from disk so local images reload too.
  var refreshToken: Int = 0
  /// Called with an absolute path when a link to a local file is clicked.
  var open: (String) -> Void

  var body: some View {
    let segments = MarkdownSegments.split(text)
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(segments.indices, id: \.self) { index in
          switch segments[index] {
          case .markdown(let md):
            MarkdownView(text: md, selectableProse: true, joinsLines: joinsLines)
          case .image(let alt, let src):
            DocumentImage(alt: alt, src: src, directory: directory, refreshToken: refreshToken)
          }
        }
      }
      .font(.system(size: 14))
      .environment(\.chatFontSize, 14)
      .environment(\.fileLinks, FileLinkContext(baseDir: directory, owner: linkOwner, acceptsLine: acceptsLine, open: open))
      .textSelection(.enabled)
      .padding(.horizontal, 22).padding(.vertical, 18)
      .frame(maxWidth: 860, alignment: .leading)
      .frame(maxWidth: .infinity, alignment: .center)
    }
    .background(Theme.bg)
  }
}

private struct DocumentImage: View {
  let alt: String
  let src: String
  let directory: String
  let refreshToken: Int
  @State private var image: NSImage?
  @State private var diskTick = 0
  @State private var watcher: FileWatcher?
  @State private var watchedPath: String?

  private struct LoadKey: Equatable {
    let src: String
    let directory: String
    let refreshToken: Int
    let diskTick: Int
  }

  private struct WatchKey: Equatable {
    let src: String
    let directory: String
  }

  var body: some View {
    Group {
      if let url = URL(string: src), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
        AsyncImage(url: url) { phase in
          if let img = phase.image {
            img.resizable().scaledToFit()
          } else if phase.error != nil {
            placeholder
          } else {
            ProgressView().controlSize(.small)
          }
        }
      } else if let image {
        Image(nsImage: image).resizable().scaledToFit()
      } else {
        placeholder
      }
    }
    .frame(maxWidth: image?.size.width ?? .infinity, alignment: .leading)
    .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
    .task(id: LoadKey(src: src, directory: directory, refreshToken: refreshToken, diskTick: diskTick)) {
      guard let path = FilePreview.localImagePath(src, cwd: directory) else {
        // Not a local file any more (the source was edited): don't keep the last one's picture.
        if image != nil { image = nil }
        return
      }
      let url = URL(fileURLWithPath: path)
      let loaded = await Task.detached(priority: .utility) { () -> NSImage? in
        let isSVG = FileViewer.isSVG(path)
        let limit = isSVG ? ScratchFile.maxDocumentBytes : 64 * 1024 * 1024
        guard let data = FilePreview.readRegularData(url, limit: limit) else { return nil }
        if !isSVG, FileViewer.of(path) == .image,
          let (cgImage, pointSize) = FilePreview.decodeImageThumbnail(from: data)
        {
          return NSImage(cgImage: cgImage, size: pointSize)
        }
        return NSImage(data: data)
      }.value
      guard !Task.isCancelled else { return }
      image = loaded
      guard !Snapshots.isIsolatedRun else { return }
      if loaded != nil {
        if watchedPath != path {
          watcher?.cancel()
          watchedPath = path
          watcher = FileWatcher(path: path) { diskTick += 1 }
        }
      } else if watcher != nil {
        watcher?.cancel()
        watcher = nil
        watchedPath = nil
      }
    }
    .onChange(of: WatchKey(src: src, directory: directory), initial: true) { _, _ in
      watcher?.cancel()
      watcher = nil
      watchedPath = nil
    }
    .onDisappear {
      watcher?.cancel()
      watcher = nil
      watchedPath = nil
    }
  }

  private var placeholder: some View {
    HStack(spacing: 6) {
      Image(systemName: "photo").foregroundStyle(Theme.textMuted)
      Text(alt.isEmpty ? src : alt).font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
    }
    .padding(10)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
  }
}
