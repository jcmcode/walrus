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
    var hashes = [digest(parts.joined())]
    if parts.count > 1 { hashes.append(digest(parts.joined(separator: "\n"))) }
    let claude = agentName == "@agentclientprotocol/claude-agent-acp"
    guard claude || agentName == "@agentclientprotocol/codex-acp" else { return hashes }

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
    let adapted = digest(body + contexts)
    if !hashes.contains(adapted) { hashes.append(adapted) }
    return hashes
  }

  /// Legacy transcripts have no fingerprint. Links and inline image placeholders can
  /// still be reconstructed from metadata alone. Embedded file bytes cannot.
  static func legacyDigests(_ turn: ChatItem, attachments: [Attachment]) -> [Data] {
    let linked = PromptBuilder.blocks(text: turn.text, attachments: attachments, caps: PromptCapabilities())
    let inline: [JSON] = attachments.map { $0.kind == .image ? ["type": "image"] : PromptBuilder.link($0) }
    let caption: [JSON] = turn.text.isEmpty ? [] : [["type": "text", "text": .string(turn.text)]]
    return digests(linked) + digests(caption + inline)
  }
}
