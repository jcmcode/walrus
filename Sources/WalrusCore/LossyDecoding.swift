import Foundation

/// Drop only unreadable fields or elements. Log to stderr and count losses so Store can back up the
/// original state.json.
package enum DecodeLosses {
  /// Set in `JSONDecoder.userInfo` to learn whether a decode dropped anything.
  package static let collectorKey = CodingUserInfoKey(rawValue: "walrus.decodeLosses")!

  /// A reference type, because `userInfo` is copied into every nested decoder.
  package final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var notes: [String] = []
    package init() {}
    func add(_ note: String) { lock.withLock { notes.append(note) } }
    package var count: Int { lock.withLock { notes.count } }
  }

  /// Logs one dropped value and tells the collector, when the caller supplied one.
  package static func note(_ what: String, _ error: Error?, in decoder: Decoder) {
    let reason = error.map { ": \($0.localizedDescription)" } ?? ""
    NSLog("walrus: state decode dropped %@%@", what, reason)
    (decoder.userInfo[collectorKey] as? Collector)?.add(what)
  }
}

/// A failed decode leaves the index unchanged. Consume any value to advance past it.
struct SkippedElement: Decodable {
  init(from decoder: Decoder) throws {}
}

/// Silently drop malformed entries only in self-repairing caches, defaults and layout maps.
struct LenientValue<Value: Decodable>: Decodable {
  let value: Value?
  init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

extension KeyedDecodingContainer {
  /// Missing values yield nil. Log type errors without losing the enclosing record.
  func lenient<Value: Decodable>(
    _ type: Value.Type, forKey key: Key, in owner: String, decoder: Decoder
  ) -> Value? {
    guard contains(key) else { return nil }
    do { return try decodeIfPresent(type, forKey: key) } catch {
      DecodeLosses.note("\(owner).\(key.stringValue)", error, in: decoder)
      return nil
    }
  }

  /// Log and skip malformed elements individually. Missing arrays yield nil and nonarrays count as
  /// one dropped field.
  func lossyArray<Element: Decodable>(
    _ type: Element.Type, forKey key: Key, in owner: String, decoder: Decoder
  ) -> [Element]? {
    guard contains(key), (try? decodeNil(forKey: key)) == false else { return nil }
    var list: UnkeyedDecodingContainer
    do { list = try nestedUnkeyedContainer(forKey: key) } catch {
      DecodeLosses.note("\(owner).\(key.stringValue)", error, in: decoder)
      return nil
    }
    var result: [Element] = []
    while !list.isAtEnd {
      let index = list.currentIndex
      do { result.append(try list.decode(Element.self)) } catch {
        DecodeLosses.note("\(owner).\(key.stringValue)[\(index)]", error, in: decoder)
        if (try? list.decode(SkippedElement.self)) == nil { break }
      }
    }
    return result
  }
}
