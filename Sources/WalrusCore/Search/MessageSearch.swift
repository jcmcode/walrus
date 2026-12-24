import Foundation

/// Finds what was said in any chat, for the command palette. Matches the way Find does
/// (`TranscriptSearch`), so a result picked here is one the find bar can show, but only in
/// prompts, replies, errors and notes: tool output is 200 times larger and rarely what
/// someone remembers.
package enum MessageSearch {
  /// A chat the results may name, and where picking it leads.
  package struct Chat: Equatable, Sendable {
    package let id: UUID
    /// The chat whose pane shows it: itself, or the top-level chat of a subagent.
    package let root: UUID
    /// In the project on screen, whose chats come first.
    package let current: Bool
    /// It or a chat above it is archived.
    package let archived: Bool

    package init(id: UUID, root: UUID, current: Bool, archived: Bool) {
      self.id = id
      self.root = root
      self.current = current
      self.archived = archived
    }
  }

  package struct Hit: Equatable, Sendable {
    package let chat: Chat
    /// `ChatItem.id` of the best match.
    package let item: String
    package let date: Date
    package let snippet: String
    /// Where the match is in `snippet`.
    package let match: NSRange
    /// Messages in the chat that match.
    package let count: Int

    /// The same message for a query typed on to, if its snippet still shows it.
    func matching(_ query: String) -> Hit? {
      guard let match = range(of: line(query), in: snippet) else { return nil }
      return Hit(chat: chat, item: item, date: date, snippet: snippet, match: match, count: count)
    }
  }

  /// One searchable message.
  struct Message: Equatable, Sendable {
    let item: String
    let date: Date
    let text: String
  }

  /// Every chat whose messages may be shown. Hidden helpers are left out, and so is whatever
  /// ran under one.
  package static func chats(in threads: [ThreadInfo], project: UUID?) -> [Chat] {
    let byID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return byID.values.compactMap { thread in
      var root = thread
      var hidden = thread.isHidden
      var archived = thread.archived
      var seen: Set<UUID> = [thread.id]
      while let id = root.parentThreadID, let parent = byID[id], seen.insert(id).inserted {
        root = parent
        hidden = hidden || parent.isHidden
        archived = archived || parent.archived
      }
      guard !hidden else { return nil }
      return Chat(id: thread.id, root: root.id, current: thread.projectID == project, archived: archived)
    }
  }

  static func searches(_ kind: ChatItem.Kind) -> Bool {
    switch kind {
    case .user, .assistant, .error, .info: true
    case .thought, .tool, .plan: false
    }
  }

  /// Three characters, or two in a script that writes whole words with that many.
  package static func isSearchable(_ query: String) -> Bool {
    let scalars = fold(query).unicodeScalars
    if scalars.count >= 3 { return true }
    return scalars.count == 2 && scalars.allSatisfy {
      switch $0.value {
      case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x3FFFF: true
      default: false
      }
    }
  }

  /// Text as the index compares it, code point by code point.
  static func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).precomposedStringWithCanonicalMapping
  }

  /// `live` holds the messages of open chats, which may not be saved yet; they stand in for
  /// what the index has for those chats. `shouldStop` is polled so a superseded search ends.
  package static func hits(
    _ query: String, chats: [Chat], index: MessageIndex?, live: [UUID: [ChatItem]] = [:], limit: Int = 8,
    shouldStop: () -> Bool = { false }
  ) -> [Hit] {
    guard isSearchable(query) else { return [] }
    struct Found {
      let chat: Chat
      let count: Int
      let newest: Date
      var messages: [Message] = []
      var saved: [Int] = []
    }
    let indexed = index?.matches(query) ?? [:]
    var found: [Found] = []
    for chat in chats {
      if shouldStop() { return [] }
      if let items = live[chat.id], !items.isEmpty {
        let messages = items.reversed().lazy
          .filter { searches($0.kind) && range(of: query, in: $0.text) != nil }
          .map { Message(item: $0.id, date: $0.date, text: $0.text) }
        let all = Array(messages)
        guard let newest = all.map(\.date).max() else { continue }
        found.append(Found(chat: chat, count: all.count, newest: newest, messages: all))
      } else if let rows = indexed[chat.id], let newest = rows.map(\.date).max() {
        found.append(Found(chat: chat, count: rows.count, newest: newest, saved: rows.map(\.id)))
      }
    }
    found.sort {
      if $0.chat.current != $1.chat.current { return $0.chat.current }
      if $0.newest != $1.newest { return $0.newest > $1.newest }
      return $0.chat.id.uuidString < $1.chat.id.uuidString
    }
    var hits: [Hit] = []
    for candidate in found where hits.count < limit {
      if shouldStop() { return [] }
      // A common word can match hundreds of messages; the best of the latest few will do.
      let messages = candidate.messages.isEmpty
        ? index?.messages(Array(candidate.saved.prefix(40))) ?? [] : candidate.messages
      guard let (message, range) = best(query, in: messages) else { continue }
      let (snippet, match) = snippet(message.text, around: range)
      hits.append(Hit(
        chat: candidate.chat, item: message.item, date: message.date, snippet: snippet, match: match,
        count: candidate.count))
    }
    return hits
  }

  /// The latest message with the query as a word of its own, else the latest with it at all.
  /// `messages` come newest first.
  private static func best(_ query: String, in messages: [Message]) -> (Message, NSRange)? {
    var partial: (Message, NSRange)?
    for message in messages {
      let text = message.text as NSString
      var from = 0
      while let found = range(of: query, in: text, from: from) {
        if isWord(found, in: text) { return (message, found) }
        if partial == nil { partial = (message, found) }
        from = found.location + max(1, found.length)
      }
    }
    return partial
  }

  private static func isWord(_ range: NSRange, in text: NSString) -> Bool {
    // Whole characters: a letter can take two UTF-16 units, or carry its accent separately.
    func letter(_ i: Int) -> Bool {
      guard i >= 0, i < text.length else { return false }
      let character = text.substring(with: text.rangeOfComposedCharacterSequence(at: i))
      return character.unicodeScalars.first.map(CharacterSet.alphanumerics.contains) ?? false
    }
    return !letter(range.location - 1) && !letter(range.location + range.length)
  }

  /// Where the query first is, by the find bar's rules.
  package static func range(of query: String, in text: String) -> NSRange? {
    range(of: query, in: text as NSString, from: 0)
  }

  private static func range(of query: String, in text: NSString, from: Int) -> NSRange? {
    guard from < text.length else { return nil }
    let found = text.range(
      of: query, options: [.caseInsensitive, .diacriticInsensitive],
      range: NSRange(location: from, length: text.length - from))
    return found.location == NSNotFound ? nil : found
  }

  /// Whitespace as a snippet has it.
  static func line(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// Markdown that only styles the text: code ticks, `**` around words (not in a glob or a
  /// power), and what opens a heading, quote or list item.
  private static let marks = try! NSRegularExpression(
    pattern: #"`+|(?<![/*])\*\*(?![/*])(?<!\w\*\*(?=\w))|^[ \t]*(?:#{1,6}|[-*+>])[ \t]+"#, options: .anchorsMatchLines)

  /// One line around the match, which starts near the front so a narrow row still shows it.
  static func snippet(_ text: String, around match: NSRange, lead: Int = 32, length: Int = 160) -> (String, NSRange) {
    let text = text as NSString
    var start = max(0, match.location - lead)
    // Start at a word, if one starts before the match.
    if start > 0 {
      let space = text.rangeOfCharacter(
        from: .whitespacesAndNewlines, range: NSRange(location: start, length: match.location - start))
      if space.location != NSNotFound { start = space.location + space.length }
    }
    // Long enough for the whole of a long query, and never through the middle of an emoji.
    let end = min(text.length, max(start + length, match.location + match.length))
    let whole = start < end
      ? text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
      : NSRange(location: start, length: 0)
    func plain(_ from: Int, _ to: Int) -> String {
      let part = NSRange(location: from, length: max(0, to - from))
      var out = ""
      var next = from
      // Transparent bounds: what is a mark depends on the characters around it.
      for mark in marks.matches(
        in: text as String, options: [.withTransparentBounds, .withoutAnchoringBounds], range: part
      ) {
        out += text.substring(with: NSRange(location: next, length: mark.range.location - next))
        next = mark.range.location + mark.range.length
      }
      return out + text.substring(with: NSRange(location: next, length: to - next))
    }
    // The match itself keeps its marks: they were typed.
    let matchEnd = match.location + match.length
    let before = plain(whole.location, match.location)
    let after = plain(matchEnd, whole.location + whole.length)
    let found = line(text.substring(with: match))
    var head = line(before)
    if before.last?.isWhitespace == true || text.substring(with: match).first?.isWhitespace == true, !head.isEmpty {
      head += " "
    }
    if whole.location > 0 { head = "…" + head }
    var tail = line(after)
    if after.first?.isWhitespace == true || text.substring(with: match).last?.isWhitespace == true, !tail.isEmpty {
      tail = " " + tail
    }
    if whole.location + whole.length < text.length { tail += "…" }
    return (head + found + tail, NSRange(location: (head as NSString).length, length: (found as NSString).length))
  }
}
