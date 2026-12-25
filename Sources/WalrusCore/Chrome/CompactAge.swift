import Foundation

/// Keep ages short to leave room for sidebar titles.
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
