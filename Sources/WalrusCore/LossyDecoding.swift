import Foundation

/// Tolerant decoding for `state.json`. One wrongly typed value used to fail the whole file, and
/// `Store.load()` then started empty. These helpers drop only the smallest piece that can't be
/// read (a field, or one element of a collection), say so on stderr, and count it so the store
/// can keep a backup copy of the original file for recovery.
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

/// Decodes to nothing for any value, which is what advances an unkeyed container past an
/// element that failed to decode (a failed `decode` leaves the index where it was).
struct SkippedElement: Decodable {
  init(from decoder: Decoder) throws {}
}

/// Decodes an element or dictionary value to nil instead of failing its container, quietly
/// (for caches, user defaults and optional layout maps that repair themselves).
struct LenientValue<Value: Decodable>: Decodable {
  let value: Value?
  init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

extension KeyedDecodingContainer {
  /// A non-essential field: a missing key is nil, and so is a value of the wrong type, which
  /// is logged instead of failing the enclosing record.
  func lenient<Value: Decodable>(
    _ type: Value.Type, forKey key: Key, in owner: String, decoder: Decoder
  ) -> Value? {
    guard contains(key) else { return nil }
    do { return try decodeIfPresent(type, forKey: key) } catch {
      DecodeLosses.note("\(owner).\(key.stringValue)", error, in: decoder)
      return nil
    }
  }

  /// An array decoded element by element, so one unreadable element is dropped (and logged)
  /// instead of failing the whole collection. A missing key gives nil; a value that is not
  /// an array at all is dropped as one field.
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
