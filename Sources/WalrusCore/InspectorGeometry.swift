import CoreGraphics

/// The width of the inspector (Diff / Files) beside the workspace.
public enum InspectorGeometry {
  public static let defaultWidth: CGFloat = 360
  public static let minimumWidth: CGFloat = 280
  /// What the widen button asks for.
  public static let wideWidth: CGFloat = 720
  /// Room the sessions keep beside it.
  public static let minimumWorkspace: CGFloat = 320

  /// `asked` held between the narrowest inspector and what leaves the sessions their room.
  /// A window too small for both keeps the inspector at its narrowest.
  public static func clamp(_ asked: CGFloat, viewport: CGFloat) -> CGFloat {
    max(minimumWidth, min(asked.rounded(), viewport - minimumWorkspace))
  }

  /// - Parameter stored: the user's dragged width; 0 or nonsense means the default.
  public static func width(stored: CGFloat, wide: Bool, viewport: CGFloat) -> CGFloat {
    let own = stored.isFinite && stored > 0 ? stored : defaultWidth
    return clamp(wide ? max(own, wideWidth) : own, viewport: viewport)
  }
}
