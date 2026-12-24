import CoreGraphics

/// The height of the terminal panel under the content.
public enum TerminalPanelGeometry {
  public static let defaultHeight: CGFloat = 260
  /// The bar and a few lines.
  public static let minimumHeight: CGFloat = 120
  /// What the editor and chats keep above it: tabs and some code, or a message box with the
  /// last lines over it.
  public static let minimumContent: CGFloat = 260

  /// `asked` held between the shortest panel and what leaves the content its room. A window too
  /// small for both keeps the panel at its shortest. Nonsense means the default.
  public static func height(_ asked: CGFloat, viewport: CGFloat) -> CGFloat {
    let own = asked.isFinite && asked > 0 ? asked : defaultHeight
    return max(minimumHeight, min(own.rounded(), viewport - minimumContent))
  }
}
