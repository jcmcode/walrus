import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// "Open in Editor": the one place that decides which app or command gets a file.
extension AppModel {
  /// Open `url` in the editor from Settings, at `line` when the editor's command takes one.
  /// With no editor set (or one that can't be found) the file opens in its default app, as
  /// it always did.
  func openInExternalEditor(_ url: URL, line: Int? = nil) {
    if !openInConfiguredEditor(url, line: line) { NSWorkspace.shared.open(url) }
  }

  /// False when no editor is set, it can't be found, or the file isn't something an editor
  /// should get; the caller then opens the file its own way.
  @discardableResult
  func openInConfiguredEditor(_ url: URL, line: Int? = nil) -> Bool {
    // An isolated run (snapshots, soaks) must not start the user's editor.
    guard !Snapshots.isIsolatedRun, Self.belongsInEditor(url),
      let target = ExternalEditorTarget.resolve(config.externalEditor, path: url.path, line: line)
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

  /// Nil when the setting is empty or names nothing that exists.
  static func resolve(_ setting: String, path: String, line: Int?) -> ExternalEditorTarget? {
    switch ExternalEditor.launch(setting: setting, path: path, line: line) {
    case nil:
      return nil
    case .command(let argv):
      return command(argv)
    case .application(let name):
      if let app = applicationURL(name) { return .application(app) }
      // Not an app: a bare program such as `zed` or `code -g`, given the path as its last argument.
      return ExternalEditor.commandFallback(setting: setting, path: path, line: line).flatMap(command)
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

  /// What the setting will do, for the line under the Settings field.
  static func summary(_ setting: String) -> String {
    let sample = "/tmp/Example.swift"
    switch resolve(setting, path: sample, line: 12) {
    case nil:
      return setting.trimmingCharacters(in: .whitespaces).isEmpty
        ? "Files open in their default app. Enter an app (Zed, com.microsoft.VSCode) or a command such as zed {path}:{line} to change that."
        : "Not found as an app or a command. Files open in their default app."
    case .application(let app):
      return "Opens files with \(app.deletingPathExtension().lastPathComponent). Use a command with {line} to also jump to the line."
    case .command(let executable, let arguments):
      let shown = ([(executable as NSString).lastPathComponent] + arguments)
        .map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
      return "Runs, for line 12 of Example.swift: \(shown)"
    }
  }
}

/// Settings › General: the editor "Open in Editor" and ⌘-clicked file links use.
struct ExternalEditorSettingsSection: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Section("Editor") {
      TextField(
        "Open files in", text: $model.config.externalEditor,
        prompt: Text("Default app")
      )
      .font(Theme.mono(12))
      .autocorrectionDisabled()
      Text(ExternalEditorTarget.summary(model.config.externalEditor))
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
