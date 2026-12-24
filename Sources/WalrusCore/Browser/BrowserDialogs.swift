import Foundation

/// How a browser action answers the JavaScript dialogs (`alert`, `confirm`, `prompt`) the page
/// raises while it runs. Nobody is there to click a headless page's dialog, so Walrus answers
/// it at once and tells the agent in the action's reply.
///
/// The default is to dismiss, as Playwright does. Accepting a `confirm` unasked would let an
/// agent that clicked "Delete project" destroy it without ever learning a dialog appeared;
/// dismissing is the outcome that changes nothing. A flow that needs the dialog accepted
/// fails visibly instead, and the reply names the dialog and how to retry
/// (`dialog: "accept"`), so the agent decides with the dialog's text in front of it.
/// An `alert` has only OK, so it is closed either way.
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

  /// The `dialog` / `prompt_text` arguments of a `browser_*` call; nil when neither is given.
  /// `prompt_text` alone means accept, since text only matters to an accepted prompt.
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

/// How Walrus answered one dialog: what WebKit gets back, and the line the console and the
/// action's reply show.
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
    case .confirm:
      if accept { return BrowserDialogOutcome(accepted: true, text: nil, note: "\(call) was accepted") }
      return BrowserDialogOutcome(
        accepted: false, text: nil,
        note: "\(call) was dismissed" + (policy == nil ? " (the default; repeat the action with dialog: \"accept\" to accept it)" : ""))
    case .prompt:
      if accept {
        let answer = policy?.promptText ?? defaultText ?? ""
        return BrowserDialogOutcome(
          accepted: true, text: answer, note: "\(call) was answered with \"\(BrowserEvents.clip(answer, 200))\"")
      }
      return BrowserDialogOutcome(
        accepted: false, text: nil,
        note: "\(call) was dismissed"
          + (policy == nil ? " (the default; repeat the action with dialog: \"accept\" and prompt_text to answer it)" : ""))
    }
  }
}

/// What an action's reply adds after the page summary: what happened that the agent didn't
/// ask for and couldn't otherwise see (dialogs, a popup loaded into this page, an ignored
/// download), then console errors and failed requests. Only entries logged since the action started count.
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
