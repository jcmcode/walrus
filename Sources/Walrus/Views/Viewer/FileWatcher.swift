import Foundation

/// Watches one file for changes (writes, atomic replaces, deletes+recreates) and calls
/// `onChange` on the main queue, debounced. Lightweight DispatchSource; it only polls (every 0.15s,
/// then every 2s) while the file can't be opened, to catch it coming back.
final class FileWatcher: @unchecked Sendable {
  private let path: String
  @MainActor private var onChange: (@MainActor @Sendable () -> Void)?
  private let queue = DispatchQueue(label: "walrus.filewatcher", qos: .utility)
  private var source: DispatchSourceFileSystemObject?
  private var pending: DispatchWorkItem?
  private var cancelled = false
  /// Set when an open failed, so the next successful attach tells the viewer to reload.
  private var failedOpen = false

  @MainActor init(path: String, onChange: @escaping @MainActor @Sendable () -> Void) {
    self.path = path
    self.onChange = onChange
    queue.async { self.attach(retries: 20) }
  }

  // Nothing else references self here (queued work retains it), so tear down directly:
  // `cancel()` would capture self in a block that outlives deinit and crash.
  deinit {
    pending?.cancel()
    source?.cancel()
  }

  @MainActor func cancel() {
    // A notification can already be waiting behind this pane's dismissal on the
    // main queue. Invalidate delivery here before scheduling descriptor cleanup.
    onChange = nil
    queue.async {
      self.cancelled = true
      self.pending?.cancel()
      self.source?.cancel()
      self.source = nil
    }
  }

  private func attach(retries: Int) {
    guard !cancelled else { return }
    let fd = open(path, O_EVTONLY)
    guard fd >= 0 else {
      failedOpen = true
      // File may be mid-replace (atomic write); try again shortly, then slowly so a file that
      // reappears much later is still picked up. The retry stops with `cancel()`.
      if retries == 0 { NSLog("walrus: file watcher can't open %@; retrying every 2s", path) }
      let delay = retries > 0 ? 0.15 : 2.0
      queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.attach(retries: max(retries - 1, -1)) }
      return
    }
    let src = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: queue)
    src.setEventHandler { [weak self, weak src] in
      guard let self, let src else { return }
      let ev = src.data
      self.fire()
      if !ev.isDisjoint(with: [.delete, .rename, .revoke]) {
        // The inode we watch is gone (editor/agent replaced the file): re-attach to the new one.
        src.cancel()
        self.source = nil
        self.queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.attach(retries: 20) }
      }
    }
    src.setCancelHandler { close(fd) }
    source = src
    src.resume()
    // The file came back after we missed it: viewers still show the missing/stale state.
    if failedOpen { failedOpen = false; fire() }
  }

  private func fire() {
    pending?.cancel()
    let item = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated { self?.onChange?() }
    }
    pending = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
  }
}
