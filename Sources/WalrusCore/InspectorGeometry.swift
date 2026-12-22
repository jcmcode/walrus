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
  public static func clamp(_ asked: CGFloat, viewport: CGFloat, minimum: CGFloat = minimumWidth) -> CGFloat {
    max(minimum, min(asked.rounded(), viewport - minimumWorkspace))
  }

  /// The Files tab is only a list of names, and code beside it needs the room more. It keeps
  /// a width of its own.
  public static let filesWidth: CGFloat = 240
  public static let filesMinimumWidth: CGFloat = 190

  /// - Parameter stored: the user's dragged width; 0 or nonsense means the default.
  public static func width(stored: CGFloat, wide: Bool, viewport: CGFloat, files: Bool = false) -> CGFloat {
    let own = stored.isFinite && stored > 0 ? stored : files ? filesWidth : defaultWidth
    return clamp(wide ? max(own, wideWidth) : own, viewport: viewport, minimum: files ? filesMinimumWidth : minimumWidth)
  }
}
