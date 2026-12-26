import AppKit
import GhosttyKit
import SwiftUI

/// Loads the generated terminal config into libghostty and asks it, chord by chord, whether a
/// focused terminal would still claim one of the app's shortcuts. A bound chord never reaches
/// the menu bar (`AppTerminalView.performKeyEquivalent`), so every menu shortcut that has to
/// work from inside a terminal must be in `TerminalThemeConfig.appShortcutUnbinds`.
/// Run by `WALRUS_SNAPSHOT_ONLY=ThreadNav`.
@MainActor
enum TerminalShortcutCheck {
  struct Chord {
    let name: String
    let keyCode: UInt32
    let mods: [ghostty_input_mods_e]
    /// The key's character without modifiers (Ghostty also matches bindings by character).
    var character: Character? = nil
  }

  /// The menu shortcuts for panes, threads, find and the transcript.
  static let appChords: [Chord] = [
    Chord(name: "⌘W", keyCode: 13, mods: [GHOSTTY_MODS_SUPER], character: "w"),
    Chord(name: "⌘T", keyCode: 17, mods: [GHOSTTY_MODS_SUPER], character: "t"),
    Chord(name: "⇧⌘T", keyCode: 17, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "t"),
    Chord(name: "⌘J", keyCode: 38, mods: [GHOSTTY_MODS_SUPER], character: "j"),
    Chord(name: "⇧⌘J", keyCode: 38, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "j"),
    Chord(name: "⌥⌘←", keyCode: 123, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_ALT]),
    Chord(name: "⌥⌘→", keyCode: 124, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_ALT]),
    Chord(name: "⌃Tab", keyCode: 48, mods: [GHOSTTY_MODS_CTRL], character: "\t"),
    Chord(name: "⌃⇧Tab", keyCode: 48, mods: [GHOSTTY_MODS_CTRL, GHOSTTY_MODS_SHIFT], character: "\t"),
    Chord(name: "⌃⌘↑", keyCode: 126, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_CTRL]),
    Chord(name: "⌃⌘↓", keyCode: 125, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_CTRL]),
    Chord(name: "⌃⌘←", keyCode: 123, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_CTRL]),
    Chord(name: "⌃⌘→", keyCode: 124, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_CTRL]),
    Chord(name: "⌘\\", keyCode: 42, mods: [GHOSTTY_MODS_SUPER], character: "\\"),
    Chord(name: "⌘F", keyCode: 3, mods: [GHOSTTY_MODS_SUPER], character: "f"),
    Chord(name: "⇧⌘F", keyCode: 3, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "f"),
    Chord(name: "⌃⌘S", keyCode: 1, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_CTRL], character: "s"),
    Chord(name: "⌘G", keyCode: 5, mods: [GHOSTTY_MODS_SUPER], character: "g"),
    Chord(name: "⇧⌘G", keyCode: 5, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "g"),
    Chord(name: "⌃⇧G", keyCode: 5, mods: [GHOSTTY_MODS_CTRL, GHOSTTY_MODS_SHIFT], character: "g"),
    Chord(name: "⇧⌘↩", keyCode: 36, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "\r"),
    Chord(name: "⇧⌘M", keyCode: 46, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "m"),
    Chord(name: "⇧⌘O", keyCode: 31, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "o"),
    Chord(name: "⇧⌘D", keyCode: 2, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "d"),
    Chord(name: "⇧⌘E", keyCode: 14, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "e"),
    Chord(name: "⇧⌘[", keyCode: 33, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "["),
    Chord(name: "⇧⌘]", keyCode: 30, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "]"),
    Chord(name: "⌘1", keyCode: 18, mods: [GHOSTTY_MODS_SUPER], character: "1"),
    Chord(name: "⌘N", keyCode: 45, mods: [GHOSTTY_MODS_SUPER], character: "n"),
    Chord(name: "⇧⌘N", keyCode: 45, mods: [GHOSTTY_MODS_SUPER, GHOSTTY_MODS_SHIFT], character: "n"),
    Chord(name: "⌘.", keyCode: 47, mods: [GHOSTTY_MODS_SUPER], character: "."),
  ]

  /// Chords the terminal keeps on purpose; they also prove the probe can see a binding.
  static let terminalChords: [Chord] = [
    Chord(name: "⌘K", keyCode: 40, mods: [GHOSTTY_MODS_SUPER], character: "k"),
    Chord(name: "⌘C", keyCode: 8, mods: [GHOSTTY_MODS_SUPER], character: "c"),
    Chord(name: "⌘V", keyCode: 9, mods: [GHOSTTY_MODS_SUPER], character: "v"),
  ]

  private static var initialized = false

  /// A finalized config from `text`, with its diagnostics. The caller frees it.
  private static func load(_ text: String) -> (config: ghostty_config_t, diagnostics: [String])? {
    if !initialized {
      initialized = true
      guard ghostty_init(0, CommandLine.unsafeArgv) == 0 else { return nil }
    }
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-ghostty-check-\(UUID().uuidString).conf")
    defer { try? FileManager.default.removeItem(at: file) }
    guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil, let config = ghostty_config_new()
    else { return nil }
    ghostty_config_load_file(config, file.path)
    ghostty_config_finalize(config)
    let diagnostics = (0..<ghostty_config_diagnostics_count(config)).compactMap { index -> String? in
      let message: UnsafePointer<CChar>? = ghostty_config_get_diagnostic(config, index).message
      return message.map { String(cString: $0) }
    }
    return (config, diagnostics)
  }

  private static func isBound(_ chord: Chord, in config: ghostty_config_t) -> Bool {
    var key = ghostty_input_key_s()
    key.action = GHOSTTY_ACTION_PRESS
    key.mods = ghostty_input_mods_e(rawValue: chord.mods.reduce(0) { $0 | $1.rawValue })
    key.keycode = chord.keyCode
    key.unshifted_codepoint = chord.character?.unicodeScalars.first?.value ?? 0
    return ghostty_config_key_is_binding(config, key)
  }

  /// Runs the probe and reports through `check`. False when libghostty can't be asked here.
  @discardableResult
  static func run(check: (String, Bool, String) -> Void) -> Bool {
    let theme = ThemeState.shared
    let generated = TerminalThemeConfig.render(
      palette: theme.palette, accent: theme.accent, monoFamily: nil, fontSize: 13)
    // Without the include of the user's own `terminal.conf`, which may bind anything on purpose.
    let own = generated.split(separator: "\n").filter { !$0.hasPrefix("config-file") }.joined(separator: "\n") + "\n"
    guard let defaults = load(""), let ours = load(own) else { return false }
    defer {
      ghostty_config_free(defaults.config)
      ghostty_config_free(ours.config)
    }
    check("terminal config has no diagnostics", ours.diagnostics.isEmpty, ours.diagnostics.joined(separator: " | "))
    let stillBound = appChords.filter { isBound($0, in: ours.config) }.map(\.name)
    check("terminal leaves the app's shortcuts alone", stillBound.isEmpty, "still bound: \(stillBound)")
    // The probe is only worth something if it sees bindings: Ghostty's defaults claim these.
    let claimed = ["⌘W", "⌃Tab", "⌃⇧Tab", "⇧⌘J", "⌃⌘↑", "⌃⌘↓", "⌘F"]
    let unseen = appChords.filter { claimed.contains($0.name) && !isBound($0, in: defaults.config) }.map(\.name)
    check("ghostty's defaults claim them", unseen.isEmpty, "not bound by default: \(unseen)")
    let lost = terminalChords.filter { !isBound($0, in: ours.config) }.map(\.name)
    check("terminal keeps its own shortcuts", lost.isEmpty, "unbound: \(lost)")
    return true
  }
}
