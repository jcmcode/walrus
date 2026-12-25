import Foundation

/// A transcript's JSON, coded a row at a time in parallel: long chats reach tens of megabytes,
/// nearly all of it tool output. Whatever doesn't fit that (deep nesting, damage, an odd layout)
/// is left to one call for the whole array, which decides what is valid.
enum TranscriptRows {
  /// The threads that share the work have small stacks, and coding recurses with the nesting. An
  /// ordinary row is about 6 deep, and each subagent inside another adds 4.
  private static let maxDepth = 32
  /// Rows decoded at a time, so a file of many tiny rows can't ask for memory for all of them.
  private static let batch = 256

  /// The bytes `encoder` makes of the whole array.
  static func encode(_ items: [ChatItem], with encoder: JSONEncoder) throws -> Data {
    guard !nests(items, deeperThan: maxDepth / 4 - 2),
      let rows = concurrentMap(items, { try encoder.encode($0) }) else {
      return try onLargeStack { try encoder.encode(items) }
    }
    var data = Data(capacity: rows.reduce(2) { $0 + $1.count + 1 })
    data.append(UInt8(ascii: "["))
    for (i, row) in rows.enumerated() {
      if i > 0 { data.append(UInt8(ascii: ",")) }
      data.append(row)
    }
    data.append(UInt8(ascii: "]"))
    return data
  }

  static func decode(_ data: Data, with decoder: JSONDecoder) throws -> [ChatItem] {
    try decodeRows(data, with: decoder) ?? onLargeStack { try decoder.decode([ChatItem].self, from: data) }
  }

  /// Nil unless `data` is a plain array of rows that all decode.
  private static func decodeRows(_ data: Data, with decoder: JSONDecoder) -> [ChatItem]? {
    data.withUnsafeBytes { bytes in
      var scanner = Scanner(bytes: bytes)
      guard scanner.take("[") else { return nil }
      var items: [ChatItem] = []
      var more = true
      while more {
        var rows: [Range<Int>] = []
        while more, rows.count < batch {
          guard let row = scanner.object(maxDepth: maxDepth) else { return nil }
          rows.append(row)
          more = scanner.take(",")
        }
        guard let decoded = concurrentMap(rows, {
          try decoder.decode(ChatItem.self, from: data[data.startIndex + $0.lowerBound..<data.startIndex + $0.upperBound])
        }) else { return nil }
        items += decoded
      }
      return scanner.take("]") && scanner.isAtEnd ? items : nil
    }
  }

  private static func nests(_ items: [ChatItem], deeperThan levels: Int) -> Bool {
    items.contains { item in
      guard let children = item.tool?.subagent?.children, !children.isEmpty else { return false }
      return levels == 0 || nests(children, deeperThan: levels - 1)
    }
  }

  /// Nil when any of them throws.
  private static func concurrentMap<In, Out>(_ input: [In], _ transform: (In) throws -> Out) -> [Out]? {
    var results = [Out?](repeating: nil, count: input.count)
    results.withUnsafeMutableBufferPointer { buffer in
      nonisolated(unsafe) let slots = buffer
      DispatchQueue.concurrentPerform(iterations: input.count) { slots[$0] = try? transform(input[$0]) }
    }
    let done = results.compactMap { $0 }
    return done.count == input.count ? done : nil
  }

  /// As much stack as the main thread has. A dispatch queue's thread, where transcripts are saved
  /// and loaded, overflows within a few dozen nested subagents.
  private static func onLargeStack<Out>(_ body: @escaping () throws -> Out) throws -> Out {
    var result: Result<Out, Error>?
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
      result = Result(catching: body)
      done.signal()
    }
    thread.stackSize = 8 << 20
    thread.qualityOfService = .userInitiated
    thread.start()
    done.wait()
    return try result!.get()
  }

  /// Finds where rows start and end. The decoder checks what is in them.
  private struct Scanner {
    let bytes: UnsafeRawBufferPointer
    private var i = 0

    init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    var isAtEnd: Bool {
      mutating get {
        while i < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[i]) { i += 1 }
        return i == bytes.count
      }
    }

    mutating func take(_ c: Unicode.Scalar) -> Bool {
      guard !isAtEnd, bytes[i] == UInt8(ascii: c) else { return false }
      i += 1
      return true
    }

    mutating func object(maxDepth: Int) -> Range<Int>? {
      guard take("{") else { return nil }
      let start = i - 1
      var depth = 1
      while i < bytes.count {
        let byte = bytes[i]
        i += 1
        switch byte {
        case UInt8(ascii: "\""): guard skipString() else { return nil }
        case UInt8(ascii: "{"), UInt8(ascii: "["):
          depth += 1
          if depth > maxDepth { return nil }
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
          depth -= 1
          if depth == 0 { return start..<i }
        // On its own, a row starting with `{` and a zero byte would be read as UTF-16.
        case 0: return nil
        default: break
        }
      }
      return nil
    }

    /// Past the closing quote. Most bytes are in strings, so it goes from quote to quote.
    private mutating func skipString() -> Bool {
      while i < bytes.count, let quote = memchr(bytes.baseAddress! + i, 0x22, bytes.count - i) {
        let at = bytes.baseAddress!.distance(to: UnsafeRawPointer(quote))
        var escapes = at
        while escapes > i, bytes[escapes - 1] == UInt8(ascii: "\\") { escapes -= 1 }
        i = at + 1
        if (at - escapes).isMultiple(of: 2) { return true }
      }
      return false
    }
  }
}
