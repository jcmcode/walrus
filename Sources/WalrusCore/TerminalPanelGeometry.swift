import CoreGraphics

public enum TerminalPanelGeometry {
  public static let defaultHeight: CGFloat = 260
  /// The bar and a few lines.
  public static let minimumHeight: CGFloat = 120
  /// Reserve room for code and tabs or a composer and recent messages.
  public static let minimumContent: CGFloat = 260

  /// Prioritize minimum panel height in small windows. Fall back to default for invalid input.
  public static func height(_ asked: CGFloat, viewport: CGFloat) -> CGFloat {
    let own = asked.isFinite && asked > 0 ? asked : defaultHeight
    return max(minimumHeight, min(own.rounded(), viewport - minimumContent))
  }
}
