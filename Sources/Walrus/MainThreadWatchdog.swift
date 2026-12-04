import Darwin
import Foundation
import WalrusCore

/// Notices the main thread pinned at 100% and tries to unstick it.
///
/// The recurring cause is a SwiftUI lazy stack that never settles (see `TranscriptLayout`).
/// Each one found so far has been fixed at its source, but the failure is inside SwiftUI and
/// silent: nothing crashes, the app just burns a core for hours, even with its window on
/// another Space. So a background timer samples the main thread's CPU time, and after a
/// long solid streak (`BusyStreak`) it logs and calls `recover` on the main thread, which
/// rebuilds the transcripts' lazy history and discards the stuck layout state.
///
/// The main thread still turns its run loop while it spins (each pass is one layout
/// transaction), so the recovery block gets to run.
final class MainThreadWatchdog: @unchecked Sendable {
  static let interval: TimeInterval = 5

  private let thread: thread_act_t
  private let queue = DispatchQueue(label: "walrus.main-watchdog", qos: .utility)
  private var timer: DispatchSourceTimer?
  private var streak = BusyStreak()
  private var lastCPU: Double?
  private var lastWall: Double = 0
  private let recover: @MainActor () -> Void

  /// Call on the main thread.
  @MainActor init(recover: @escaping @MainActor () -> Void) {
    thread = pthread_mach_thread_np(pthread_self())
    self.recover = recover
  }

  deinit { timer?.cancel() }

  func start() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .seconds(1))
    timer.setEventHandler { [weak self] in self?.sample() }
    timer.resume()
    self.timer = timer
  }

  private func sample() {
    let wall = ProcessInfo.processInfo.systemUptime
    guard let cpu = Self.cpuSeconds(thread) else { return }
    defer { lastCPU = cpu; lastWall = wall }
    guard let lastCPU, wall > lastWall else { return }
    let share = (cpu - lastCPU) / (wall - lastWall)
    guard streak.record(share: share) else { return }
    NSLog("walrus: main thread busy %.0f%% for a sustained stretch; rebuilding lazy transcript layout", share * 100)
    DispatchQueue.main.async { [recover] in MainActor.assumeIsolated { recover() } }
  }

  private static func cpuSeconds(_ thread: thread_act_t) -> Double? {
    var info = thread_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return nil }
    func seconds(_ t: time_value_t) -> Double { Double(t.seconds) + Double(t.microseconds) / 1e6 }
    return seconds(info.user_time) + seconds(info.system_time)
  }
}
