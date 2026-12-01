import AppKit
import SwiftUI
import WalrusCore

/// Full-document markdown preview for the file viewer: the app's chat renderer (headings, lists,
/// tables, highlighted code, links) plus local/remote images, in a scrollable, selectable page.
struct MarkdownDocumentView: View {
  let text: String
  /// Absolute directory containing the document (relative links/images resolve from here).
  let directory: String
  /// Called with an absolute path when a link to a local file is clicked.
  var open: (String) -> Void

  var body: some View {
    let segments = MarkdownSegments.split(text)
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
          switch seg {
          case .markdown(let md):
            MarkdownView(text: md)
          case .image(let alt, let src):
            DocumentImage(alt: alt, src: src, directory: directory)
          }
        }
      }
      .font(.system(size: 14))
      .environment(\.chatFontSize, 14)
      .environment(\.fileLinks, FileLinkContext(baseDir: directory, open: open))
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
  @State private var image: NSImage?
  @State private var failed = false

  var body: some View {
    Group {
      if let url = URL(string: src), let scheme = url.scheme, scheme == "http" || scheme == "https" {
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
    .task(id: src) {
      guard let path = FileReference.resolve(src, cwd: directory)?.absolutePath,
        !src.contains("://")
      else { return }
      let img = await Task.detached(priority: .utility) { NSImage(contentsOfFile: path) }.value
      image = img
      failed = img == nil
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
