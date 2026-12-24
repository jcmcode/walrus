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
  var error: String?
  var warnings = [UUID: String]()
  var previewOpen = false
  var busy = false
  @ObservationIgnored private var events: SkillEvents?
  @ObservationIgnored private var notices: SkillEvents?
  @ObservationIgnored private weak var model: AppModel?
  @ObservationIgnored private var complete = false
  @ObservationIgnored private var removed = Set<UUID>()
  @ObservationIgnored private var pending = false
  @ObservationIgnored private var queue = DispatchQueue(label: "walrus.project-skills", qos: .utility)

  init(directory: URL?) { store = directory.map(SkillStore.init) }

  func start(_ model: AppModel, complete: Bool) {
    guard let store else { return }
    self.model = model
    self.complete = complete
    queue.async { [weak self] in
      try? store.prepare()
      DispatchQueue.main.async { [weak self] in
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
    guard store != nil else { return }
    if busy { pending = true; return }
    perform { _ in }
  }

  func perform(_ change: @escaping @Sendable (SkillStore) throws -> Void) {
    guard let store, let model else { return }
    let worktreeRoot = model.config.worktreeRoot, removed = removed
    let projects = model.projects, threads = model.threads, complete = complete
    busy = true
    queue.async { [weak self] in
      let result = Result {
        try change(store)
        return try store.refresh(projects: projects, threads: threads, home: Paths.home, complete: complete, removed: removed, worktreeRoot: worktreeRoot)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.busy = false
        switch result {
        case .success(let rows): self.rows = rows; self.error = nil
        case .failure(let error): self.error = error.localizedDescription
        }
        if self.pending { self.pending = false; self.refresh() }
      }
    }
  }
}
