import SwiftUI
import WalrusCore

/// Write a new issue, or edit one: title, description, labels and assignees. Names the
/// repository it writes to, and nothing is sent until Create or Save. Text is kept as a draft
/// while it is typed, so closing the sheet loses nothing. Sibling of AssignGitHubItemSheet.
struct GitHubIssueSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let request: GitHubIssueRequest
  @State private var edit = GitHubIssueEdit()
  @State private var form: GitHubIssueForm?
  @State private var loading = false
  @State private var working = false
  @State private var error: String?
  /// The issue as GitHub last returned it.
  @State private var theirs: GitHubIssueDraft?
  /// The text is an unsent draft from earlier.
  @State private var restored = false
  @State private var started = false
  @FocusState private var titleFocused: Bool

  private var item: GitHubItem? { request.item }
  private var project: Project { request.project }

  /// What was also changed on GitHub. Saving replaces it, so the sheet says so first.
  private var clash: [GitHubIssueEdit.Conflict] {
    guard let theirs else { return [] }
    var merged = edit
    return merged.absorb(theirs)
  }

  /// What a save sends. Labels and people picked when this account could set them stay in the
  /// draft but aren't sent: GitHub would drop them without a word.
  private var outgoing: GitHubIssueEdit {
    var out = edit
    if form?.canTriage == false {
      out.draft.labels = out.original.labels
      out.draft.assignees = out.original.assignees
    }
    return out
  }

  private var canSend: Bool {
    !working && form != nil && !edit.draft.trimmedTitle.isEmpty && (item == nil || outgoing.isChanged)
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Hairline()
      VStack(alignment: .leading, spacing: 16) {
        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("Title")
          TextField("Title", text: $edit.draft.title, prompt: Text("What is wrong, or what is needed"))
            .textFieldStyle(.plain)
            .font(Theme.ui(13))
            .foregroundStyle(Theme.text)
            .focused($titleFocused)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)
        }
        VStack(alignment: .leading, spacing: 6) {
          SectionLabel("Description (Markdown)")
          TextEditor(text: $edit.draft.body)
            .font(Theme.ui(13))
            .foregroundStyle(Theme.text)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 5).padding(.vertical, 8)
            .frame(minHeight: 180, maxHeight: 300)
            .outlined(Theme.panel, stroke: Theme.borderStrong, radius: Theme.radius)
            .accessibilityLabel("Description")
        }
        if let form, form.canTriage { choices(form) }
        notices
      }
      .padding(18)
      Hairline()
      footer
    }
    .background(Theme.bg)
    .frame(width: 560)
    .disabled(working)
    .interactiveDismissDisabled(working)
    .onAppear(perform: start)
    .onChange(of: edit) { _, now in
      if started { model.githubIssueDrafts.set(now, project.id, issue: item?.number) }
    }
  }

  // MARK: Pieces

  private var header: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: item == nil ? "plus.circle" : "pencil")
        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.green)
        .frame(width: 16, height: 18)
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: item.map { "Edit issue #\($0.number)" } ?? "New issue")
          .font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text)
        Text(form.map { "in \($0.repository.slug)" } ?? project.name)
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.middle)
      }
      Spacer(minLength: 0)
      if loading { ProgressView().controlSize(.small).accessibilityLabel("Loading from GitHub") }
    }
    .padding(.horizontal, 18).padding(.vertical, 13)
    .background(Theme.sidebar)
  }

  private func choices(_ form: GitHubIssueForm) -> some View {
    let colors = Dictionary(
      form.labels.compactMap { l in l.color.map { (l.name, $0) } }, uniquingKeysWith: { a, _ in a }
    ).merging(form.latest?.labelColors ?? [:]) { a, _ in a }
    // What is on the issue or picked is always offered, even if the lists didn't load. Each
    // name once: the pages of a list can overlap.
    func offered(_ listed: [String], _ current: [String]) -> [String] {
      var seen: Set<String> = []
      return (listed + current).filter { seen.insert($0).inserted }
    }
    let labels = offered(form.labels.map(\.name), edit.original.labels + edit.draft.labels).map { (name: $0, color: colors[$0]) }
    let people = offered(form.people, edit.original.assignees + edit.draft.assignees).map { (name: $0, color: String?.none) }
    return VStack(alignment: .leading, spacing: 10) {
      GitHubChoiceRow(title: "Labels", noun: "labels", choices: labels, selection: $edit.draft.labels) {
        GitHubLabelChip(name: $0, hex: colors[$0])
      }
      GitHubChoiceRow(title: "Assignees", noun: "people", choices: people, selection: $edit.draft.assignees) {
        Text($0).font(Theme.ui(12)).foregroundStyle(Theme.textDim).lineLimit(1)
      }
      if form.incomplete {
        Text("Some labels or people couldn't be loaded.").font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
      }
    }
  }

  @ViewBuilder
  private var notices: some View {
    if restored, clash.isEmpty, edit.isChanged {
      notice("Your unsent text from earlier.", symbol: "clock.arrow.circlepath", Theme.textMuted) {
        GitScreenButton(title: "Start Over") {
          edit.draft = edit.original
          restored = false
        }
      }
    }
    if !clash.isEmpty {
      let what = clash.map(\.rawValue).joined(separator: " and ")
      notice(
        "The \(what) also changed on GitHub since you started. Saving replaces that with what's here.",
        symbol: "exclamationmark.triangle.fill", Theme.amber
      ) {
        GitScreenButton(title: "Use GitHub's") {
          if let theirs { edit.useTheirs(theirs) }
        }
        .help("Drop your \(what) and take the one on GitHub")
      }
    }
    if let error {
      notice(error, symbol: "exclamationmark.triangle.fill", Theme.red) {
        if form == nil, !loading { GitScreenButton(title: "Try Again") { load() } }
      }
    }
  }

  private func notice(
    _ text: String, symbol: String, _ color: Color, @ViewBuilder _ action: () -> some View
  ) -> some View {
    HStack(spacing: 8) {
      Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(color)
      InlineCodeText(
        text, baseFont: Theme.ui(12), monoFont: Theme.mono(11.5), baseColor: Theme.textDim, codeColor: Theme.text
      )
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      action()
    }
  }

  private var footer: some View {
    HStack(spacing: 8) {
      GitScreenButton(title: "Cancel") { dismiss() }
        .keyboardShortcut(.cancelAction)
        .help("Close. Unsent text is kept for next time.")
      Spacer()
      if working { ProgressView().controlSize(.small) }
      // ⌘↩, not Return: a stray Return in the title must not publish an issue.
      GitScreenButton(
        title: item == nil ? (working ? "Creating…" : "Create Issue") : (working ? "Saving…" : "Save Changes"),
        prominent: true, key: working ? nil : "⌘↩"
      ) { send() }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!canSend)
    }
    .padding(.horizontal, 18).padding(.vertical, 12)
    .background(Theme.sidebar)
  }

  // MARK: Loading and sending

  private func start() {
    guard !started else { return }
    let base = GitHubIssueEdit(original: item.map { GitHubIssueDraft($0) } ?? GitHubIssueDraft())
    let kept = model.githubIssueDrafts.edit(project.id, issue: item?.number)
    edit = kept ?? base
    restored = kept != nil
    started = true
    titleFocused = true
    load()
  }

  /// The list can be minutes old, so an issue is read again before it is edited. Typing
  /// doesn't wait for that; sending does.
  private func load() {
    if let preview = request.preview { return show(preview) }
    guard !Snapshots.isIsolatedRun, !loading else { return }
    loading = true
    error = nil
    let cwd = project.path
    let item = item
    Task {
      let result = await Task.detached(priority: .userInitiated) { GitHubIssues.form(cwd: cwd, item: item) }.value
      loading = false
      switch result {
      case .success(let form): show(form)
      case .failure(let e): error = e.message
      }
    }
  }

  private func show(_ form: GitHubIssueForm) {
    if let latest = form.latest { compare(with: latest) }
    self.form = form
  }

  private func compare(with latest: GitHubItem) {
    let latest = GitHubIssueDraft(latest)
    edit.absorb(latest)
    theirs = latest
  }

  private func send() {
    guard canSend, let repo = form?.repository, !Snapshots.isIsolatedRun else { return }
    let m = model
    let p = project
    var sent = outgoing
    // The sheet said this save replaces GitHub's text. A change after that still refuses.
    if !clash.isEmpty, let theirs { sent.keepMine(over: theirs) }
    let number = item?.number
    working = true
    error = nil
    Task { [sent] in
      let result = await Task.detached(priority: .userInitiated) { () -> GitHubIssueSave in
        if let number { return GitHubIssues.save(sent, number: number, in: repo, cwd: p.path) }
        switch GitHubIssues.create(sent.draft, in: repo, cwd: p.path) {
        case .success(let item): return .saved(item)
        case .failure(let e): return .failed(e)
        }
      }.value
      working = false
      switch result {
      case .saved(let item):
        m.issueSaved(item, in: p, isNew: number == nil)
        dismiss()
      case .conflict(_, let latest):
        // Nothing was written. Saving again, now that the sheet says so, replaces GitHub's text.
        compare(with: latest)
      case .failed(let e): error = e.message
      }
    }
  }
}

/// "Labels  ● bug  ● ui  [Edit]", with the choices in a popover.
private struct GitHubChoiceRow<Chip: View>: View {
  let title: String
  let noun: String
  let choices: [(name: String, color: String?)]
  @Binding var selection: [String]
  @ViewBuilder let chip: (String) -> Chip
  @State private var open = false

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      SectionLabel(title).frame(width: 64, alignment: .leading)
      if selection.isEmpty {
        Text("None").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      } else {
        ChipFlowLayout(spacing: 12) { ForEach(selection, id: \.self) { chip($0) } }
      }
      Spacer(minLength: 8)
      GitScreenButton(title: "Choose…") { open.toggle() }
        .accessibilityLabel("Choose \(noun)")
        .popover(isPresented: $open, arrowEdge: .bottom) {
          GitHubChoiceList(noun: noun, choices: choices, selection: $selection)
        }
    }
  }
}

/// Filter and tick names. Rows have one height, so the list can be lazy.
struct GitHubChoiceList: View {
  let noun: String
  let choices: [(name: String, color: String?)]
  @Binding var selection: [String]
  @State private var query = ""

  var body: some View {
    let q = query.trimmingCharacters(in: .whitespaces)
    let shown = q.isEmpty ? choices : choices.filter { $0.name.localizedCaseInsensitiveContains(q) }
    VStack(spacing: 0) {
      GitFilterField(placeholder: "Filter \(noun)", text: $query, onMove: { _ in }) {
        // Return ticks the only match.
        if shown.count == 1 { toggle(shown[0].name) }
      }
      .padding(8)
      Hairline()
      if shown.isEmpty {
        Text(choices.isEmpty ? "No \(noun) to choose from" : "Nothing matches")
          .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(shown, id: \.name) { row($0.name, $0.color) }
          }
          .padding(6)
        }
      }
    }
    .frame(width: 260, height: 300)
    .background(Theme.bg)
  }

  private func row(_ name: String, _ color: String?) -> some View {
    let on = selection.contains(name)
    return Button { toggle(name) } label: {
      HStack(spacing: 8) {
        Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Theme.accent).opacity(on ? 1 : 0)
        if noun == "labels" {
          GitHubLabelChip(name: name, hex: color)
        } else {
          Text(name).font(Theme.ui(12)).foregroundStyle(Theme.text).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 8).frame(height: 26)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(on ? .isSelected : [])
  }

  private func toggle(_ name: String) {
    if let i = selection.firstIndex(of: name) { selection.remove(at: i) } else { selection.append(name) }
  }
}
