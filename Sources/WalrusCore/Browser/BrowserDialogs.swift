import Foundation

/// Headless dialogs need immediate answers. Dismiss by default (as Playwright does) to prevent
/// unintended destructive confirmations. Report the text and how to retry with explicit acceptance.
/// Alerts only have OK.
public struct BrowserDialogPolicy: Codable, Equatable, Sendable {
  public enum Response: String, Codable, Sendable { case accept, dismiss }

  public var response: Response
  /// What an accepted `prompt` returns; nil answers with the prompt's default value.
  public var promptText: String?

  public init(response: Response, promptText: String? = nil) {
    self.response = response
    self.promptText = promptText
  }

  /// The tools whose call can make the page raise a dialog the agent may want to answer.
  public static let tools = [
    BrowserTools.click, BrowserTools.type, BrowserTools.pressKey, BrowserTools.navigate, BrowserTools.evaluate,
  ]

  /// prompt_text alone implies acceptance.
  public static func parse(tool: String, arguments args: JSON) throws -> BrowserDialogPolicy? {
    // Not `flatMap { $0.isNull ? nil : $0 }`: JSON is nil-literal expressible, so that `nil` is `.null`.
    func present(_ key: String) -> JSON? {
      guard let v = args[key], !v.isNull else { return nil }
      return v
    }
    let rawDialog = present("dialog"), rawText = present("prompt_text")
    guard rawDialog != nil || rawText != nil else { return nil }
    guard tools.contains(tool) else {
      throw BrowserArgumentError("'dialog' and 'prompt_text' only apply to \(tools.joined(separator: ", ")).")
    }
    var response: Response?
    if let rawDialog {
      guard let s = rawDialog.string, let r = Response(rawValue: s.trimmingCharacters(in: .whitespaces).lowercased())
      else { throw BrowserArgumentError("'dialog' must be \"accept\" or \"dismiss\".") }
      response = r
    }
    var text: String?
    if let rawText {
      guard let s = rawText.string else { throw BrowserArgumentError("'prompt_text' must be a string.") }
      if response == .dismiss { throw BrowserArgumentError("'prompt_text' only applies with dialog: \"accept\".") }
      text = s
    }
    return BrowserDialogPolicy(response: response ?? .accept, promptText: text)
  }
}

public enum BrowserDialogKind: String, Sendable {
  case alert, confirm, prompt
}

public struct BrowserDialogOutcome: Equatable, Sendable {
  public var accepted: Bool
  /// A prompt's answer; nil when it was dismissed (the page sees `null`).
  public var text: String?
  public var note: String

  /// Answer a dialog under `policy` (nil: the action didn't say, so the default applies).
  public static func answer(
    _ kind: BrowserDialogKind, message: String, defaultText: String? = nil, policy: BrowserDialogPolicy?
  ) -> BrowserDialogOutcome {
    let call = "\(kind.rawValue)(\"\(BrowserEvents.clip(message, 200))\")"
    let accept = policy?.response == .accept
    switch kind {
    case .alert:
      return BrowserDialogOutcome(accepted: true, text: nil, note: "\(call) was closed")
    case .confirm where accept:
      return BrowserDialogOutcome(accepted: true, text: nil, note: "\(call) was accepted")
    case .prompt where accept:
      let answer = policy?.promptText ?? defaultText ?? ""
      return BrowserDialogOutcome(
        accepted: true, text: answer, note: "\(call) was answered with \"\(BrowserEvents.clip(answer, 200))\"")
    case .confirm, .prompt:
      let retry = kind == .confirm ? "to accept it" : "and prompt_text to answer it"
      return BrowserDialogOutcome(
        accepted: false, text: nil,
        note: "\(call) was dismissed"
          + (policy == nil ? " (the default; repeat the action with dialog: \"accept\" \(retry))" : ""))
    }
  }
}

/// Append unexpected events, then console errors and failed requests since the action began.
public enum BrowserEvents {
  public static let maxEvents = 5
  public static let maxErrors = 3

  public static func summary(events: [String], errors: [String], requests: [String] = []) -> String {
    var out = ""
    if !events.isEmpty {
      let shown = events.suffix(maxEvents).map { "  " + clip($0, 300) }
      let more = events.count > maxEvents ? " (\(events.count - maxEvents) earlier; browser_console shows all)" : ""
      out += "\n\nDuring this action\(more):\n" + shown.joined(separator: "\n")
    }
    if !errors.isEmpty {
      let latest = errors.suffix(maxErrors).map { "  " + clip($0, 300) }.joined(separator: "\n")
      out += "\n\n\(errors.count) console error\(errors.count == 1 ? "" : "s") from the page (browser_console shows all):\n" + latest
    }
    if !requests.isEmpty {
      let latest = requests.suffix(maxErrors).map { "  " + clip($0, 400) }.joined(separator: "\n")
      out += "\n\n\(requests.count) failed request\(requests.count == 1 ? "" : "s") from the page (browser_network shows all):\n" + latest
    }
    return out
  }

  package static func clip(_ s: String, _ limit: Int) -> String {
    s.count > limit ? String(s.prefix(limit)) + "…" : s
  }
}
