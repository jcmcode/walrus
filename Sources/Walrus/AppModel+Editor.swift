import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// "Open in Editor": the one place that decides which app or command gets a file.
extension AppModel {
  /// Open `url` in the editor from Settings, at `line` when the editor's command takes one.
  /// With no editor set (or one that can't be found) a document opens in its default app, as
  /// it always did. A file its default app would run instead (a `.command`, a script, an
  /// app) is shown in the system's text editor when it is text, and otherwise not opened.
  func openInExternalEditor(_ url: URL, line: Int? = nil) {
    // An isolated run (snapshots, soaks) must not start the user's editor, or any other app.
    guard !Snapshots.isIsolatedRun else { return }
    if openInConfiguredEditor(url, line: line) { return }
    // Judged and opened as the file it resolves to: a link's own name says nothing about
    // what opening it starts.
    let url = URL(fileURLWithPath: ExternalEditor.resolved(url.path))
    switch ExternalEditor.defaultOpen(path: url.path) {
    case .defaultApp:
      NSWorkspace.shared.open(url)
    case .textEditor:
      if let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
      } else {
        refuseToOpen(url)
      }
    case .refuse:
      refuseToOpen(url)
    }
  }

  private func refuseToOpen(_ url: URL) {
    NSSound.beep()
    let editor = config.externalEditor.trimmingCharacters(in: .whitespacesAndNewlines)
    postNotification(AppNotification(
      kind: .error, title: "Didn't open \(url.lastPathComponent)",
      body: "Opening it with its default app would run it. "
        + (editor.isEmpty
          ? "Set an editor in Settings › General to open files like this."
          : "The editor in Settings › General (\(editor)) wasn't found or can't be read.")))
  }

  /// False when no editor is set, it can't be found, or the file isn't something an editor
  /// should get; the caller then opens the file its own way.
  @discardableResult
  func openInConfiguredEditor(_ url: URL, line: Int? = nil) -> Bool {
    // An isolated run (snapshots, soaks) must not start the user's editor.
    guard !Snapshots.isIsolatedRun, Self.belongsInEditor(url),
      case .found(let target) = ExternalEditorTarget.resolve(config.externalEditor, path: url.path, line: line)
    else { return false }
    switch target {
    case .application(let app):
      NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
      return true
    case .command(let executable, let arguments):
      let p = Process()
      p.executableURL = URL(fileURLWithPath: executable)
      p.arguments = arguments
      p.environment = Shell.environment
      p.currentDirectoryURL = url.deletingLastPathComponent()
      p.standardInput = FileHandle.nullDevice
      p.standardOutput = FileHandle.nullDevice
      p.standardError = FileHandle.nullDevice
      do { try p.run() } catch { return false }
      return true
    }
  }

  /// Pictures, PDFs, media and archives keep their own apps whatever the editor is.
  static func belongsInEditor(_ url: URL) -> Bool {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return true }
    let viewers: [UTType] = [.image, .pdf, .audiovisualContent, .archive, .diskImage, .font]
    return !viewers.contains { type.conforms(to: $0) }
  }
}

/// The editor setting resolved against this Mac: an installed app or a program on PATH.
enum ExternalEditorTarget: Equatable {
  case application(URL)
  case command(executable: String, arguments: [String])

  enum Resolution: Equatable {
    /// Nothing set: files open in their default app.
    case unset
    case found(ExternalEditorTarget)
    /// Names no app and no program on PATH.
    case notFound
    /// A command that can't be read (an unmatched quote, a trailing backslash).
    case invalid
  }

  static func resolve(_ setting: String, path: String, line: Int?) -> Resolution {
    switch ExternalEditor.launch(setting: setting, path: path, line: line) {
    case nil:
      return .unset
    case .invalid:
      return .invalid
    case .command(let argv):
      return command(argv).map(Resolution.found) ?? .notFound
    case .application(let name):
      if let app = applicationURL(name) { return .found(.application(app)) }
      // Not an app: a bare program such as `zed` or `code -g`, given the path as its last argument.
      return ExternalEditor.commandFallback(setting: setting, path: path, line: line).flatMap(command)
        .map(Resolution.found) ?? .notFound
    }
  }

  private static func command(_ argv: [String]) -> ExternalEditorTarget? {
    guard let first = argv.first, let executable = Shell.which(Paths.expand(first)) else { return nil }
    return .command(executable: executable, arguments: Array(argv.dropFirst()))
  }

  /// A bundle id, a path to an app, or an app's name as shown in Finder.
  static func applicationURL(_ name: String) -> URL? {
    let fm = FileManager.default
    if name.hasPrefix("/") || name.hasPrefix("~") {
      let path = Paths.expand(name)
      return path.hasSuffix(".app") && fm.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }
    guard !name.contains("/") else { return nil }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
    let file = name.hasSuffix(".app") ? name : name + ".app"
    let folders = [
      "/Applications", NSHomeDirectory() + "/Applications", "/System/Applications",
      "/Applications/Utilities", "/System/Applications/Utilities",
    ]
    return folders.map { $0 + "/" + file }.first { fm.fileExists(atPath: $0) }
      .map { URL(fileURLWithPath: $0) }
  }

  /// What the setting will do, for the line under the Settings field. It looks at the
  /// Applications folders and PATH: compute it off the main thread, not in a view's `body`.
  static func summary(_ setting: String) -> Summary {
    let sample = "/tmp/Example.swift"
    switch resolve(setting, path: sample, line: 12) {
    case .unset:
      return Summary(
        text: "Files open in their default app. Enter an app (Zed, com.microsoft.VSCode) or a command such as zed {path}:{line} to change that.")
    case .notFound:
      return Summary(text: "Not found as an app or a command. Files open in their default app.")
    case .invalid:
      return Summary(
        text: "Invalid command: a quote is never closed, or it ends in a backslash. Nothing runs until that is fixed; files open in their default app.",
        isInvalid: true)
    case .found(.application(let app)):
      return Summary(
        text: "Opens files with \(app.deletingPathExtension().lastPathComponent). Use a command with {line} to also jump to the line.")
    case .found(.command(let executable, let arguments)):
      let shown = ([(executable as NSString).lastPathComponent] + arguments)
        .map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
      return Summary(text: "Runs, for line 12 of Example.swift: \(shown)")
    }
  }

  struct Summary: Equatable, Sendable {
    var text: String
    var isInvalid = false
  }
}

/// Settings › General: the editor "Open in Editor" and ⌘-clicked file links use.
struct ExternalEditorSettingsSection: View {
  @Environment(AppModel.self) private var model
  /// What the setting does. Kept in state: working it out stats app folders and every PATH
  /// entry, which `body` (re-run on each keystroke and redraw) must not do.
  @State private var summary: ExternalEditorTarget.Summary?

  var body: some View {
    @Bindable var model = model
    let setting = model.config.externalEditor
    Section("Editor") {
      TextField(
        "Open files in", text: $model.config.externalEditor,
        prompt: Text("Default app")
      )
      .font(Theme.mono(12))
      .autocorrectionDisabled()
      Text(summary?.text ?? " ")
        .font(.callout).foregroundStyle(summary?.isInvalid == true ? AnyShapeStyle(Theme.red) : AnyShapeStyle(.secondary))
        .fixedSize(horizontal: false, vertical: true)
    }
    // Once when the section appears, so it never shows blank (and offscreen snapshots have it).
    .onAppear { if summary == nil { summary = ExternalEditorTarget.summary(setting) } }
    .task(id: setting) {
      // While typing: after a pause, and off the main thread.
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      let fresh = await Task.detached(priority: .userInitiated) { ExternalEditorTarget.summary(setting) }.value
      if !Task.isCancelled { summary = fresh }
    }
  }
}
