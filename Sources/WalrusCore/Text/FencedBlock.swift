import Foundation

/// Ramble and Status use fenced JSON at the end of replies across agents without custom tools.
package enum FencedBlock {
  /// Prefer earlier tags, then the last complete accepted block. Ignore incomplete streaming blocks.
  package static func last(
    in reply: String, tags: [String], accept: (_ tag: String, _ body: String) -> Bool = { _, _ in true }
  ) -> (range: Range<String.Index>, body: String)? {
    for tag in tags {
      var searchEnd = reply.endIndex
      while let open = reply.range(of: "```\(tag)", options: .backwards, range: reply.startIndex..<searchEnd) {
        searchEnd = open.lowerBound
        guard let lineEnd = reply[open.upperBound...].firstIndex(of: "\n") else { continue }
        // The language tag must end the fence line ("```json5" is not "```json").
        guard reply[open.upperBound..<lineEnd].trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        guard let close = reply.range(of: "\n```", range: lineEnd..<reply.endIndex) else { continue }
        // An empty block closes right after the fence line; slicing past it would trap.
        let bodyStart = reply.index(after: lineEnd)
        let body = bodyStart < close.lowerBound ? String(reply[bodyStart..<close.lowerBound]) : ""
        if !accept(tag, body) { continue }
        return (open.lowerBound..<close.upperBound, body)
      }
    }
    return nil
  }
}
