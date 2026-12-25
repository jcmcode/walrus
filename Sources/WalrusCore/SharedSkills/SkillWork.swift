import Foundation

/// Runs the window's skill work off the main thread, with confirmed changes kept apart from scans,
/// which ask Git about every checkout: a removal waiting behind one would be lost if the user quit
/// meanwhile.
package final class SkillWork: @unchecked Sendable {
  private let changes = DispatchQueue(label: "walrus.skill-changes", qos: .userInitiated)
  private let scans = DispatchQueue(label: "walrus.project-skills", qos: .utility)

  package init() {}

  /// Short writes to Walrus's own library and settings, in the order confirmed.
  package func change(_ body: @escaping @Sendable () -> Void) { changes.async(execute: body) }
  package func scan(_ body: @escaping @Sendable () -> Void) { scans.async(execute: body) }

  /// For quitting: lets confirmed changes land without waiting for a scan. The next launch brings
  /// the checkouts in line. False if time ran out.
  @discardableResult package func finishChanges(within seconds: TimeInterval) -> Bool {
    let done = DispatchSemaphore(value: 0)
    changes.async { done.signal() }
    return done.wait(timeout: .now() + seconds) == .success
  }
}
