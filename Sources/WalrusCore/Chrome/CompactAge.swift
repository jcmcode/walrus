import Foundation

/// How long ago something happened, as short as a list row needs: "now", "7m", "2h", "3d",
/// "5w", "2y". A sidebar title shares its line with this, so every character counts.
public enum CompactAge {
  public static func text(since date: Date, now: Date = Date()) -> String {
    let minutes = Int(max(0, now.timeIntervalSince(date))) / 60
    switch minutes {
    case 0: return "now"
    case ..<60: return "\(minutes)m"
    case ..<(24 * 60): return "\(minutes / 60)h"
    case ..<(14 * 24 * 60): return "\(minutes / (24 * 60))d"
    case ..<(365 * 24 * 60): return "\(minutes / (7 * 24 * 60))w"
    default: return "\(minutes / (365 * 24 * 60))y"
    }
  }
}
