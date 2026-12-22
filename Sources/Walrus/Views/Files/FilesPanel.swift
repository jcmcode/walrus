import AppKit
import SwiftUI
import WalrusCore

/// The file tree and search of a thread's working directory. Files open in the editor beside
/// the chat (`MarkdownPanel`), the one place text is shown and edited; only pictures are
/// previewed here.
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
  /// The content match last opened, marked in the list.
  @State private var opened: LineJump?
  @State private var expandedDirs: Set<String>
  /// The picture on show under the tree.
  @State private var imagePath: String?
  @State private var image: CGImage?
  @State private var loadError: String?
  @State private var fileBytes: Int = 0
  @State private var watcher: FileWatcher?
  @State private var readTask: Task<Void, Never>?
  @State private var prompt: FilePrompt?
  @State private var promptText = ""
  @State private var problem: String?

  /// A name being asked for, or a file about to go to the Trash.
  private enum FilePrompt: Equatable {
    case create(folder: String)
    case rename(String)
    case trash(String)
  }

  init(
    cwd: String, threadID: UUID? = nil, previewFiles: [String]? = nil, previewSelected: String? = nil,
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
    _expandedDirs = State(initialValue: Set(previewSelected.map(FileTree.ancestors) ?? []))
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

  /// The file the editor shows, when it is in this checkout: the tree marks it.
  private var editorPath: String? {
    guard let dock = model.markdownDock, dock.isShown, let url = dock.selected?.url else { return nil }
    return model.editorPath(url, in: cwd)
  }

  var body: some View {
    let selected = imagePath ?? editorPath
    VStack(spacing: 0) {
      headerBar
      Hairline()
      if loading && files.isEmpty && imagePath == nil {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if files.isEmpty && imagePath == nil {
        if let failure = model.fileIndexErrors[cwd] {
          emptyPlaceholder(failure, symbol: "exclamationmark.triangle")
        } else {
          emptyPlaceholder("No files found", symbol: "folder")
        }
      } else {
        if !files.isEmpty {
          treeSection(selected: selected).frame(maxHeight: imagePath == nil ? .infinity : 210)
        }
        if let imagePath {
          Hairline()
          imageViewer(path: imagePath)
        }
      }
    }
    .background(Theme.sidebar)
    .fileSearch(fileSearch, results: $searchResults)
    .contentSearch(contentSearch, results: $contentResults, live: !isStaticPreview)
    .task(id: cwd) {
      guard !isStaticPreview else { return }
      if watcher == nil, let path = imagePath, let full = previewURL(path) { load(path, full) }
      applyPendingOpen()
      await reloadFiles()
    }
    .onChange(of: model.openFileRequest) { _, _ in applyPendingOpen() }
    .onChange(of: editorPath, initial: true) { _, path in
      guard let path else { return }
      expandedDirs.formUnion(FileTree.ancestors(path))
      // A file the agent (or Save As) just made may not be in the list yet.
      if !isStaticPreview, !loading, !files.contains(path) { Task { await reloadFiles() } }
    }
    .onDisappear {
      readTask?.cancel()
      watcher?.cancel()
      watcher = nil
    }
    .modifier(prompts)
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
        let contents = searchMode == .contents
        Button { searchMode = contents ? .names : .contents } label: {
          Image(systemName: "text.magnifyingglass")
            .font(.system(size: 11, weight: contents ? .semibold : .regular))
            .foregroundStyle(contents ? Theme.accent : Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help(contents ? "Searching the text inside files. Click to search names." : "Search the text inside files")
        .accessibilityLabel("Search the text inside files")
        .accessibilityAddTraits(contents ? .isSelected : [])
      }
      .padding(.horizontal, 7).padding(.vertical, 4)
      .outlined(Theme.raised, radius: Theme.radius)

      iconButton("doc.badge.plus", size: 11.5, help: "New file") { ask(.create(folder: "")) }
        .disabled(worktreeLocked)
      iconButton("arrow.clockwise", help: "Refresh file list") { Task { await reloadFiles(force: true) } }
        .disabled(loading)
    }
    .padding(.horizontal, 10).padding(.vertical, 7)
  }

  // MARK: - Tree / Search List

  private func treeSection(selected: String?) -> some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 1) {
        if let request = contentSearch {
          ContentHitList(
            results: contentResults.results(for: request),
            isSelected: { selected == $0.path && opened?.path == $0.path && opened?.line == $0.line },
            onSelect: {
              opened = LineJump(path: $0.path, line: $0.line)
              open($0.path, line: $0.line)
            }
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
              flatFileRow(match.path, selected: selected == match.path)
            }
          }
        } else {
          ForEach(tree) { node in
            treeRows(node, depth: 0, selected: selected)
          }
        }
      }
      .padding(.vertical, 4)
    }
  }

  private func treeRows(_ node: FileTreeNode, depth: Int, selected: String?) -> AnyView {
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
          .contextMenu {
            Button("New File in “\(node.name)”…") { ask(.create(folder: node.path)) }.disabled(worktreeLocked)
            Button("Copy Relative Path") { NSPasteboard.copyText(node.path) }
            Button("Reveal in Finder") { reveal(node.path) }
          }

          if open {
            ForEach(node.children) { child in
              treeRows(child, depth: depth + 1, selected: selected)
            }
          }
        } else {
          FileTreeLeafRow(
            name: node.name, path: node.path, depth: depth,
            selected: selected == node.path,
            onSelect: { self.open(node.path) },
            onMention: threadID != nil ? { mention(node.path) } : nil,
            menu: { AnyView(fileMenu(node.path)) }
          )
        }
      }
    )
  }

  private func flatFileRow(_ path: String, selected: Bool) -> some View {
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
    .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .onTapGesture { open(path) }
    .contextMenu { fileMenu(path) }
  }

  @ViewBuilder private func fileMenu(_ path: String) -> some View {
    if threadID != nil {
      Button("Mention @\((path as NSString).lastPathComponent) in Chat") { mention(path) }
      Divider()
    }
    Button("New File Here…") { ask(.create(folder: (path as NSString).deletingLastPathComponent)) }
      .disabled(worktreeLocked)
    Button("Rename…") { ask(.rename(path)) }.disabled(worktreeLocked)
    Button("Move to Trash…") { ask(.trash(path)) }.disabled(worktreeLocked)
    Divider()
    Button("Copy Relative Path") { NSPasteboard.copyText(path) }
    Button("Open in External Editor") { openExternal(path) }
    Button("Reveal in Finder") { reveal(path) }
  }

  // MARK: - Pictures

  private func imageViewer(path: String) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: FileIcon.symbol(for: path))
          .font(.system(size: 11))
          .foregroundStyle(FileIcon.color(for: path))
        Text(path)
          .font(Theme.mono(11))
          .foregroundStyle(Theme.text)
          .lineLimit(1).truncationMode(.head)
        Spacer(minLength: 4)
        if threadID != nil {
          iconButton("at", tint: Theme.accent, help: "Insert @\(path) into the message box") { mention(path) }
        }
        iconButton("arrow.up.forward.square", help: "Open in its app") { openExternal(path) }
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
        iconButton("xmark", size: 10, help: "Close picture") { closeImage() }
      }
      .padding(.horizontal, 10).padding(.vertical, 6)
      .background(Theme.panel)
      Hairline()
      if let err = loadError {
        VStack(spacing: 8) {
          Image(systemName: "photo").font(.system(size: 22)).foregroundStyle(Theme.textMuted)
          Text(err).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
          if fileBytes > 0 {
            Text(ByteCountFormatter.string(fromByteCount: Int64(fileBytes), countStyle: .file))
              .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
      } else if let image {
        FileImageView(image: image, name: (path as NSString).lastPathComponent)
          .id(path)
      } else {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    let path = resolvedFile(req.path)?.relativePath ?? req.path
    expandedDirs.formUnion(FileTree.ancestors(path))
    showImage(path)
  }

  /// Text goes to the editor, pictures show here.
  private func open(_ path: String, line: Int? = nil) {
    guard !PromptBuilder.isImage(path: path) else { return showImage(path) }
    guard let url = resolvedFile(path)?.url else {
      problem = "\(path) leads outside this checkout."
      return
    }
    closeImage()
    // The name in the tree, not what a link in the checkout points at: Save keeps the link.
    let named = URL(fileURLWithPath: cwd).appendingPathComponent(path)
    guard !isStaticPreview, !url.hasDirectoryPath else { return }
    model.openPanelDocument(
      named.path, project: threadID.flatMap(model.threadInfo(for:))?.projectID, line: line, from: threadID)
  }

  private func showImage(_ path: String) {
    readTask?.cancel()
    watcher?.cancel()
    watcher = nil
    imagePath = path
    image = nil
    loadError = nil
    fileBytes = 0
    guard let full = previewURL(path) else {
      loadError = "Path escapes working directory"
      return
    }
    load(path, full)
  }

  private func closeImage() {
    readTask?.cancel()
    watcher?.cancel()
    watcher = nil
    imagePath = nil
    image = nil
    loadError = nil
  }

  private func load(_ path: String, _ full: URL) {
    if !isStaticPreview { watcher = FileWatcher(path: full.path) { read(path, full) } }
    read(path, full)
  }

  private func read(_ path: String, _ full: URL) {
    guard imagePath == path else { return }
    readTask?.cancel()
    readTask = Task {
      let result = await Self.readPreview(full, displayPath: path)
      guard !Task.isCancelled, imagePath == path else { return }
      fileBytes = result.bytes
      switch result.content {
      case .unavailable(let error): (loadError, image) = (error, nil)
      case .image(let decoded): (loadError, image) = (nil, decoded)
      case .text: (loadError, image) = ("Not a picture", nil)
      }
    }
  }

  @concurrent private static func readPreview(_ url: URL, displayPath: String) async -> (content: FilePreview, bytes: Int) {
    FilePreview.read(url, displayPath: displayPath)
  }

  /// The thread's checkout is missing, or being removed or recreated: nothing is written there.
  private var worktreeLocked: Bool { threadID.map(model.worktreeUnavailable) ?? false }

  private func mention(_ relPath: String) {
    if let tid = threadID { model.insertIntoComposer("@\(relPath) ", thread: tid) }
  }

  private func openExternal(_ relPath: String) {
    guard let u = previewURL(relPath), FileManager.default.fileExists(atPath: u.path) else { return }
    model.openInExternalEditor(u)
  }

  private func reveal(_ relPath: String) {
    guard let u = previewURL(relPath), FileManager.default.fileExists(atPath: u.path) else { return }
    NSWorkspace.shared.activateFileViewerSelecting([u])
  }

  // MARK: - New, rename, trash

  private func ask(_ next: FilePrompt) {
    if case .rename(let path) = next { promptText = (path as NSString).lastPathComponent } else { promptText = "" }
    prompt = next
  }

  private var prompts: FilePrompts {
    let title: String, message: String, action: String, takesName: Bool
    switch prompt {
    case .create(let folder):
      (title, action, takesName) = ("New File", "Create", true)
      message = "In \(folder.isEmpty ? (cwd as NSString).lastPathComponent : folder). Folders in the name are made too."
    case .rename(let path):
      (title, action, takesName) = ("Rename \((path as NSString).lastPathComponent)", "Rename", true)
      message = "Code that refers to this file isn't changed."
    case .trash(let path):
      (title, action, takesName) = ("Move \((path as NSString).lastPathComponent) to the Trash?", "Move to Trash", false)
      message = "You can put it back from the Trash."
    case nil: (title, message, action, takesName) = ("", "", "", false)
    }
    return FilePrompts(
      shown: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }), text: $promptText, problem: $problem,
      title: title, message: message, action: action, takesName: takesName, run: runPrompt)
  }

  private func runPrompt() {
    guard let asked = prompt else { return }
    prompt = nil
    switch asked {
    case .create(let folder): problem = model.createFile(promptText, in: folder, cwd: cwd, thread: threadID)
    case .rename(let path): problem = model.renameFile(path, to: promptText, cwd: cwd, thread: threadID)
    case .trash(let path): problem = model.trashFile(path, cwd: cwd)
    }
    if problem == nil { Task { await reloadFiles(force: true) } }
  }
}

private struct FilePrompts: ViewModifier {
  @Binding var shown: Bool
  @Binding var text: String
  @Binding var problem: String?
  let title: String
  let message: String
  let action: String
  let takesName: Bool
  let run: () -> Void

  func body(content: Content) -> some View {
    content
      .alert(title, isPresented: $shown) {
        if takesName { TextField("Name", text: $text) }
        Button(action, role: takesName ? nil : .destructive, action: run)
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(message)
      }
      .alert("That didn’t work", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
        Button("OK", role: .cancel) {}
      } message: {
        Text(problem ?? "")
      }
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
  let menu: () -> AnyView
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
    .contextMenu { menu() }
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
