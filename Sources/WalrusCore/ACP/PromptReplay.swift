import CryptoKit
import Foundation

/// A transcript keeps the user's attachment chips. An ACP replay may instead contain
/// their inline text, images or links. Only complete renderings of the prepared request
/// are evidence for a dispatch interrupted by a crash.
package enum PromptReplay {
  static func digest(_ text: String) -> Data {
    Data(SHA256.hash(data: Data(text.utf8)))
  }

  package static func digests(_ blocks: [JSON], agentName: String? = nil) -> [Data] {
    let parts = blocks.map { TranscriptReducer.text(of: $0) }
    // Separate ACP chunks concatenate in the reducer. A flattened prompt can instead
    // put newlines between its blocks. Whitespace inside each block is significant.
    let claude = agentName == "@agentclientprotocol/claude-agent-acp"
    guard claude || agentName == "@agentclientprotocol/codex-acp" else {
      let joined = digest(parts.joined())
      return parts.count > 1 ? [joined, digest(parts.joined(separator: "\n"))] : [joined]
    }

    // Both adapters also replay file references as Markdown mentions. Claude appends all
    // embedded contexts after the references, while Codex keeps each with its reference.
    var body = "", contexts = ""
    for (block, part) in zip(blocks, parts) {
      if let uri = block["resource"]?["uri"]?.string ?? block["uri"]?.string {
        let basename = uri.components(separatedBy: "/").last ?? uri
        let name = claude ? basename : block["name"]?.string ?? basename
        body += "[@\(name)](\(uri))"
        if let text = block["resource"]?["text"]?.string {
          let context = "\n<context ref=\"\(uri)\">\n\(text)\n</context>"
          if claude { contexts += context } else { body += context }
        }
      } else if !claude, block["type"]?.string == "image", let data = block["data"]?.string,
        let mime = block["mimeType"]?.string {
        body += "[@image](data:\(mime);base64,\(data))"
      } else {
        body += part
      }
    }
    // Known adapters preserve mentions in the text they replay. A bare resource,
    // link or image placeholder can also be an unrelated prompt typed in the TUI.
    return [digest(body + contexts)]
  }

  /// Legacy transcripts have no fingerprint. Links and inline image placeholders can
  /// still be reconstructed from metadata alone. Embedded file bytes cannot.
  private static func legacyBlocks(_ turn: ChatItem, attachments: [Attachment]) -> [[JSON]] {
    let linked = PromptBuilder.blocks(text: turn.text, attachments: attachments, caps: PromptCapabilities())
    let inline: [JSON] = attachments.map { $0.kind == .image ? ["type": "image"] : PromptBuilder.link($0) }
    let caption: [JSON] = turn.text.isEmpty ? [] : [["type": "text", "text": .string(turn.text)]]
    return [linked, caption + inline]
  }

  static func legacyDigests(_ turn: ChatItem, attachments: [Attachment]) -> [Data] {
    legacyBlocks(turn, attachments: attachments).flatMap { digests($0) }
  }

  /// Only for an already delivered legacy turn whose reply also matches at this position.
  /// An embedded file erased its own name, but the blocks before it are still recognizable.
  static func matchesLegacyEmbedded(_ turn: ChatItem, text: String) -> Bool {
    guard turn.promptDigests == nil, let files = turn.attachments,
      let firstFile = files.firstIndex(where: { $0.kind == .file }) else { return false }
    if firstFile == 0 {
      // A caption followed by prose could be an unrelated TUI prompt. Require its
      // own line or the adapter's mention and context for this file. Without a
      // caption the matching reply at the expected position is all an old cache has.
      if turn.text.isEmpty { return true }
      let uri = URL(fileURLWithPath: files[0].path).absoluteString
      return text.hasPrefix(turn.text + "\n") || (text.hasPrefix(turn.text + "[@")
        && text.contains("\n<context ref=\"\(uri)\">\n"))
    }
    return legacyBlocks(turn, attachments: files).contains { blocks in
      let lead = blocks.dropLast(files.count - firstFile).map { TranscriptReducer.text(of: $0) }
      return [lead.joined(), lead.joined(separator: "\n")].contains { prefix in
        text.hasPrefix(prefix) && text != prefix
      }
    }
  }
}
