import Foundation

/// Everything a shell request would do, for an approval card or tool row: the command and every
/// other field sent with it. Nothing is dropped, because a field left out is one the user approves
/// without seeing.
public struct CommandRequest: Equatable, Sendable {
  public struct Field: Equatable, Sendable {
    public let name: String
    public let value: String
  }

  public let command: String
  public let fields: [Field]

  /// Nil unless `tool` is a shell request with exactly one known command field
  /// (`NotificationText.command`). Another tool's "command" can mean something else, so its input
  /// is shown whole.
  public init?(_ tool: ToolInfo) {
    guard let command = NotificationText.command(of: tool), !command.isEmpty,
      let raw = tool.rawInput?.data(using: .utf8),
      let input = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
    else { return nil }
    self.command = Self.visible(command)
    fields = Self.fields(of: input, except: NotificationText.commandKeys)
  }

  static func fields(of input: [String: Any], except shown: some Collection<String>) -> [Field] {
    input.keys.sorted().filter { !shown.contains($0) }.map {
      Field(name: visible($0), value: visible(text(input[$0])))
    }
  }

  private static func text(_ value: Any?) -> String {
    guard let value else { return "" }
    if let s = value as? String { return s }
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
    else { return "\(value)" }
    return String(decoding: data, as: UTF8.self)
  }

  /// `s` with every character that wouldn't show (escape codes, carriage returns, zero-width and
  /// direction marks) written out as `\u{1B}`, so what is read is what would run. Newlines and tabs
  /// stay.
  public static func visible(_ s: String) -> String {
    var out = String.UnicodeScalarView()
    for scalar in s.unicodeScalars {
      if scalar != "\n", scalar != "\t", NotificationText.isUndisplayed(scalar) || scalar == "\r" {
        out.append(contentsOf: "\\u{\(String(scalar.value, radix: 16, uppercase: true))}".unicodeScalars)
      } else {
        out.append(scalar)
      }
    }
    return String(out)
  }
}
