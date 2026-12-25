import Foundation

/// JSON-RPC id. Agents may use ints or strings (agy sends `"id":"1"`); replies
/// must echo the same type.
public enum RPCID: Hashable, Sendable, CustomStringConvertible {
  case int(Int)
  case string(String)

  public init?(_ json: JSON?) {
    switch json {
    case .int(let i)?: self = .int(i)
    case .string(let s)?: self = .string(s)
    case .double(let d)?:
      // 1.0 is fine; 1.5, 1e300, NaN are protocol errors (never trap).
      guard let i = Int(exactly: d) else { return nil }
      self = .int(i)
    default: return nil
    }
  }

  public var json: JSON {
    switch self {
    case .int(let i): .int(i)
    case .string(let s): .string(s)
    }
  }

  public var description: String {
    switch self {
    case .int(let i): String(i)
    case .string(let s): s
    }
  }
}

public struct RPCError: Error, Hashable, Sendable, CustomStringConvertible {
  public var code: Int
  public var message: String
  public var data: JSON?

  public init(code: Int, message: String, data: JSON? = nil) {
    self.code = code
    self.message = message
    self.data = data
  }

  public var description: String {
    var s = message
    if let d = data, !d.isNull {
      let detail = d.string ?? d["message"]?.string ?? d["details"]?.string ?? d.compact
      if !detail.isEmpty && detail != message { s += ": " + detail }
    }
    return s
  }

  public var json: JSON {
    var o: [String: JSON] = ["code": .int(code), "message": .string(message)]
    if let data { o["data"] = data }
    return .object(o)
  }

  public static let methodNotFound = -32601
  public static let invalidParams = -32602
  public static let internalError = -32603

  static func invalid(_ message: String) -> RPCError { RPCError(code: invalidParams, message: message) }
  static func failed(_ message: String) -> RPCError { RPCError(code: internalError, message: message) }
}

/// The text an agent (or the user) should read for `error`. For a Swift error that isn't a
/// `LocalizedError`, `localizedDescription` is only "The operation couldn't be completed.
/// (… error 1.)", which hides an `RPCError`'s message or why the bridge failed.
package func errorText(_ error: Error) -> String {
  if let e = error as? LocalizedError, let text = e.errorDescription { return text }
  switch error {
  case let e as RPCError: return e.description
  case let e as SubagentBridgeServer.BridgeError: return e.description
  case let e as RPCConnection.Failure: return e.description
  case let e as ACPAgent.LaunchError: return e.description
  case let e as AdapterInstaller.InstallError: return e.description
  default: return error.localizedDescription
  }
}

/// One decoded JSON-RPC 2.0 message.
public enum RPCMessage: Hashable, Sendable {
  case request(id: RPCID, method: String, params: JSON)
  case notification(method: String, params: JSON)
  case response(id: RPCID, result: JSON?, error: RPCError?)

  public static func parse(_ line: Data) -> RPCMessage? {
    guard let j = try? JSON.parse(line), j.object != nil else { return nil }
    return parse(j)
  }

  public static func parse(_ j: JSON) -> RPCMessage? {
    if let method = j["method"]?.string {
      let params = j["params"] ?? .null
      if let id = RPCID(j["id"]) { return .request(id: id, method: method, params: params) }
      return .notification(method: method, params: params)
    }
    if let id = RPCID(j["id"]) {
      var err: RPCError?
      if let e = j["error"], !e.isNull {
        err = RPCError(
          code: e["code"]?.int ?? RPCError.internalError,
          message: e["message"]?.string ?? "error", data: e["data"])
      }
      return .response(id: id, result: j["result"], error: err)
    }
    return nil
  }

  public var json: JSON {
    switch self {
    case .request(let id, let method, let params):
      return ["jsonrpc": "2.0", "id": id.json, "method": .string(method), "params": params]
    case .notification(let method, let params):
      return ["jsonrpc": "2.0", "method": .string(method), "params": params]
    case .response(let id, let result, let error):
      if let error { return ["jsonrpc": "2.0", "id": id.json, "error": error.json] }
      return ["jsonrpc": "2.0", "id": id.json, "result": result ?? .null]
    }
  }

  /// Wire form: compact JSON + "\n".
  public var line: Data {
    var d = json.data()
    d.append(0x0A)
    return d
  }
}

/// Splits a byte stream into newline-delimited frames.
public struct LineBuffer: Sendable {
  private var buf = Data()
  public init() {}

  public mutating func feed(_ data: Data) -> [Data] {
    var lines: [Data] = []
    // Search only the new bytes. A large frame can span hundreds of pipe reads.
    var start = data.startIndex
    while let nl = data[start...].firstIndex(of: 0x0A) {
      let part = data[start..<nl]
      var line: Data
      if buf.isEmpty {
        line = Data(part)
      } else {
        buf.append(part)
        line = buf
        buf = Data()
      }
      if line.last == 0x0D { line.removeLast() }
      if !line.isEmpty { lines.append(line) }
      start = data.index(after: nl)
    }
    if start < data.endIndex { buf.append(data[start...]) }
    return lines
  }

  /// Bytes held for a line that hasn't ended yet.
  public var pendingCount: Int { buf.count }

  /// Whatever is left after EOF (an unterminated final line).
  public mutating func flush() -> Data? {
    defer { buf = Data() }
    return buf.isEmpty ? nil : buf
  }
}

/// Fixed-size buffer of the most recent stderr lines.
public struct RingBuffer<Element>: Sendable where Element: Sendable {
  public let capacity: Int
  private var storage: [Element] = []
  private var oldest = 0

  /// Only diagnostics need the elements in order. Appending stderr is the hot path.
  public var elements: [Element] {
    guard oldest != 0 else { return storage }
    return Array(storage[oldest...] + storage[..<oldest])
  }

  public init(capacity: Int) { self.capacity = max(0, capacity) }

  public mutating func append(_ e: Element) {
    guard capacity > 0 else { return }
    if storage.count < capacity {
      storage.append(e)
    } else {
      storage[oldest] = e
      oldest = (oldest + 1) % capacity
    }
  }
}

/// An answer that arrives once, for one waiter. The first `resolve` wins, and one that comes
/// before the waiter does is kept for it.
final class OneShot<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var answer: Value?
  private var waiter: CheckedContinuation<Value, Never>?

  func resolve(_ value: Value) {
    let waiting = lock.withLock { () -> CheckedContinuation<Value, Never>? in
      guard answer == nil else { return nil }
      answer = value
      defer { waiter = nil }
      return waiter
    }
    waiting?.resume(returning: value)
  }

  var value: Value {
    get async {
      await withCheckedContinuation { next in
        let ready = lock.withLock { () -> Value? in
          if answer == nil { waiter = next }
          return answer
        }
        if let ready { next.resume(returning: ready) }
      }
    }
  }
}
