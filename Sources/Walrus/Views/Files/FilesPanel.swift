import AppKit
import SwiftUI
import WalrusCore

/// File tree + syntax-highlighted code viewer / quick editor for a thread's working directory.
struct FilesPanel: View {
  let cwd: String
  var threadID: UUID? = nil
  private let isStaticPreview: Bool

  @Environment(AppModel.self) private var model
  @State private var files: [String]
  @State private var tree: [FileTreeNode]
  @State private var loading: Bool
  @State private var query = ""
  @State private var searchResults = FileSearch.Results()
  @State private var searchMode: FileSearchMode
  @State private var contentResults: ContentSearch.Results
  /// The line the last open asked for (a chat link, a tool card, a content match). It stays
  /// marked until another open; picking a file in the tree clears it.
  @State private var jump: LineJump?
  @State private var expandedDirs: Set<String>
  @State private var selectedPath: String?
  @State private var buffer: FileTextBuffer
  @State private var image: CGImage?
  @State private var isEditing = false
  @State private var loadError: String?
  @State private var saveError: String?
  @State private var fileBytes: Int = 0
  @State private var saveToast = false
  @State private var showTree = true
  @State private var viewMode: ViewerMode = .preview
  @State private var watcher: FileWatcher?
  @State private var readTask: Task<Void, Never>?
  @State private var openingFile = false

  enum ViewerMode: String, CaseIterable {
    case preview = "Preview"
    case source = "Source"
  }
  /// Pending navigation/exit action waiting on unsaved-changes confirmation.
  @State private var pendingUnsavedAction: UnsavedAction?

  private enum UnsavedAction {
    case finishEditing
    case switchFile(String)
  }

  private var isDirty: Bool { buffer.isDirty }
  private var content: String { buffer.text }
  private var contentBinding: Binding<String> {
    Binding(get: { buffer.text }, set: { buffer.edit($0, csv: selectedPath.map(CSVTable.isCSV) == true) })
  }

  init(
    cwd: String, threadID: UUID? = nil,
    previewFiles: [String]? = nil, previewSelected: String? = nil, previewContent: String? = nil,
    previewSource: Bool = false, previewLine: Int? = nil,
    previewQuery: String? = nil, previewHits: FileContentSearch.Results? = nil,
    searchMode: FileSearchMode? = nil
  ) {
    self.cwd = cwd
    self.threadID = threadID
    self.isStaticPreview = previewFiles != nil
    let initialFiles = previewFiles ?? []
    _files = State(initialValue: initialFiles)
    _tree = State(initialValue: FileTreeNode.build(from: initialFiles))
    _loading = State(initialValue: previewFiles == nil)
    _selectedPath = State(initialValue: previewSelected)
    _viewMode = State(initialValue: previewSource ? .source : .preview)
    _buffer = State(initialValue: FileTextBuffer(previewContent ?? ""))
    _expandedDirs = State(initialValue: Set(previewSelected.map(FileTree.ancestors) ?? []))
    _jump = State(initialValue: previewLine.flatMap { line in previewSelected.map { LineJump(path: $0, line: line) } })
    _query = State(initialValue: previewQuery ?? "")
    _searchMode = State(initialValue: searchMode ?? (previewHits == nil ? .names : .contents))
    _contentResults = State(initialValue: ContentSearch.Results(
      request: previewQuery.flatMap { ContentSearch(cwd: cwd, query: $0) }, results: previewHits ?? .init()))
  }

  private var fileSearch: FileSearch? {
    guard searchMode == .names else { return nil }
    return FileSearch(cwd: cwd, paths: files, query: query.trimmingCharacters(in: .whitespaces), limit: 80)
  }

  private var contentSearch: ContentSearch? {
    searchMode == .contents ? ContentSearch(cwd: cwd, query: query) : nil
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Hairline()
      if loading && files.isEmpty && selectedPath == nil {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if files.isEmpty && selectedPath == nil {
        if let failure = model.fileIndexErrors[cwd] {
          emptyPlaceholder(failure, symbol: "exclamationmark.triangle")
        } else {
          emptyPlaceholder("No files found", symbol: "folder")
        }
      } else {
        if showTree && !files.isEmpty {
          treeSection
            .frame(maxHeight: selectedPath == nil ? .infinity : 210)
          if selectedPath != nil { Hairline() }
        }
        if let path = selectedPath {
          fileViewer(path: path)
        } else {
          emptyPlaceholder("Select a file to preview or edit", symbol: "doc.text.magnifyingglass")
        }
      }
    }
    .background(Theme.sidebar)
    .fileSearch(fileSearch, results: $searchResults)
    .contentSearch(contentSearch, results: $contentResults, live: !isStaticPreview)
    .task(id: cwd) {
      guard !isStaticPreview else { return }
      if watcher == nil, let path = selectedPath, let full = previewURL(path) {
        startWatching(path, full)
        reloadFromDisk(path, full)
      }
      applyPendingOpen()
      await reloadFiles()
    }
    .onChange(of: model.openFileRequest) { _, _ in
      applyPendingOpen()
    }
    .onDisappear {
      readTask?.cancel()
      watcher?.cancel()
      watcher = nil
    }
    .confirmationDialog(
      "Unsaved changes in \((selectedPath ?? "file") as NSString).lastPathComponent",
      isPresented: Binding(
        get: { pendingUnsavedAction != nil },
        set: { if !$0 { pendingUnsavedAction = nil } }
      ),
      titleVisibility: .visible
    ) {
      Button("Save & Continue") {
        if let path = selectedPath, saveFile(path) {
          performPendingUnsavedAction()
        } else {
          pendingUnsavedAction = nil
        }
      }
      Button("Discard Changes", role: .destructive) {
        buffer.load(buffer.savedText, csv: selectedPath.map(CSVTable.isCSV) == true)
        performPendingUnsavedAction()
      }
      Button("Cancel", role: .cancel) { pendingUnsavedAction = nil }
    } message: {
      Text("Your edits haven't been written to disk yet.")
    }
  }

  // MARK: - Header

  private var headerBar: some View {
    HStack(spacing: 6) {
      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 10.5))
          .foregroundStyle(Theme.textMuted)
        TextField(searchMode == .contents ? "Search in files…" : "Filter files…", text: $query)
          .textFieldStyle(.plain)
          .font(Theme.ui(12))
          .foregroundStyle(Theme.text)
        if !query.isEmpty {
          Button { query = "" } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(Theme.textMuted)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 7).padding(.vertical, 4)
      .outlined(Theme.raised, radius: Theme.radius)

      Picker("Search", selection: $searchMode) {
        ForEach(FileSearchMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.small)
      .fixedSize()
      .help("Search file names, or the text inside files")

      if selectedPath != nil {
        iconButton(
          showTree ? "rectangle.topthird.inset.filled" : "sidebar.squares.leading", size: 11.5,
          tint: showTree ? Theme.accent : Theme.textMuted, help: showTree ? "Maximize editor" : "Show file tree"
        ) {
          withAnimation(.easeOut(duration: 0.14)) { showTree.toggle() }
        }
      }

      iconButton("arrow.clockwise", help: "Refresh file list") { Task { await reloadFiles(force: true) } }
        .disabled(loading)
    }
    .padding(.horizontal, 10).padding(.vertical, 7)
  }

  // MARK: - Tree / Search List

  private var treeSection: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 1) {
        if let request = contentSearch {
          ContentHitList(
            results: contentResults.results(for: request),
            isSelected: { selectedPath == $0.path && jump?.path == $0.path && jump?.line == $0.line },
            onSelect: { show($0.path, line: $0.line) }
          )
        } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
          let request = fileSearch
          let matches = searchResults.matches(for: request)
          if matches.isEmpty {
            Text(request == searchResults.request ? "No matching files" : "Searching…")
              .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
              .padding(.horizontal, 12).padding(.vertical, 14)
          } else {
            ForEach(matches, id: \.path) { match in
              flatFileRow(match.path)
            }
          }
        } else {
          ForEach(tree) { node in
            treeRows(node, depth: 0)
          }
        }
      }
      .padding(.vertical, 4)
    }
  }

  private func treeRows(_ node: FileTreeNode, depth: Int) -> AnyView {
    AnyView(
      Group {
        if node.isDir {
          let open = expandedDirs.contains(node.path)
          Button {
            withAnimation(.easeOut(duration: 0.1)) {
              if open { expandedDirs.remove(node.path) } else { expandedDirs.insert(node.path) }
            }
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: 10)
              Image(systemName: open ? "folder.fill" : "folder")
                .font(.system(size: 11))
                .foregroundStyle(Theme.blue.opacity(0.85))
              Text(node.name)
                .font(Theme.ui(12))
                .foregroundStyle(Theme.textDim)
                .lineLimit(1)
              Spacer(minLength: 4)
              Text("\(node.fileCount)")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.textFaint)
            }
            .padding(.leading, CGFloat(depth) * 14 + 8)
            .padding(.trailing, 10)
            .frame(height: 22)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)

          if open {
            ForEach(node.children) { child in
              treeRows(child, depth: depth + 1)
            }
          }
        } else {
          FileTreeLeafRow(
            name: node.name, path: node.path, depth: depth,
            selected: selectedPath == node.path,
            onSelect: { requestSelectFile(node.path) },
            onMention: threadID != nil ? { mention(node.path) } : nil,
            onReveal: { reveal(node.path) },
            onOpenExternal: { openExternal(node.path) }
          )
        }
      }
    )
  }

  private func flatFileRow(_ path: String) -> some View {
    let name = (path as NSString).lastPathComponent
    let dir = (path as NSString).deletingLastPathComponent
    return HStack(spacing: 6) {
      Image(systemName: FileIcon.symbol(for: path))
        .font(.system(size: 11))
        .foregroundStyle(FileIcon.color(for: path))
        .frame(width: 14)
      Text(name).font(Theme.ui(12)).foregroundStyle(Theme.text).lineLimit(1)
      if !dir.isEmpty {
        Text(dir).font(Theme.mono(10.5)).foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.head)
      }
      Spacer(minLength: 4)
      if threadID != nil {
        Button { mention(path) } label: {
          Text("@").font(Theme.mono(11, .semibold)).foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
        .help("Mention @\(path) in chat")
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 24)
    .background(selectedPath == path ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .onTapGesture { requestSelectFile(path) }
  }

  // MARK: - Code Viewer / Editor

  private func fileViewer(path: String) -> some View {
    let lang = SyntaxHighlight.language(forPath: path)
    let csv = CSVTable.isCSV(path)
    return VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: FileIcon.symbol(for: path))
          .font(.system(size: 11))
          .foregroundStyle(FileIcon.color(for: path))
        Text(path)
          .font(Theme.mono(11))
          .foregroundStyle(Theme.text)
          .lineLimit(1).truncationMode(.head)
        if isDirty {
          Circle().fill(Theme.amber).frame(width: 6, height: 6)
            .help("Unsaved changes")
        }
        Spacer(minLength: 4)
        if csv || FileReference.isMarkdown(path), loadError == nil, !isEditing {
          Picker("", selection: $viewMode) {
            ForEach(ViewerMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .controlSize(.small)
          .frame(width: 128)
        }
        if saveToast {
          Text("Saved").font(Theme.mono(10.5)).foregroundStyle(Theme.green)
        }
        if threadID != nil {
          Button { mention(path) } label: {
            HStack(spacing: 3) {
              Text("@").font(Theme.mono(11, .bold))
              Text("Mention").font(Theme.ui(11, .medium))
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.radius))
          }
          .buttonStyle(.plain)
          .help("Insert @\(path) into message composer")
        }
        if loadError == nil, !openingFile, !PromptBuilder.isImage(path: path) {
          if isEditing {
            Button("Save") { _ = saveFile(path) }
              .font(Theme.ui(11, .medium))
              .foregroundStyle(isDirty ? Theme.onAccent : Theme.textMuted)
              .padding(.horizontal, 7).padding(.vertical, 2.5)
              .background(isDirty ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
              .buttonStyle(.plain)
              .disabled(!isDirty || worktreeLocked)
              // The markdown panel's ⌘S wins while the user is working in it.
              .keyboardShortcut(model.markdownPanelFocused ? nil : KeyboardShortcut("s", modifiers: .command))
            Button("Done") {
              if isDirty {
                pendingUnsavedAction = .finishEditing
              } else {
                isEditing = false
              }
            }
            .font(Theme.ui(11))
            .foregroundStyle(Theme.textDim)
            .buttonStyle(.plain)
          } else {
            iconButton("pencil", tint: Theme.textDim, help: csv ? "Edit CSV in document panel" : "Edit file") {
              if csv {
                guard safeFileURL(path) != nil else { return showLoadError("Path escapes working directory") }
                // An agent may be rewriting this CSV. The document editor checks disk conflicts on Save.
                let url = URL(fileURLWithPath: cwd).appendingPathComponent(path)
                model.openPanelDocument(url.path, line: jump?.path == path ? jump?.line : nil, from: threadID)
                model.markdownDock?.selected?.mode = .edit
                model.showDiff = false
              } else {
                saveError = nil
                viewMode = .source
                isEditing = true
              }
            }
          }
        }
        iconButton("arrow.up.forward.square", help: "Open in editor") {
          openExternal(path, line: jump?.path == path ? jump?.line : nil)
        }
        iconButton("folder", help: "Reveal in Finder") { reveal(path) }
        if !isStaticPreview {
          let wide = model.inspectorWide
          iconButton(
            wide ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            tint: wide ? Theme.accent : Theme.textMuted, help: wide ? "Narrow viewer" : "Widen viewer"
          ) {
            withAnimation(.easeOut(duration: 0.18)) { model.inspectorWide.toggle() }
          }
        }
      }
      .padding(.horizontal, 10).padding(.vertical, 6)
      .background(Theme.panel)

      if let err = saveError {
        Hairline()
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.red)
          Text(err)
            .font(Theme.ui(11))
            .foregroundStyle(Theme.red)
            .lineLimit(2)
          Spacer()
          Button { saveError = nil } label: {
            Image(systemName: "xmark")
              .font(.system(size: 9.5))
              .foregroundStyle(Theme.textMuted)
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Theme.red.opacity(0.08))
      }

      Hairline()

      if openingFile {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let err = loadError {
        VStack(spacing: 8) {
          Image(systemName: "doc.zipper").font(.system(size: 22)).foregroundStyle(Theme.textMuted)
          Text(err).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
          if fileBytes > 0 {
            Text(ByteCountFormatter.string(fromByteCount: Int64(fileBytes), countStyle: .file))
              .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
          }
          if previewURL(path) != nil {
            Button("Open Externally") { openExternal(path) }
              .font(Theme.ui(11.5))
              .padding(.horizontal, 10).padding(.vertical, 4)
              .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
              .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border))
              .buttonStyle(.plain)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
      } else if let image {
        FileImageView(image: image, name: (path as NSString).lastPathComponent)
          .id(path)
      } else if isEditing {
        TextEditor(text: contentBinding)
          .font(Theme.mono(11.5))
          .scrollContentBackground(.hidden)
          .foregroundStyle(Theme.text)
          .padding(8)
          .background(Theme.bg)
      } else if csv, viewMode == .preview {
        CSVDocumentPreview(
          text: content, revision: buffer.revision, path: URL(fileURLWithPath: cwd).appendingPathComponent(path).path,
          project: threadID.flatMap(model.threadInfo(for:)).flatMap(model.project(for:)), threadID: threadID)
      } else if FileReference.isMarkdown(path), viewMode == .preview {
        MarkdownDocumentView(
          text: content,
          directory: safeFileURL(path)?.deletingLastPathComponent().path ?? cwd,
          // `openFile` takes `path:line`, so a `notes.md:120` link keeps its line.
          acceptsLine: true,
          // `open` depends only on the thread, so the link context stays equal across passes.
          linkOwner: threadID.map { "files-panel-\($0.uuidString)" },
          open: { abs in
            if let tid = threadID { model.openFile(abs, in: tid) }
          }
        )
      } else {
        CodePreviewView(code: content, revision: buffer.revision, language: lang, jump: jump?.path == path ? jump : nil)
      }
    }
  }

  private func iconButton(
    _ symbol: String, size: CGFloat = 11, tint: Color = Theme.textMuted, help: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: size)).foregroundStyle(tint)
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private func emptyPlaceholder(_ text: String, symbol: String) -> some View {
    VStack(spacing: 8) {
      Image(systemName: symbol).font(.system(size: 22, weight: .light)).foregroundStyle(Theme.textFaint)
      Text(text).font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        .multilineTextAlignment(.center).padding(.horizontal, 16)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.bg)
  }

  // MARK: - Path Safety

  /// Resolve `rawPath` (relative to `cwd`, or absolute within `cwd`) and guarantee
  /// it stays strictly inside `cwd` after normalizing `..` and symlinks.
  private func resolvedFile(_ rawPath: String) -> (url: URL, relativePath: String)? {
    let base = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath()
    let candidate = (rawPath.hasPrefix("/") ? URL(fileURLWithPath: rawPath) : base.appendingPathComponent(rawPath))
      .standardizedFileURL.resolvingSymlinksInPath()
    guard let path = FileReference.relativePath(of: candidate, inside: base) else { return nil }
    return (candidate, path)
  }

  private func safeFileURL(_ rawPath: String) -> URL? { resolvedFile(rawPath)?.url }

  /// Tree selections stay inside the checkout. Only a reference to an absolute image
  /// outside it can take the read-only preview path. Saving always uses `safeFileURL`.
  private func referencedImageURL(_ path: String) -> URL? {
    guard path.hasPrefix("/"), PromptBuilder.isImage(path: path) else { return nil }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let base = URL(fileURLWithPath: cwd).standardizedFileURL
    guard FileReference.relativePath(of: url, inside: base) == nil else { return nil }
    return url
  }

  private func previewURL(_ path: String) -> URL? { safeFileURL(path) ?? referencedImageURL(path) }

  // MARK: - Actions

  private func reloadFiles(force: Bool = false) async {
    loading = true
    let dir = cwd
    let list = await model.loadFileIndex(for: dir, force: force)
    guard !Task.isCancelled else { return }
    let builtTree = await Task.detached(priority: .userInitiated) { FileTreeNode.build(from: list) }.value
    guard !Task.isCancelled else { return }
    files = list
    tree = builtTree
    loading = false
    if expandedDirs.isEmpty {
      let topDirs = Set(builtTree.filter(\.isDir).map(\.path))
      if topDirs.count <= 6 { expandedDirs = topDirs }
    }
  }

  private func applyPendingOpen() {
    guard let req = model.openFileRequest, req.cwd == cwd else { return }
    model.openFileRequest = nil
    guard let rel = resolvedFile(req.path)?.relativePath else {
      // An outside image (or a refused path) obeys the same unsaved-edit prompt as a tree click.
      jump = nil
      requestSelectFile(req.path, force: true)
      return
    }
    show(rel, line: req.line)
    // A file the agent just created may not be in the index yet.
    if !isStaticPreview, !loading, !files.contains(rel) {
      Task { await reloadFiles() }
    }
  }

  /// Show `rel`, at `line` when one is known. Also the path a content match takes, so a
  /// match and a chat link behave the same.
  private func show(_ rel: String, line: Int?) {
    var rel = rel, line = line
    // Some callers hand over a tool location as it came (`Foo.swift:120`).
    if line == nil, let full = safeFileURL(rel), !FileManager.default.fileExists(atPath: full.path),
      let target = FileReference.resolve(rel, cwd: cwd), let n = target.line,
      let stripped = resolvedFile(target.absolutePath)?.relativePath
    {
      rel = stripped
      line = n
    }
    jump = line.map { LineJump(path: rel, line: max(1, $0)) }
    expandedDirs.formUnion(FileTree.ancestors(rel))
    requestSelectFile(rel, force: true)
    // Already open with unsaved edits: nothing reloads, but a markdown preview still has
    // to give way to the source the line is in.
    if jump != nil, selectedPath == rel, !isEditing { viewMode = .source }
  }

  private func requestSelectFile(_ relPath: String, force: Bool = false) {
    // Picked by hand in the tree: the line an earlier open marked no longer applies.
    if !force { jump = nil }
    if selectedPath == relPath {
      if force, !isDirty { selectFile(relPath) }  // re-open: refresh from disk
      return
    }
    if isDirty {
      pendingUnsavedAction = .switchFile(relPath)
      return
    }
    selectFile(relPath)
  }

  private func performPendingUnsavedAction() {
    guard let action = pendingUnsavedAction else { return }
    pendingUnsavedAction = nil
    switch action {
    case .finishEditing:
      isEditing = false
    case .switchFile(let nextPath):
      selectFile(nextPath)
    }
  }

  private func selectFile(_ relPath: String) {
    readTask?.cancel()
    watcher?.cancel()
    openingFile = false
    selectedPath = relPath
    image = nil
    isEditing = false
    loadError = nil
    saveError = nil
    fileBytes = 0
    guard let full = previewURL(relPath) else {
      showLoadError("Path escapes working directory")
      return
    }
    // A requested line only exists in the source.
    let hasPreview = FileReference.isMarkdown(relPath) || CSVTable.isCSV(relPath)
    viewMode = hasPreview && jump?.path != relPath ? .preview : .source
    openingFile = true
    startWatching(relPath, full)
    reloadFromDisk(relPath, full)
  }

  private func showLoadError(_ message: String) {
    loadError = message
    image = nil
    buffer.load("", csv: false)
  }

  // MARK: - Live reload

  private func startWatching(_ relPath: String, _ full: URL) {
    guard !isStaticPreview else { return }
    watcher = FileWatcher(path: full.path) { reloadFromDisk(relPath, full) }
  }

  /// The file changed on disk (an agent wrote it): refresh unless the user has unsaved edits.
  private func reloadFromDisk(_ relPath: String, _ full: URL) {
    guard selectedPath == relPath, !isDirty else { return }
    readTask?.cancel()
    readTask = Task {
      let result = await Self.readPreview(full, displayPath: relPath)
      guard !Task.isCancelled, selectedPath == relPath, !isDirty else { return }
      openingFile = false
      fileBytes = result.bytes
      loadError = nil
      switch result.content {
      case .unavailable(let error):
        showLoadError(error)
      case .image(let decoded):
        image = decoded
        buffer.load("", csv: false)
      case .text(let text):
        image = nil
        buffer.load(text, csv: CSVTable.isCSV(relPath))
      }
    }
  }

  @concurrent private static func readPreview(_ url: URL, displayPath: String) async -> (content: FilePreview, bytes: Int) {
    FilePreview.read(url, displayPath: displayPath)
  }

  /// The thread's checkout is missing, or being removed or recreated.
  private var worktreeLocked: Bool { threadID.map(model.worktreeUnavailable) ?? false }

  @discardableResult
  private func saveFile(_ relPath: String) -> Bool {
    // A checkout that is missing or on its way out takes no writes: a file saved into it
    // would be left behind where the worktree has to come back.
    guard !worktreeLocked else {
      saveError = "This thread’s worktree is not available (removed, or being removed or recreated). Recreate it to save."
      return false
    }
    guard let full = safeFileURL(relPath) else {
      saveError = "Cannot save outside working directory"
      return false
    }
    do {
      try content.write(to: full, atomically: true, encoding: .utf8)
      buffer.saved(content, csv: CSVTable.isCSV(relPath))
      saveError = nil
      saveToast = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { saveToast = false }
      return true
    } catch {
      saveError = "Save failed: \(error.localizedDescription)"
      return false
    }
  }

  private func mention(_ relPath: String) {
    if let tid = threadID {
      model.insertIntoComposer("@\(relPath) ", thread: tid)
    }
  }

  private func openExternal(_ relPath: String, line: Int? = nil) {
    guard let u = previewURL(relPath), FileManager.default.fileExists(atPath: u.path) else { return }
    model.openInExternalEditor(u, line: line)
  }

  private func reveal(_ relPath: String) {
    guard let u = previewURL(relPath), FileManager.default.fileExists(atPath: u.path) else { return }
    NSWorkspace.shared.activateFileViewerSelecting([u])
  }
}

// MARK: - Code preview with lazy, drift-free line numbers

private struct CodePreviewView: View {
  let code: String
  let revision: Int
  let language: String
  /// Line to scroll to and mark. Nil shows the file from the top, unmarked.
  var jump: LineJump? = nil
  /// A jump waits for the lines of the revision it is for.
  @State private var split: (revision: Int, lines: [Substring])?
  /// The last jump scrolled to. A reload of the file (an agent edit) must not scroll again.
  @State private var scrolled: UUID?

  private struct Key: Equatable {
    let revision: Int
    let jump: UUID?
  }

  var body: some View {
    let rawLines = split?.lines ?? []
    let gutterW = max(32, CGFloat(String(max(rawLines.count, 1)).count) * 8 + 14)
    let marked = jump.map { min($0.line, rawLines.count) - 1 }
    GeometryReader { geo in
      ScrollViewReader { proxy in
        ScrollView([.vertical, .horizontal]) {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rawLines.indices, id: \.self) { i in
              let line = rawLines[i]
              HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text("\(i + 1)")
                  .font(Theme.mono(11))
                  .foregroundStyle(i == marked ? Theme.accent : Theme.textFaint)
                  .padding(.trailing, 8)
                  .frame(width: gutterW, alignment: .trailing)
                  .background(Theme.sidebar.opacity(0.55))

                Hairline(vertical: true)

                Text(sourceLine(line))
                  .id(language == "csv" ? split?.revision : nil)
                  .font(Theme.mono(11.5))
                  .padding(.horizontal, 12)
                  .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
              }
              .padding(.vertical, 1.5)
              .background(i == marked ? Theme.accent.opacity(0.16) : .clear)
            }
          }
          .padding(.vertical, 6)
          .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
          .textSelection(.enabled)
        }
        .task(id: Key(revision: revision, jump: jump?.id)) {
          if split?.revision != revision {
            let lines = await Self.splitLines(code)
            if Task.isCancelled { return }
            split = (revision, lines)
          }
          guard let jump, jump.id != scrolled, let lines = split?.lines, !lines.isEmpty else { return }
          let row = min(jump.line, lines.count) - 1
          // The rows of a just-split file exist only after the next layout pass. The second
          // scroll corrects the first once the lazy stack has measured the rows around the target.
          for delay in [20, 120] {
            // A reload cancels this task. Until a scroll has happened the jump stays pending,
            // so the task for the reloaded text makes it instead of dropping it.
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            proxy.scrollTo(row, anchor: UnitPoint(x: 0, y: 0.4))
            scrolled = jump.id
          }
        }
      }
    }
    .background(Theme.bg)
  }

  @concurrent private static func splitLines(_ code: String) async -> [Substring] {
    code.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
  }

  private func sourceLine(_ line: Substring) -> AttributedString {
    if line.isEmpty { return AttributedString(" ") }
    // CSV source selection must preserve spelling even when two lines have the same String hash.
    if language == "csv" { return AttributedString(String(line)) }
    return SyntaxHighlight.highlight(String(line), language: language)
  }
}

// MARK: - Tree row & model

private struct FileTreeLeafRow: View {
  let name: String
  let path: String
  let depth: Int
  let selected: Bool
  let onSelect: () -> Void
  let onMention: (() -> Void)?
  let onReveal: () -> Void
  let onOpenExternal: () -> Void
  @State private var hover = false

  var body: some View {
    HStack(spacing: 5) {
      Image(systemName: FileIcon.symbol(for: path))
        .font(.system(size: 11))
        .foregroundStyle(FileIcon.color(for: path))
        .frame(width: 14)
      Text(name)
        .font(Theme.ui(12))
        .foregroundStyle(selected ? Theme.text : Theme.textDim)
        .lineLimit(1)
      Spacer(minLength: 4)
      if hover, let onMention {
        Button(action: onMention) {
          Text("@")
            .font(Theme.mono(10.5, .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.corner(3)))
        }
        .buttonStyle(.plain)
        .help("Mention @\(path) in chat")
      }
    }
    .padding(.leading, CGFloat(depth) * 14 + 20)
    .padding(.trailing, 8)
    .frame(height: 22)
    .background(
      selected ? Theme.selected : (hover ? Theme.raised.opacity(0.7) : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
    )
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture(perform: onSelect)
    .contextMenu {
      if let onMention {
        Button("Mention @\(name) in Chat", action: onMention)
        Divider()
      }
      Button("Copy Relative Path") { NSPasteboard.copyText(path) }
      Button("Open in Editor", action: onOpenExternal)
      Button("Reveal in Finder", action: onReveal)
    }
  }
}

struct FileTreeNode: Identifiable, Sendable {
  let id: String
  let name: String
  let path: String
  let isDir: Bool
  var children: [FileTreeNode] = []
  var fileCount: Int = 0

  static func build(from paths: [String]) -> [FileTreeNode] {
    final class Builder {
      let name: String
      let path: String
      var isDir: Bool
      var kids: [String: Builder] = [:]
      init(name: String, path: String, isDir: Bool) {
        self.name = name
        self.path = path
        self.isDir = isDir
      }
      func freeze() -> FileTreeNode {
        let sorted = kids.values.map { $0.freeze() }.sorted {
          if $0.isDir != $1.isDir { return $0.isDir }
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let count = isDir ? sorted.reduce(0) { $0 + ($1.isDir ? $1.fileCount : 1) } : 1
        return FileTreeNode(
          id: path, name: name, path: path, isDir: isDir, children: sorted, fileCount: count)
      }
    }

    let root = Builder(name: "", path: "", isDir: true)
    for raw in paths {
      let parts = FileTree.components(raw)
      guard !parts.isEmpty else { continue }
      var cur = root
      var acc = ""
      for (i, part) in parts.enumerated() {
        acc = acc.isEmpty ? part : acc + "/" + part
        let isLast = i == parts.count - 1
        if let existing = cur.kids[part] {
          cur = existing
        } else {
          let node = Builder(name: part, path: acc, isDir: !isLast)
          cur.kids[part] = node
          cur = node
        }
      }
    }
    return root.freeze().children
  }
}

enum FileIcon {
  static func symbol(for path: String) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    switch ext {
    case "swift": return "swift"
    case "md", "markdown", "txt": return "doc.plaintext"
    case "csv": return "tablecells"
    case "json", "yaml", "yml", "toml": return "curlybraces"
    case "sh", "bash", "zsh": return "terminal"
    case "svg", "icns": return "photo"
    default: return PromptBuilder.imageExtensions.contains(ext) ? "photo" : "doc.text"
    }
  }

  static func color(for path: String) -> Color {
    let ext = (path as NSString).pathExtension.lowercased()
    switch ext {
    case "swift": return Color(hex: 0xF0714F)
    case "ts", "tsx": return Theme.blue
    case "js", "jsx": return Theme.amber
    case "py", "go": return Theme.cyan
    case "rs": return Color(hex: 0xE58A5C)
    case "json", "yaml", "yml": return Theme.purple
    case "md", "markdown": return Theme.textDim
    case "csv", "sh", "bash", "zsh": return Theme.green
    default: return Theme.textMuted
    }
  }
}
