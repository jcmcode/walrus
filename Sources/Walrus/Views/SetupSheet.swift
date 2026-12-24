import AppKit
import SwiftUI
import WalrusCore

/// "Set Up Walrus": what this Mac still needs (a coding agent, Node.js, git, tmux) with one
/// button that installs it. A disk image install never ran the installer script, so without
/// this a new user would land in an app that can't start a chat and doesn't say why.
struct SetupSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var copied: SetupReport.Tool?
  @State private var launched = false

  var body: some View {
    let report = model.setupReport
    let problems = report?.problems ?? []

    VStack(spacing: 0) {
      HStack(alignment: .top, spacing: 12) {
        ZStack {
          RoundedRectangle(cornerRadius: 9)
            .fill(Theme.accent.opacity(0.14))
            .frame(width: 38, height: 38)
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.accent.opacity(0.35), lineWidth: 1))
          Image(systemName: "checklist")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(Theme.accent)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text("Set Up Walrus")
            .font(Theme.ui(15, .semibold))
            .foregroundStyle(Theme.text)
          Text(subtitle(report))
            .font(Theme.ui(12))
            .foregroundStyle(Theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 4)
      }
      .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
      .background(Theme.sidebar)

      Hairline()

      // A handful of fixed rows: an eager stack.
      VStack(spacing: 0) {
        if let report {
          ForEach(Array(report.items.enumerated()), id: \.element.id) { index, item in
            if index > 0 { Hairline() }
            row(item)
          }
        } else {
          Text("Checking this Mac…")
            .font(Theme.ui(12))
            .foregroundStyle(Theme.textMuted)
            .frame(maxWidth: .infinity, minHeight: 120)
        }
      }
      .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
      .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
      .padding(20)

      if launched {
        Text("The installer is running in Terminal. Come back here when it finishes.")
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.textDim)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 20).padding(.bottom, 12)
      }

      Spacer(minLength: 0)
      Hairline()

      HStack(spacing: 10) {
        Button("Check Again") { model.refreshReadyAgents() }
          .buttonStyle(.plain)
          .font(Theme.ui(12, .medium))
          .foregroundStyle(Theme.textDim)
        Spacer()
        Button(problems.isEmpty ? "Done" : "Not Now") { dismiss() }
          .buttonStyle(.plain)
          .font(Theme.ui(12, .medium))
          .foregroundStyle(Theme.textDim)
          .padding(.horizontal, 12).padding(.vertical, 6)
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
          .keyboardShortcut(problems.isEmpty ? .defaultAction : .cancelAction)
        if !problems.isEmpty {
          Button {
            launched = SetupInstaller.runInTerminal()
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "arrow.down.circle")
                .font(.system(size: 11, weight: .semibold))
              Text("Install Missing Tools…")
                .font(Theme.ui(12, .semibold))
            }
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius))
          }
          .buttonStyle(.plain)
          .keyboardShortcut(.defaultAction)
          .help("Opens Terminal and runs Walrus's installer. It lists what it would install and asks before installing anything.")
        }
      }
      .padding(.horizontal, 20).padding(.vertical, 12)
      .background(Theme.sidebar)
    }
    .frame(width: 540)
    .fixedSize(horizontal: false, vertical: true)
    .background(Theme.bg)
    .onAppear { model.refreshReadyAgents() }
  }

  private func subtitle(_ report: SetupReport?) -> String {
    guard let report else { return "Looking for the tools Walrus uses." }
    if report.problems.isEmpty { return "Everything Walrus uses is installed on this Mac." }
    if report.needsAttention.isEmpty { return "Walrus is ready. One optional tool isn't installed." }
    return "Walrus runs coding agents that are installed on your Mac, and uses a few standard developer tools. "
      + "Install Missing Tools opens Terminal, shows what it would add and asks first."
  }

  private func row(_ item: SetupReport.Item) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: symbol(item))
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(tint(item))
        .frame(width: 18)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(item.title)
            .font(Theme.ui(12.5, .semibold))
            .foregroundStyle(Theme.text)
          if !item.isReady, item.need != .required {
            Text(item.need == .optional ? "Optional" : "Recommended")
              .font(Theme.ui(10, .medium))
              .foregroundStyle(Theme.textMuted)
          }
        }
        Text(item.detail)
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.textMuted)
          .fixedSize(horizontal: false, vertical: true)
        if let command = item.fixCommand {
          Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            copied = item.tool
          } label: {
            HStack(spacing: 6) {
              Text(command)
                .font(Theme.mono(10.5))
                .foregroundStyle(Theme.textDim)
                .lineLimit(1).truncationMode(.middle)
              Image(systemName: copied == item.tool ? "checkmark" : "doc.on.doc")
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textFaint)
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: Theme.corner(5)))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner(5)).stroke(Theme.border, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("Copy this command to run it in Terminal yourself")
          .padding(.top, 2)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
  }

  private func symbol(_ item: SetupReport.Item) -> String {
    if item.isReady { return "checkmark.circle.fill" }
    return item.need == .required ? "exclamationmark.circle.fill" : "circle.dashed"
  }

  private func tint(_ item: SetupReport.Item) -> Color {
    if item.isReady { return Theme.green }
    return item.need == .required ? Theme.amber : Theme.textFaint
  }
}

/// One line that opens the setup sheet, shown wherever a missing tool would otherwise be a
/// dead end (the welcome screen, a New Thread sheet with no agent to pick).
struct SetupNotice: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    if let report = model.setupReport, let headline = report.headline, !model.worksOnlyOnDevices {
      let tint = report.isBlocked ? Theme.amber : Theme.textMuted
      Button {
        model.showSetup = true
      } label: {
        HStack(spacing: 7) {
          Image(systemName: report.isBlocked ? "exclamationmark.triangle.fill" : "info.circle")
            .font(.system(size: 11))
            .foregroundStyle(tint)
          Text(headline)
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(Theme.textDim)
            .lineLimit(2)
          Text("Set Up…")
            .font(Theme.ui(11.5, .semibold))
            .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(tint.opacity(0.35), lineWidth: 1))
      }
      .buttonStyle(.plain)
    }
  }
}

/// Runs the installer script for missing tools in Terminal, where the user can see what it
/// does and type their password for Homebrew. Nothing is installed from inside Walrus.
enum SetupInstaller {
  static let onlineScript = "https://raw.githubusercontent.com/jcmcode/walrus/main/scripts/install.sh"

  /// The shell line Terminal runs: the script shipped in the app bundle, so it matches this
  /// build, or the published one for an unbundled build.
  static func command(bundledScript: String?) -> String {
    if let bundledScript {
      return "/bin/bash \(Shell.quote(bundledScript)) --deps-only"
    }
    return "/usr/bin/curl -fsSL \(onlineScript) | /bin/bash -s -- --deps-only"
  }

  /// False when Terminal couldn't be started. Only ever called from the button.
  @MainActor @discardableResult
  static func runInTerminal() -> Bool {
    guard !Snapshots.isIsolatedRun else { return false }
    let bundled = Bundle.main.url(forResource: "install", withExtension: "sh")?.path
    let script = """
      #!/bin/bash
      clear
      \(command(bundledScript: bundled))
      echo
      echo "You can close this window and return to Walrus."

      """
    // Terminal opens a .command file by running it.
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("Walrus Setup.command")
    do {
      try script.write(to: file, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    } catch {
      return false
    }
    return NSWorkspace.shared.open(file)
  }
}
