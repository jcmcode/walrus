import Foundation

/// Files the editor shows and never edits. Everything else it opens as text.
package enum FileViewer: Equatable, Sendable {
  case image
  case pdf

  /// Pictures macOS can draw that agents don't take as attachments (`PromptBuilder.isImage`).
  private static let otherImages: Set<String> = ["icns", "ico", "avif"]

  /// Extensions of everything a viewer shows, for finding such names in prose.
  static var extensions: [String] { (PromptBuilder.imageExtensions.union(otherImages).union(["pdf"])).sorted() }

  package static func of(_ path: String) -> FileViewer? {
    let ext = (path as NSString).pathExtension.lowercased()
    if ext == "pdf" { return .pdf }
    return PromptBuilder.imageExtensions.contains(ext) || otherImages.contains(ext) ? .image : nil
  }

  /// A picture that is also source: shown drawn, and edited as text.
  package static func isSVG(_ path: String) -> Bool {
    (path as NSString).pathExtension.lowercased() == "svg"
  }
}
