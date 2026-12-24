import SwiftUI
import WalrusCore

/// One picker for the tree header and both branch labels. Ref enumeration doesn't wait
/// for the potentially much slower status of every linked checkout.
struct CheckoutSwitcher: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let cwd: String
  /// The branch graph goes to a folder itself, instead of opening Code there, and has every
  /// change reviewed in its own sheet.
  struct Graph {
    let go: (String) -> Void
    let review: (GitOperation) -> Void
  }
  var graph: Graph?
  @State private var list: Git.Checkouts?
  @State private var projectRoot: String?
  @State private var frontRoot: String?
  @State private var users: [String: [ThreadInfo]] = [:]
  @State private var dirty = Set<String>()
  @State private var unavailable = Set<String>()
  @State private var failure: String?
  @State private var query = ""
  @State private var index = 0
  @State private var creating: Creation?
  @FocusState private var focused: Bool

  private enum Creation { case branch, worktree }

  private var protected: Bool {
    guard let root = list?.current.path else { return false }
    return users[root]?.contains(where: \.isWorktree) == true
  }

  var body: some View {
    VStack(spacing: 0) {
      if let creating {
        form(creating)
      } else {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass").foregroundStyle(Theme.textMuted)
          TextField("Find a checkout or branch…", text: $query)
            .textFieldStyle(.plain)
            .focused($focused)
            .onSubmit { submit() }
          if graph == nil, model.markdownDock?.checkout != nil {
            Button("Follow the chat") {
              dismiss()
              model.chooseCheckout(nil, from: list?.current.path)
            }
            .controlSize(.small)
          }
        }
        .padding(12)
        Hairline()
        Group {
          if let list { choices(list) }
          else if let failure { Text(failure).foregroundStyle(Theme.textMuted).padding() }
          else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity, minHeight: 318, maxHeight: 318)
        Hairline()
        if protected {
          Text("Chat worktrees keep their branch. Switch in the project folder.")
            .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).padding(.top, 8)
        }
        HStack {
          Button("New Branch…") { begin(.branch) }.disabled(protected)
          Button("New Worktree…") { begin(.worktree) }
          Spacer()
          Text("↑↓  Move    ↩  Choose").font(Theme.ui(10)).foregroundStyle(Theme.textMuted)
        }
        .disabled(list == nil)
        .controlSize(.small)
        .padding(10)
      }
    }
    .font(Theme.ui(12))
    .foregroundStyle(Theme.text)
    .frame(width: 410)
    .background(Theme.sidebar)
    .onAppear { focused = true }
    .onChange(of: query) { index = 0 }
    .onChange(of: creating) { focused = true }
    .onKeyPress(.downArrow) {
      guard creating == nil, let list else { return .ignored }
      index = max(0, min(trees(list).count + branches(list).count - 1, index + 1))
      return .handled
    }
    .onKeyPress(.upArrow) {
      guard creating == nil else { return .ignored }
      index = max(0, index - 1)
      return .handled
    }
    .onKeyPress(.escape) { dismiss(); return .handled }
    .task(id: cwd) { await load() }
    .onChange(of: cwd) { dismiss() }
  }

  private func begin(_ mode: Creation) {
    if let graph {
      let start = list?.current.head ?? "HEAD"
      dismiss()
      return graph.review(mode == .branch ? .newBranch(name: "", start: start) : .newWorktree(branch: "", start: start))
    }
    creating = mode
    query = ""
    focused = true
  }

  private func form(_ mode: Creation) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(mode == .branch ? "New Branch" : "New Worktree").font(Theme.ui(14, .semibold))
      Text(mode == .branch ? "From \(list?.current.branch ?? "HEAD") in this checkout."
           : "Enter a local branch, or a new name to branch from \(list?.current.branch ?? "HEAD").")
        .foregroundStyle(Theme.textMuted)
      TextField("Branch name", text: $query).focused($focused).onSubmit { submit() }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }
        Button("Continue…") { submit() }.disabled(query.isEmpty)
      }
    }
    .padding(16)
  }

  private func matches(_ name: String) -> Bool {
    query.isEmpty || name.localizedCaseInsensitiveContains(query)
  }

  private func trees(_ list: Git.Checkouts) -> [GitWorktree] {
    let filtered = list.trees.filter { tree in
      matches((tree.path as NSString).lastPathComponent) || matches(tree.branch ?? "")
        || users[tree.path]?.contains(where: { matches($0.title) }) == true
    }
    return filtered.filter { $0.path == projectRoot } + filtered.filter { $0.path != projectRoot }
  }

  private func branches(_ list: Git.Checkouts) -> [Git.Branch] {
    query.isEmpty ? list.branches : list.branches.filter { matches($0.name) }
  }

  private func choices(_ list: Git.Checkouts) -> some View {
    let trees = trees(list), branches = branches(list)
    let count = trees.count + branches.count
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 1) {
          if !trees.isEmpty { heading("Worktrees") }
          ForEach(trees.indices, id: \.self) { i in
            let tree = trees[i]
            row(i, selected: tree.path == list.current.path, height: 48) {
              treeLabel(tree)
            } action: { go(tree, list) }
            .id(i)
          }
          if !branches.isEmpty { heading("Branches") }
          ForEach(branches.indices, id: \.self) { i in
            let branch = branches[i]
            let tree = branch.remote ? nil : list.trees.first { $0.branch == branch.name }
            row(i + trees.count, selected: tree?.path == list.current.path, height: 30) {
              Image(systemName: branch.remote ? "cloud" : "arrow.triangle.branch").foregroundStyle(Theme.textMuted)
              Text(branch.name).font(Theme.mono(11.5))
              Spacer(minLength: 0)
              if let tree, tree.path != list.current.path {
                Text("→ " + (tree.path as NSString).lastPathComponent).foregroundStyle(Theme.textMuted)
              }
            } action: { pick(branch, list) }
            .id(i + trees.count)
          }
          if count == 0 { Text("No matches").foregroundStyle(Theme.textMuted).padding() }
        }
        .padding(6)
      }
      .onChange(of: index) { proxy.scrollTo(index) }
      .onChange(of: query) { proxy.scrollTo(0) }
    }
  }

  private func heading(_ title: String) -> some View {
    Text(title).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.textMuted)
      .padding(.horizontal, 8).frame(height: 24)
  }

  private func row<Content: View>(_ id: Int, selected: Bool, height: CGFloat,
    @ViewBuilder content: () -> Content, action: @escaping () -> Void) -> some View
  {
    Button(action: action) {
      HStack(spacing: 7) {
        Image(systemName: "checkmark").foregroundStyle(Theme.accent).opacity(selected ? 1 : 0).frame(width: 12)
        content()
      }
      .lineLimit(1).truncationMode(.middle)
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
      .background(index == id ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { if $0 { index = id } }
  }

  private func treeLabel(_ tree: GitWorktree) -> some View {
    let chats = users[tree.path] ?? []
    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 5) {
        Image(systemName: tree.path == projectRoot ? "folder" : "square.stack.3d.up")
        Text((tree.path as NSString).lastPathComponent).font(Theme.ui(12, .semibold))
        if dirty.contains(tree.path) { Circle().fill(Theme.amber).frame(width: 6, height: 6).help("Uncommitted changes") }
        Spacer(minLength: 4)
        Text(tree.branch ?? "Detached").font(Theme.mono(11)).foregroundStyle(Theme.textDim)
      }
      HStack(spacing: 4) {
        if unavailable.contains(tree.path) || tree.isPrunable {
          Text("Unavailable").foregroundStyle(Theme.amber)
        } else if chats.isEmpty {
          Text(tree.path == projectRoot ? "Project folder" : "No chats")
        } else {
          ForEach(chats.prefix(3)) { chat in
            StatusDot(status: model.existingSession(chat.id)?.status ?? .idle, scale: 0.8)
            Text(chat.title)
          }
          if chats.count > 3 { Text("+\(chats.count - 3)").fixedSize() }
        }
      }
      .foregroundStyle(Theme.textMuted).font(Theme.ui(11))
    }
    .help(([tree.path] + chats.map { "\($0.title) · \(model.existingSession($0.id)?.status.rawValue ?? "idle")" }).joined(separator: "\n"))
  }

  private func submit() {
    guard let list else { return }
    if let creating {
      guard !query.isEmpty else { return }
      let name = query
      dismiss()
      if creating == .branch {
        model.requestBranch(name, existing: nil, cwd: cwd, reviewed: list)
      } else {
        let branch = list.branches.first { !$0.remote && $0.name == name }
        model.requestWorktree(name, existing: branch, cwd: cwd, reviewed: list)
      }
      return
    }
    let trees = trees(list), branches = branches(list)
    if trees.indices.contains(index) { go(trees[index], list) }
    else if branches.indices.contains(index - trees.count) { pick(branches[index - trees.count], list) }
  }

  private func pick(_ branch: Git.Branch, _ list: Git.Checkouts) {
    if !branch.remote, let tree = list.trees.first(where: { $0.branch == branch.name }) { return go(tree, list) }
    dismiss()
    if let graph { return graph.review(.switchBranch(.init(branch.name, remote: branch.remote))) }
    model.requestBranch(branch.name, existing: branch, cwd: cwd, reviewed: list)
  }

  private func go(_ tree: GitWorktree, _ list: Git.Checkouts) {
    guard !tree.isPrunable, !unavailable.contains(tree.path), !model.checkoutLocked(tree.path, thread: nil)
    else { return }
    dismiss()
    if let graph { return graph.go(tree.path) }
    // Keep the project's and chats' spelling of a path (for example /tmp vs /private/tmp)
    // so this checkout retains its tree, draft commit message and comment recipient.
    let chat = users[tree.path]?.first {
      !$0.archived && !$0.isSubagent && $0.projectID == model.activeProjectID && Git.canonicalPath($0.cwd) == tree.path
    }
    let path = (tree.path == projectRoot ? model.newThreadTarget?.path : chat?.cwd) ?? tree.path
    model.chooseCheckout(tree.path == frontRoot ? nil : path, from: list.current.path)
  }

  private func load() async {
    let project = model.newThreadTarget?.path
    // Beside a chat on a device, what follows it here is the project's own checkout.
    let front = model.chromeThread.flatMap { model.isRemote($0) ? project : $0.cwd }
    let threads = model.threads
    let folder = cwd
    do {
      let (catalog, main, active, grouped) = try await Task.detached(priority: .userInitiated) {
        let catalog = try Git.checkouts(folder)
        let main = project.flatMap(Git.topLevel)
        let active = front.flatMap(Git.topLevel)
        let roots = catalog.trees.map(\.path).sorted { $0.count > $1.count }
        var grouped: [String: [ThreadInfo]] = [:]
        for thread in threads where !thread.isHidden {
          let path = Git.canonicalPath(thread.cwd)
          if let root = roots.first(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            grouped[root, default: []].append(thread)
          }
        }
        return (catalog, main, active, grouped)
      }.value
      guard !Task.isCancelled else { return }
      projectRoot = main
      frontRoot = active
      users = grouped
      list = catalog
      for tree in catalog.trees {
        guard !Task.isCancelled else { return }
        let changed = await Task.detached(priority: .utility) { Git.checkoutDirty(tree.path) }.value
        if changed == nil { unavailable.insert(tree.path) }
        if changed == true { dirty.insert(tree.path) }
      }
    } catch { failure = (error as? GitError)?.message ?? error.localizedDescription }
  }
}
