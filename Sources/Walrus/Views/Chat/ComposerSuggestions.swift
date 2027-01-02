import SwiftUI
import WalrusCore

/// Edits already invalidate the composer; only caret moves alone need to update the popup.
@MainActor @Observable
final class SuggestionState {
  var index = 0
  var results = FileSearch.Results()
  var selectionRevision = 0
  var marked = false
  @ObservationIgnored var pending: (key: ComposerKey, text: String, cursor: Int, cwd: String)?
}

struct ComposerSuggestions: View {
  let model: AppModel
  let cwd: String
  let text: String
  let commands: [SessionChoice]
  /// The agent will work on another device, where `cwd`'s files may be missing or different.
  var elsewhere = false
  let editor: ComposerEditorSync
  let focused: Bool
  let apply: (String) -> Void
  let resumeKey: (ComposerKey) -> Bool

  private var state: SuggestionState { editor.suggestions }
  private var cursor: Int {
    _ = state.selectionRevision
    return editor.cursor(in: text)
  }

  private var slashMatches: [SessionChoice] {
    guard text.hasPrefix("/"), !text.contains(where: { $0 == " " || $0 == "\n" || $0 == "\t" }) else { return [] }
    return SlashCommands.matches(commands, query: String(text.dropFirst()))
  }

  private var mentionQuery: (range: NSRange, query: String)? {
    // A chat on a device has its files there; none here are its project's.
    elsewhere || RemoteAnchor.isAnchor(cwd) ? nil : Mentions.active(in: text, cursor: cursor)
  }

  private var fileSearch: FileSearch? {
    guard let query = mentionQuery?.query, !query.isEmpty else { return nil }
    return FileSearch(cwd: cwd, paths: model.fileIndex[cwd] ?? [], query: query, limit: 8)
  }

  private var fileMatches: [String] {
    if mentionQuery?.query == "" { return Array((model.fileIndex[cwd] ?? []).prefix(8)) }
    return state.results.matches(for: fileSearch).map(\.path)
  }

  private var awaitingMention: Bool {
    guard mentionQuery != nil else { return false }
    // A failed listing leaves the index nil for good; waiting on it would swallow Enter and Tab.
    if mentionError != nil { return false }
    return model.fileIndex[cwd] == nil || !state.results.answers(fileSearch)
  }

  /// `git ls-files` failed, so the list is missing, not empty.
  private var mentionError: String? {
    guard mentionQuery != nil, model.fileIndex[cwd] == nil else { return nil }
    return model.fileIndexErrors[cwd]
  }

  var body: some View {
    @Bindable var state = self.state
    // A saved draft in another pane can also end in a mention. Only the active editor
    // presents suggestions. A key arriving before focus propagates still uses handle(_:).
    let active = focused && !state.marked
    VStack(spacing: 0) {
      if active && !slashMatches.isEmpty {
        slashPopup
      } else if active && !fileMatches.isEmpty {
        mentionPopup
      } else if active, let failure = mentionError {
        popup("Files") {
          Text(failure)
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .fileSearch(active ? fileSearch : nil, results: $state.results)
    .task(id: active && mentionQuery != nil ? cwd : nil) {
      guard active, mentionQuery != nil else { return }
      await model.freshenFileIndex(for: cwd)
    }
    .onChange(of: active ? fileMatches : []) { old, new in
      // Files that came or went meanwhile must not move the selection to another one.
      guard state.index > 0, slashMatches.isEmpty else { return }
      state.index = old.indices.contains(state.index) ? new.firstIndex(of: old[state.index]) ?? 0 : 0
    }
    .onChange(of: text) {
      if state.pending?.text != text { state.pending = nil }
      if state.index != 0 { state.index = 0 }
    }
    .onChange(of: focused) { if !focused { state.pending = nil } }
    .onChange(of: awaitingMention) { _, waiting in
      guard !waiting, let pending = state.pending else { return }
      state.pending = nil
      guard !composing, ComposerText.matches(pending.text, text), pending.cursor == cursor, pending.cwd == cwd,
        let view = editor.textView, let window = view.window, window.isKeyWindow,
        window.firstResponder === view, view.canReceiveInput else { return }
      if !resumeKey(pending.key), pending.key == .tab { window.selectNextKeyView(nil) }
    }
  }

  func handle(_ key: ComposerKey) -> Bool {
    switch key {
    case .enter, .tab:
      if awaitingMention {
        state.pending = (key, text, cursor, cwd)
        return true
      }
      let commands = slashMatches
      if commands.isEmpty {
        let files = fileMatches
        guard !files.isEmpty else { return false }
        completeMention(files[min(state.index, files.count - 1)])
      } else {
        completeSlash(commands[min(state.index, commands.count - 1)])
      }
    case .escape:
      state.pending = nil
      if !slashMatches.isEmpty { apply("") }
      else if !fileMatches.isEmpty || awaitingMention { completeMention(nil) }
      else { return false }
    case .up, .down:
      let commands = slashMatches.count
      let count = commands > 0 ? commands : fileMatches.count
      guard count > 0 else { return false }
      state.index = min(count - 1, max(0, state.index + (key == .up ? -1 : 1)))
    default: return false
    }
    return true
  }

  private var composing: Bool { editor.textView?.hasMarkedText() == true }

  /// A click can hit a row from before the most recent keystroke or while an input method
  /// owns the caret. Only replace text if the row still belongs to the current draft.
  private var canComplete: Bool {
    !composing && editor.textView?.canReceiveInput == true && ComposerText.matches(editor.buffer, text)
  }

  private func completeSlash(_ command: SessionChoice) {
    guard canComplete else { return }
    apply("/" + command.name.trimmingPrefix("/") + " ")
  }

  func completeMention(_ path: String?) {
    guard canComplete, let change = Mentions.replacing(in: text, cursor: cursor, with: path) else { return }
    // Completing an already complete path changes only the selection: no binding change follows.
    if ComposerText.matches(change.text, text), let view = editor.textView, ComposerText.matches(view.string, text) {
      view.setSelectedRange(NSRange(location: change.cursor, length: 0))
      return
    }
    editor.completion = change
    apply(change.text)
  }

  private static let slashRow: CGFloat = 25
  private static let slashRowsShown = 8

  private var slashPopup: some View {
    let matches = slashMatches
    let scrolls = matches.count > Self.slashRowsShown
    return popup("Commands", count: scrolls ? "\(min(state.index, matches.count - 1) + 1) of \(matches.count)" : nil) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 1) {
            ForEach(Array(matches.enumerated()), id: \.offset) { i, c in slashRow(i, c) }
          }
        }
        .scrollDisabled(!scrolls)
        .frame(height: CGFloat(min(matches.count, Self.slashRowsShown)) * (Self.slashRow + 1) - 1)
        .onChange(of: state.index) { _, i in proxy.scrollTo(i) }
        .onChange(of: text) { proxy.scrollTo(0) }
      }
    }
  }

  private func slashRow(_ i: Int, _ c: SessionChoice) -> some View {
    popupRow(i, onTap: { completeSlash(c) }) {
      HStack(spacing: 8) {
        Text("/" + c.name.trimmingPrefix("/"))
          .font(Theme.mono(12, .medium))
          .foregroundStyle(i == state.index ? Theme.accent : Theme.text)
          .lineLimit(1)
        if let d = c.detail {
          Text(d).font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
        }
        Spacer()
      }
      .frame(height: Self.slashRow - 10)
    }
  }

  private var mentionPopup: some View {
    popup("Files") {
      ForEach(Array(fileMatches.enumerated()), id: \.element) { i, path in
        let name = (path as NSString).lastPathComponent
        let dir = (path as NSString).deletingLastPathComponent
        popupRow(i, onTap: { completeMention(path) }) {
          HStack(spacing: 7) {
            Image(systemName: FileIcon.symbol(for: path))
              .font(.system(size: 11))
              .foregroundStyle(FileIcon.color(for: path))
              .frame(width: 14)
            Text(name)
              .font(Theme.ui(12, .medium))
              .foregroundStyle(Theme.text)
              .lineLimit(1)
            if !dir.isEmpty {
              Text(dir)
                .font(Theme.mono(10.5))
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1).truncationMode(.head)
            }
            Spacer()
          }
        }
      }
    }
  }

  private func popup(_ title: String, count: String? = nil, @ViewBuilder rows: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      HStack {
        SectionLabel(title)
        Spacer()
        if let count {
          Text(count).font(Theme.mono(10)).monospacedDigit().foregroundStyle(Theme.textFaint)
        }
        KeyHint("⇥")
      }
      .padding(.horizontal, 10).padding(.top, 5).padding(.bottom, 3)
      rows()
    }
    .padding(4)
    .themedSurface(.popover, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.borderStrong, lineWidth: 1))
    .shadow(color: Theme.floatShadow(0.35), radius: 12, y: 4)
    .padding(.bottom, 6)
  }

  private func popupRow(_ i: Int, onTap: @escaping () -> Void, @ViewBuilder content: () -> some View) -> some View {
    content()
      .padding(.horizontal, 10).padding(.vertical, 5)
      .background(
        i == state.index ? Theme.selected : .clear,
        in: RoundedRectangle(cornerRadius: Theme.corner(5))
      )
      .contentShape(Rectangle())
      .onTapGesture(perform: onTap)
  }
}
