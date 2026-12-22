import Foundation

/// Everything a shell request would do, for showing on an approval card and in a tool row:
/// the command as typed, and every other field the agent sent with it (working directory,
/// timeout, sandbox override…). Nothing is dropped, because a field left out is one the user
/// approves without seeing.
public struct CommandRequest: Equatable, Sendable {
  public struct Field: Equatable, Sendable {
    public let name: String
    public let value: String
  }

  public let command: String
  public let fields: [Field]

  /// Nil unless `tool` is a shell request whose input holds exactly one known command field
  /// (`NotificationText.command`). Any other tool can have a "command" argument that means
  /// something else, so its input is shown whole instead.
  public init?(_ tool: ToolInfo) {
    guard let command = NotificationText.command(of: tool), !command.isEmpty,
      let raw = tool.rawInput?.data(using: .utf8),
      let input = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
    else { return nil }
    self.command = Self.visible(command)
    fields = input.keys.sorted().filter { !NotificationText.commandKeys.contains($0) }.map {
      Field(name: Self.visible($0), value: Self.visible(Self.text(input[$0])))
    }
  }

  /// One line for a list of sessions: the command exactly as sent, or how long it is when it
  /// has more lines than fit. Never cleaned up or shortened to its first line, which could show
  /// something other than what is being asked. Nil for anything but a shell request.
  public static func preview(of tool: ToolInfo) -> String? {
    guard let command = NotificationText.command(of: tool), !command.isEmpty else { return nil }
    let lines = command.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
    return lines > 1 ? "Asks to run a \(lines)-line command" : "Asks to run " + visible(command)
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

  /// `s` with every character that wouldn't show (escape codes, carriage returns, zero-width
  /// and direction marks) written out as `\u{1B}`, so what is read is what would run. Plain
  /// newlines and tabs stay: they lay a script out.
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
