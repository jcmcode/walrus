import SwiftUI
import WalrusCore

/// An edit already invalidates the composer through its text binding. Only caret
/// moves without an edit need to invalidate the popup separately.
@MainActor @Observable
final class SuggestionState {
  var index = 0
  var results = FileSearch.Results()
  var selectionRevision = 0
  @ObservationIgnored var pending: (key: ComposerKey, text: String, cursor: Int, cwd: String)?
}

/// Both composers use the same editor, completion keys and asynchronous file index.
struct ComposerSuggestions: View {
  let model: AppModel
  let cwd: String
  let text: String
  let commands: [SessionChoice]
  /// The agent will work on another device, where the files of `cwd` may be missing or different.
  var elsewhere = false
  let editor: ComposerEditorSync
  let focused: Bool
  let apply: (String) -> Void
  let resumeKey: (ComposerKey) -> Bool

  private var state: SuggestionState { editor.suggestions }
  private var popupIndex: Int { state.index }
  private var cursor: Int {
    _ = state.selectionRevision
    return editor.cursor(in: text)
  }

  /// Commands matching the "/query" being typed.
  private var slashMatches: [SessionChoice] {
    guard text.hasPrefix("/"), !text.contains(where: { $0 == " " || $0 == "\n" || $0 == "\t" }) else { return [] }
    let q = text.dropFirst().lowercased()
    return commands.filter {
      q.isEmpty || $0.name.lowercased().trimmingPrefix("/").contains(q)
    }
  }

  private var mentionQuery: (range: NSRange, query: String)? {
    // The files of a chat on a device are there, and none here are its project's.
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

  private var hasPopup: Bool { !slashMatches.isEmpty || !fileMatches.isEmpty }

  private var awaitingMention: Bool {
    guard mentionQuery != nil else { return false }
    // A failed listing leaves the index nil for good; waiting on it would swallow Enter and Tab.
    if mentionError != nil { return false }
    return model.fileIndex[cwd] == nil || fileSearch != state.results.request
  }

  /// Why `@` has nothing to offer: `git ls-files` failed, so the list is missing, not empty.
  private var mentionError: String? {
    guard mentionQuery != nil, model.fileIndex[cwd] == nil else { return nil }
    return model.fileIndexErrors[cwd]
  }
  private var popupCount: Int { !slashMatches.isEmpty ? min(slashMatches.count, 8) : fileMatches.count }

  var body: some View {
    @Bindable var state = self.state
    VStack(spacing: 0) {
      if !slashMatches.isEmpty {
        slashPopup
      } else if !fileMatches.isEmpty {
        mentionPopup
      } else if let failure = mentionError {
        popup("Files") {
          Text(failure)
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .fileSearch(fileSearch, results: $state.results)
    .task(id: mentionQuery == nil ? nil : cwd) {
      guard mentionQuery != nil, model.fileIndex[cwd] == nil else { return }
      _ = await model.loadFileIndex(for: cwd)
    }
    .onChange(of: text) {
      if state.pending?.text != text { state.pending = nil }
      if state.index != 0 { state.index = 0 }
    }
    .onChange(of: focused) { if !focused { state.pending = nil } }
    .onChange(of: awaitingMention) { _, waiting in
      guard !waiting, let pending = state.pending else { return }
      state.pending = nil
      guard focused, !composing, pending.text == text, pending.cursor == cursor, pending.cwd == cwd else { return }
      if !resumeKey(pending.key), pending.key == .tab { NSApp.keyWindow?.selectNextKeyView(nil) }
    }
  }

  func handle(_ key: ComposerKey) -> Bool {
    switch key {
    case .enter, .tab:
      if awaitingMention {
        state.pending = (key, text, cursor, cwd)
        return true
      }
      if !slashMatches.isEmpty {
        completeSlash(slashMatches[min(popupIndex, slashMatches.count - 1)])
      } else if !fileMatches.isEmpty {
        completeMention(fileMatches[min(popupIndex, fileMatches.count - 1)])
      } else { return false }
    case .escape:
      state.pending = nil
      if !slashMatches.isEmpty { apply("") }
      else if !fileMatches.isEmpty || awaitingMention { completeMention(nil) }
      else { return false }
    case .up, .down:
      guard hasPopup else { return false }
      state.index = min(popupCount - 1, max(0, popupIndex + (key == .up ? -1 : 1)))
    default: return false
    }
    return true
  }

  /// Popup clicks bypass the editor's keyDown guard. Leave both the draft
  /// and the selection to the input method until it commits or cancels.
  private var composing: Bool { editor.textView?.hasMarkedText() == true }

  private func completeSlash(_ command: SessionChoice) {
    guard !composing else { return }
    apply("/" + command.name.trimmingPrefix("/") + " ")
  }

  func completeMention(_ path: String?) {
    guard !composing, let change = Mentions.replacing(in: text, cursor: cursor, with: path) else { return }
    // Accepting an already complete path before a space changes only the
    // selection. No text binding change will trigger an editor update.
    if change.text == text, let view = editor.textView, view.string == text {
      view.setSelectedRange(NSRange(location: change.cursor, length: 0))
      return
    }
    editor.completion = change
    apply(change.text)
  }

  private var slashPopup: some View {
    popup("Commands") {
      ForEach(Array(slashMatches.prefix(8).enumerated()), id: \.element.id) { i, c in
        popupRow(i, onTap: { completeSlash(c) }) {
          HStack(spacing: 8) {
            Text("/" + c.name.trimmingPrefix("/"))
              .font(Theme.mono(12, .medium))
              .foregroundStyle(i == popupIndex ? Theme.accent : Theme.text)
            if let d = c.detail {
              Text(d).font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
            }
            Spacer()
          }
        }
      }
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

  /// The floating completion list above the editor, shared by `/` commands and `@` files.
  private func popup(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      HStack {
        SectionLabel(title)
        Spacer()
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
        i == popupIndex ? Theme.selected : .clear,
        in: RoundedRectangle(cornerRadius: Theme.corner(5))
      )
      .contentShape(Rectangle())
      .onTapGesture(perform: onTap)
  }
}

extension String {
  fileprivate func trimmingPrefix(_ p: String) -> String {
    hasPrefix(p) ? String(dropFirst(p.count)) : self
  }
}
