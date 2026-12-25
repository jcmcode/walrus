import AppKit
import SwiftUI
import WalrusCore

/// The column can unmount between keystrokes. Keep only the user's choices, never a stale index.
@MainActor @Observable
final class FilePanelState {
  var query = ""
  var searchMode: FileSearchMode = .names
  var expandedDirs: Set<String> = []
  /// An empty set after collapsing everything is deliberate.
  var initialized = false
  var lastEditorPath: String?
}

extension AppModel {
  func filePanelState(for cwd: String) -> FilePanelState {
    if let state = filePanelStates[cwd] { return state }
    let state = FilePanelState()
    filePanelStates[cwd] = state
    return state
  }
}

/// The file tree and search of a thread's working directory. Files open in the editor
/// in Code (`MarkdownPanel`) and in `FileReader` in Agents, pictures and PDFs included.
struct FilesPanel: View {
  let cwd: String
  var threadID: UUID? = nil
  private let isStaticPreview: Bool

  @Environment(AppModel.self) private var model
  @State private var files: [String]
  @State private var tree: [FileNode]
  @State private var loading: Bool
  @State private var state: FilePanelState
  @State private var searchResults = FileSearch.Results()
  @State private var contentResults: ContentSearch.Results
  /// The content match last opened, marked in the list.
  @State private var opened: (path: String, line: Int)?
  @FocusState private var searchFocused: Bool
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
    cwd: String, threadID: UUID? = nil, state: FilePanelState? = nil,
    previewFiles: [String]? = nil, previewSelected: String? = nil,
    previewQuery: String? = nil, previewHits: FileContentSearch.Results? = nil,
    searchMode: FileSearchMode? = nil
  ) {
    self.cwd = cwd
    self.threadID = threadID
    self.isStaticPreview = previewFiles != nil
    let initialFiles = previewFiles ?? []
    _files = State(initialValue: initialFiles)
    _tree = State(initialValue: FileTree.build(initialFiles))
    _loading = State(initialValue: previewFiles == nil)
    let initial = state ?? FilePanelState()
    if state == nil {
      initial.expandedDirs = Set(previewSelected.map(FileTree.ancestors) ?? [])
      initial.query = previewQuery ?? ""
      initial.searchMode = searchMode ?? (previewHits == nil ? .names : .contents)
    }
    _state = State(initialValue: initial)
    _contentResults = State(initialValue: ContentSearch.Results(
      request: previewQuery.flatMap { ContentSearch(cwd: cwd, query: $0) }, results: previewHits ?? .init()))
  }

  private var fileSearch: FileSearch? {
    guard state.searchMode == .names else { return nil }
    return FileSearch(cwd: cwd, paths: files, query: state.query.trimmingCharacters(in: .whitespaces), limit: 80)
  }

  private var contentSearch: ContentSearch? {
    state.searchMode == .contents ? ContentSearch(cwd: cwd, query: state.query) : nil
  }

  /// The file on screen, when it is in this checkout: the tree marks it.
  private var editorPath: String? {
    let dock = model.markdownDock
    guard let url = (dock?.isShown == true ? dock?.selected : model.reader)?.url else { return nil }
    return model.editorPath(url, in: cwd)
  }

  var body: some View {
    let selected = editorPath
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        CheckoutLabel(cwd: cwd, threadID: threadID)
        iconButton("doc.badge.plus", size: 12, help: "New file") { ask(.create(folder: "")) }
          .disabled(worktreeLocked)
        iconButton("arrow.clockwise", size: 12, help: "Refresh file list") { Task { await reloadFiles(force: true) } }
          .disabled(loading)
      }
      .padding(.horizontal, 12).padding(.top, 10)
      searchBar
      Hairline()
      if loading && files.isEmpty {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if files.isEmpty {
        if let failure = model.fileIndexErrors[cwd] {
          emptyPlaceholder(failure, symbol: "exclamationmark.triangle")
        } else {
          emptyPlaceholder("No files found", symbol: "folder")
        }
      } else {
        treeSection(selected: selected).frame(maxHeight: .infinity)
      }
    }
    .fileSearch(fileSearch, results: $searchResults)
    .contentSearch(contentSearch, results: $contentResults, live: !isStaticPreview)
    .task(id: cwd) {
      guard !isStaticPreview else { return }
      await reloadFiles()
    }
    .onChange(of: model.switchedCheckout?.revision) {
      if model.switchedCheckout?.cwd == cwd { Task { await reloadFiles(force: true) } }
    }
    .onChange(of: editorPath, initial: true) { _, path in
      guard state.lastEditorPath != path else { return }
      state.lastEditorPath = path
      guard let path else { return }
      state.expandedDirs.formUnion(FileTree.ancestors(path))
      // A file the agent (or Save As) just made may not be in the list yet.
      if !isStaticPreview, !loading, !files.contains(path) { Task { await reloadFiles() } }
    }
    .modifier(prompts)
  }

  // MARK: - Header

  private var searchBar: some View {
    HStack(spacing: 5) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.textMuted)
      TextField(state.searchMode == .contents ? "Search in files…" : "Filter files…", text: $state.query)
        .textFieldStyle(.plain)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
        .focused($searchFocused)
        // Opened over the code, it has the keyboard (`SidePeek`): typing finds a file.
        .onAppear { if model.peek == .column { DispatchQueue.main.async { searchFocused = true } } }
      if !state.query.isEmpty {
        Button { state.query = "" } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 11))
            .foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
      let contents = state.searchMode == .contents
      Button { state.searchMode = contents ? .names : .contents } label: {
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
    .padding(8)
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
              opened = ($0.path, $0.line)
              open($0.path, line: $0.line)
            },
            url: { safeFileURL($0.path) }, opens: { dragged($0.path, line: $0.line) }
          )
        } else if !state.query.trimmingCharacters(in: .whitespaces).isEmpty {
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
          let expanded = state.expandedDirs
          ForEach(FileTree.visibleRows(tree, expanded: expanded), id: \.node.id) { node, depth in
            HStack(spacing: 0) {
              if node.isDir {
                folderRow(node, depth: depth, expanded: expanded.contains(node.path))
              } else {
                FileTreeLeafRow(
                  name: node.name, path: node.path, depth: depth,
                  selected: selected == node.path,
                  onSelect: { open(node.path) },
                  onMention: threadID != nil ? { mention(node.path) } : nil,
                  menu: { fileMenu(node.path) }
                )
                .fileDragSource(name: node.name, symbol: FileIcon.symbol(for: node.path), opens: dragged(node.path)) { safeFileURL(node.path) }
              }
            }
            .frame(height: 22)
          }
        }
      }
      .padding(.vertical, 4)
    }
  }

  private func folderRow(_ node: FileNode, depth: Int, expanded: Bool) -> some View {
    func toggle() {
      withAnimation(.easeOut(duration: 0.1)) {
        if expanded { state.expandedDirs.remove(node.path) } else { state.expandedDirs.insert(node.path) }
      }
    }
    // A tap, not a Button: a button keeps the mouse, so the row couldn't be dragged.
    return HStack(spacing: 5) {
      Image(systemName: "chevron.right")
        .font(.system(size: 8.5, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .rotationEffect(.degrees(expanded ? 90 : 0))
        .frame(width: 10)
      Image(systemName: expanded ? "folder.fill" : "folder")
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
    .onTapGesture(perform: toggle)
    .fileDragSource(name: node.name, symbol: "folder") { safeFileURL(node.path) }
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { toggle() }
    .contextMenu {
      Button("New File in “\(node.name)”…") { ask(.create(folder: node.path)) }.disabled(worktreeLocked)
      Button("Copy Relative Path") { NSPasteboard.copyText(node.path) }
      Button("Reveal in Finder") { reveal(node.path) }
    }
    .accessibilityLabel("\(node.name), \(node.fileCount) files")
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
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
    .fileDragSource(name: name, symbol: FileIcon.symbol(for: path), opens: dragged(path)) { safeFileURL(path) }
    .contextMenu { fileMenu(path) }
  }

  @ViewBuilder private func fileMenu(_ path: String) -> some View {
    // In Agents a file is read beside the chats, and opening one never changes the view.
    if model.showingCode {
      Menu("Open in Split") {
        Button("Split Right") { open(path, beside: .trailing) }
        Button("Split Below") { open(path, beside: .bottom) }
      }
      .disabled(model.markdownDock?.panes.canSplit == false)
    }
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

  private func iconButton(
    _ symbol: String, size: CGFloat = 11, tint: Color = Theme.textMuted, help: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: size)).foregroundStyle(tint)
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
  }

  private func emptyPlaceholder(_ text: String, symbol: String) -> some View {
    VStack(spacing: 8) {
      Image(systemName: symbol).font(.system(size: 22, weight: .light)).foregroundStyle(Theme.textFaint)
      Text(text).font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        .multilineTextAlignment(.center).padding(.horizontal, 16)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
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

  // MARK: - Actions

  private func reloadFiles(force: Bool = false) async {
    loading = true
    let dir = cwd
    let list = await model.loadFileIndex(for: dir, force: force)
    guard !Task.isCancelled else { return }
    let builtTree = await Task.detached(priority: .userInitiated) { FileTree.build(list) }.value
    guard !Task.isCancelled else { return }
    files = list
    tree = builtTree
    loading = false
    if !state.initialized, !builtTree.isEmpty {
      state.initialized = true
      guard state.expandedDirs.isEmpty else { return }
      let topDirs = Set(builtTree.filter(\.isDir).map(\.path))
      if topDirs.count <= 6 { state.expandedDirs = topDirs }
    }
  }

  /// The name in the tree, not what a link in the checkout points at: Save keeps the link.
  private func named(_ path: String) -> URL { URL(fileURLWithPath: cwd).appendingPathComponent(path) }

  private func dragged(_ path: String, line: Int? = nil) -> EditorFileDrag {
    EditorFileDrag(url: named(path), line: line, thread: threadID)
  }

  private func open(_ path: String, line: Int? = nil, beside edge: PaneEdge? = nil) {
    guard let url = resolvedFile(path)?.url else {
      problem = "\(path) leads outside this checkout."
      return
    }
    guard !isStaticPreview, !url.hasDirectoryPath else { return }
    let path = named(path).path, project = threadID.flatMap(model.threadInfo(for:))?.projectID
    if let edge {
      model.openPanelDocument(path, project: project, line: line, from: threadID, at: (.edge(edge), nil))
    } else {
      model.openDocument(path, project: project, line: line, from: threadID)
    }
  }

  /// The thread's checkout is missing, or being removed or recreated: nothing is written there.
  private var worktreeLocked: Bool { model.checkoutLocked(cwd, thread: threadID) }

  private func mention(_ relPath: String) {
    if let tid = threadID { model.insertIntoComposer("@\(relPath) ", thread: tid) }
  }

  private func openExternal(_ relPath: String) {
    guard let u = safeFileURL(relPath), FileManager.default.fileExists(atPath: u.path) else { return }
    model.openInExternalEditor(u)
  }

  private func reveal(_ relPath: String) {
    guard let u = safeFileURL(relPath), FileManager.default.fileExists(atPath: u.path) else { return }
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

/// The chrome already watches the active chat's branch. Never show its last sample for another checkout.
private struct CheckoutLabel: View {
  @Environment(AppModel.self) private var model
  @Environment(ChromeGitMonitor.self) private var git: ChromeGitMonitor?
  let cwd: String
  let threadID: UUID?
  @State private var switching = false

  var body: some View {
    let thread = threadID.flatMap(model.threadInfo(for:))
    let branch = (git?.cwd == cwd ? git?.summary?.branch : nil) ?? thread?.branch
    let worktree = thread?.isWorktree == true || (model.markdownDock?.checkout == cwd && model.activeProject?.path != cwd)
    let help = [thread?.title, cwd, branch].compactMap { $0 }.joined(separator: "\n")
    Button { switching = true } label: {
      HStack(spacing: 4) {
        VStack(alignment: .leading, spacing: 3) {
          Label((cwd as NSString).lastPathComponent, systemImage: worktree ? "square.stack.3d.up" : "folder")
            .font(Theme.ui(12, .semibold))
            .foregroundStyle(Theme.text)
          if let branch, !branch.isEmpty {
            Label(branch, systemImage: "arrow.triangle.branch")
              .font(Theme.mono(10.5))
              .foregroundStyle(Theme.textMuted)
          }
        }
        .lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Switch checkout or branch\n" + help)
    .popover(isPresented: $switching) { CheckoutSwitcher(cwd: cwd) }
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

private struct FileTreeLeafRow<Menu: View>: View {
  let name: String
  let path: String
  let depth: Int
  let selected: Bool
  let onSelect: () -> Void
  let onMention: (() -> Void)?
  let menu: () -> Menu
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
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { onSelect() }
    .contextMenu { menu() }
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
    case "svg": return "photo"
    default:
      return switch FileViewer.of(path) {
      case .image: "photo"
      case .pdf: "doc.richtext"
      case nil: "doc.text"
      }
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
    case "pdf": return Theme.red
    default: return Theme.textMuted
    }
  }
}
