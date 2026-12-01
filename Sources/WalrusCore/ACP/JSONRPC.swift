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
    buf.append(data)
    var lines: [Data] = []
    while let nl = buf.firstIndex(of: 0x0A) {
      var line = buf[buf.startIndex..<nl]
      if line.last == 0x0D { line = line.dropLast() }
      if !line.isEmpty { lines.append(Data(line)) }
      buf.removeSubrange(buf.startIndex...nl)
    }
    return lines
  }

  /// Whatever is left after EOF (an unterminated final line).
  public mutating func flush() -> Data? {
    defer { buf = Data() }
    return buf.isEmpty ? nil : buf
  }
}

/// Fixed-size buffer of the most recent stderr lines.
public struct RingBuffer<Element>: Sendable where Element: Sendable {
  public let capacity: Int
  public private(set) var elements: [Element] = []
  public init(capacity: Int) { self.capacity = capacity }
  public mutating func append(_ e: Element) {
    elements.append(e)
    if elements.count > capacity { elements.removeFirst(elements.count - capacity) }
  }
}
