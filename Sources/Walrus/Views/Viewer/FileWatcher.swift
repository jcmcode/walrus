import Foundation

/// Watches one file for changes (writes, atomic replaces, deletes+recreates) and calls `onChange`
/// on the main queue, debounced. It polls (every 0.15s, then every 2s) only while the file can't be
/// opened, to catch it coming back.
final class FileWatcher: @unchecked Sendable {
  private let path: String
  @MainActor private var onChange: (@MainActor @Sendable () -> Void)?
  private let queue = DispatchQueue(label: "walrus.filewatcher", qos: .utility)
  private var source: DispatchSourceFileSystemObject?
  private var pending: DispatchWorkItem?
  private var cancelled = false
  /// Nobody watched the file for a while, so a write may have gone unseen: the next successful
  /// attach tells the viewer to read it again.
  private var unwatched = false

  /// Reading and registering the event source race on different queues. A save in
  /// between can leave the right inode watched, but the wrong bytes on screen.
  private struct Version: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified, changed: [Int]

    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
      changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
  }
  private var firstVersion: Version?

  /// Use the descriptor already opened by the initial text read. A missing file
  /// has an empty stat, so a successful registration will also trigger a retry.
  func verifyInitialRead(_ info: stat) {
    let version = Version(info)
    queue.async { [weak self] in self?.compareInitialVersion(version) }
  }

  private func compareInitialVersion(_ version: Version) {
    guard !cancelled else { return }
    guard let firstVersion else { self.firstVersion = version; return }
    if firstVersion != version { fire() }
  }

  @MainActor init(path: String, onChange: @escaping @MainActor @Sendable () -> Void) {
    self.path = path
    self.onChange = onChange
    queue.async { self.attach(retries: 20) }
  }

  // Nothing else references self here (queued work retains it), so tear down directly: `cancel()`
  // would capture self in a block that outlives deinit and crash.
  deinit {
    pending?.cancel()
    source?.cancel()
  }

  @MainActor func cancel() {
    // A notification can already be waiting behind this pane's dismissal on the main queue.
    // Invalidate delivery here before scheduling descriptor cleanup.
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
      unwatched = true
      // May be mid-replace (atomic write): try again shortly, then slowly so a file that reappears
      // much later is still picked up. The retry stops with `cancel()`.
      if retries == 0 { NSLog("walrus: file watcher can't open %@; retrying every 2s", path) }
      let delay = retries > 0 ? 0.15 : 2.0
      queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.attach(retries: max(retries - 1, -1)) }
      return
    }
    let src = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: queue)
    src.setEventHandler { [weak self, weak src] in
      guard let self, let src, self.source === src else { return }
      let ev = src.data
      self.fire()
      if !ev.isDisjoint(with: [.delete, .rename, .revoke]) {
        // The inode we watch is gone (the file was replaced): re-attach to the new one.
        self.reattach(src)
      }
    }
    src.setCancelHandler { close(fd) }
    // Only now do events arrive. A file replaced since it was opened above would never send one:
    // the one watched is no longer the one at `path`.
    src.setRegistrationHandler { [weak self, weak src] in
      guard let self, let src, self.source === src else { return }
      var watched = stat(), there = stat()
      if fstat(fd, &watched) != 0 || stat(self.path, &there) != 0
        || watched.st_ino != there.st_ino || watched.st_dev != there.st_dev {
        self.reattach(src)
      } else if self.unwatched {
        self.unwatched = false
        self.fire()
      } else {
        self.compareInitialVersion(Version(there))
      }
    }
    source = src
    src.resume()
  }

  private func reattach(_ old: DispatchSourceFileSystemObject) {
    old.cancel()
    source = nil
    unwatched = true
    queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.attach(retries: 20) }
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
