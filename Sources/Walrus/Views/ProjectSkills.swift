import CoreServices
import Foundation
import Observation
import WalrusCore

/// Deliver recursive edits, including atomic saves of scripts and references.
/// Watch the library alone. Updating receipts beside it must not trigger a loop.
final class SkillEvents {
  private var stream: FSEventStreamRef?
  private let change: () -> Void

  init(_ url: URL, change: @escaping () -> Void) {
    self.change = change
    var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
      retain: nil, release: nil, copyDescription: nil)
    stream = FSEventStreamCreate(nil, { _, ptr, _, _, _, _ in
      guard let ptr else { return }
      Unmanaged<SkillEvents>.fromOpaque(ptr).takeUnretainedValue().change()
    }, &context, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4,
      FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
    if let stream {
      FSEventStreamSetDispatchQueue(stream, .main)
      FSEventStreamStart(stream)
    }
  }

  deinit {
    if let stream {
      FSEventStreamStop(stream)
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
    }
  }
}

@MainActor @Observable final class ProjectSkills {
  let store: SkillStore?
  var rows = [UUID: [SkillRow]]()
  /// From the last thing the user confirmed. No scan can answer for it, so only the next
  /// change replaces it.
  private var changeError: String?
  private var scanError: String?
  var error: String? { changeError ?? scanError }
  var warnings = [UUID: String]()
  var previewOpen = false
  var busy = false
  @ObservationIgnored private var events: SkillEvents?
  @ObservationIgnored private var notices: SkillEvents?
  @ObservationIgnored private let home: String
  @ObservationIgnored private weak var model: AppModel?
  @ObservationIgnored private var complete = false
  @ObservationIgnored private var removed = Set<UUID>()
  @ObservationIgnored private var pending = false
  @ObservationIgnored private var scanning = false
  @ObservationIgnored private var changing = 0
  @ObservationIgnored private var outdated = false
  @ObservationIgnored private let work = SkillWork()

  init(directory: URL?, home: String = Paths.home) {
    store = directory.map(SkillStore.init)
    self.home = home
  }

  func start(_ model: AppModel, complete: Bool) {
    guard let store else { return }
    self.model = model
    self.complete = complete
    work.scan { [weak self] in
      try? store.prepare()
      let unfinished = store.finishChoices()
      DispatchQueue.main.async { [weak self] in
        if let unfinished { self?.changeError = unfinished }
        self?.notices = SkillEvents(store.notices) { [weak self] in
          self?.readWarnings()
          self?.refresh()
        }
        self?.readWarnings()
        self?.events = SkillEvents(store.library) { [weak self] in self?.refresh() }
        self?.refresh()
      }
    }
  }

  private func readWarnings() {
    guard let store, let model else { return }
    let ids = model.projects.map(\.id)
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var warnings = [UUID: String]()
      for id in ids { warnings[id] = store.warning(for: id) }
      DispatchQueue.main.async { [weak self, warnings] in self?.warnings = warnings }
    }
  }

  func forget(_ id: UUID) {
    removed.insert(id)
    refresh()
  }

  func refresh() {
    guard let store, let model else { return }
    if scanning || changing > 0 { pending = true; return }
    let worktreeRoot = model.config.worktreeRoot, removed = removed
    let projects = model.projects, threads = model.threads, complete = complete, home = home
    scanning = true
    outdated = false
    busy = true
    work.scan { [weak self] in
      let result = Result {
        try store.refresh(projects: projects, threads: threads, home: home, complete: complete, removed: removed, worktreeRoot: worktreeRoot)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.scanning = false
        switch result {
        // Rows read before a change would show the old choice again until the next scan.
        case .success(let rows): if !self.outdated { self.rows = rows; self.scanError = nil }
        case .failure(let error): self.scanError = error.localizedDescription
        }
        self.settle()
      }
    }
  }

  func perform(_ change: @escaping @Sendable (SkillStore) throws -> Void) {
    guard let store, model != nil else { return }
    changing += 1
    busy = true
    changeError = nil
    work.change { [weak self] in
      let result = Result { try change(store) }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.changing -= 1
        switch result {
        case .success: self.outdated = true; self.pending = true
        case .failure(let error): self.changeError = error.localizedDescription
        }
        self.settle()
      }
    }
  }

  private func settle() {
    busy = scanning || changing > 0
    if !busy && pending { pending = false; refresh() }
  }

  /// Quitting keeps what the user confirmed, but never waits for the checkouts to be scanned.
  /// A Keep or Discard still waiting for its checkout is on record, and the next launch does it.
  func finishChanges() {
    guard changing > 0 else { return }
    if !work.finishChanges(within: 3) { NSLog("walrus: quit before a skill change was saved") }
  }
}
