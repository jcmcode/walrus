import SwiftUI
import WalrusCore

@MainActor
enum ComposerSnapshots {
  private static func ch(_ id: String, _ name: String, _ d: String? = nil) -> SessionChoice {
    SessionChoice(id: id, name: name, detail: d)
  }

  private static func session(_ agent: String) -> ThreadSession {
    let thread = ThreadInfo(
      projectID: UUID(), agent: agent, title: "t", cwd: "/Users/dev/walrus", branch: "main")
    let spec = AgentSpec.defaults.first { $0.id == agent } ?? AgentSpec.defaults[0]
    let s = ThreadSession(thread: thread, spec: spec)
    s.contextUsed = 48_200
    s.contextSize = 200_000
    let onOff = [ch("off", "Off"), ch("on", "On")]
    switch agent {
    case "codex":
      s.models = [ch("gpt-5.5", "GPT-5.5")]
      s.currentModel = "gpt-5.5"
      s.modes = [ch("read-only", "Read Only"), ch("auto", "Auto"), ch("full-access", "Full Access")]
      s.currentMode = "auto"
      s.settings = [
        SessionSetting(
          id: "reasoning_effort", name: "Reasoning Effort", current: "medium",
          choices: [ch("low", "Low"), ch("medium", "Medium"), ch("high", "High")],
          category: "thought_level"),
        SessionSetting(id: "fast-mode", name: "Fast", current: "off", choices: onOff, category: "speed"),
        SessionSetting(
          id: "collaboration_mode", name: "Collaboration Mode", current: "default",
          choices: [ch("default", "Default", "Normal coding"), ch("plan", "Plan", "Plan before editing")]),
      ]
    case "antigravity":
      s.models = [ch("gemini", "Gemini 3 Pro")]
      s.currentModel = "gemini"
      s.modes = [ch("default", "Default"), ch("plan", "Plan")]
      s.currentMode = "default"
      s.settings = [
        SessionSetting(
          id: "thought_level", name: "Thought Level", current: "high",
          choices: [ch("low", "Low"), ch("high", "High")], category: "thought_level")
      ]
    default:
      s.models = [ch("opus", "Opus 4.7")]
      s.currentModel = "opus"
      s.modes = [
        ch("default", "Manual", "Ask before each edit"), ch("acceptEdits", "Accept Edits"),
        ch("auto", "Auto"), ch("plan", "Plan"), ch("bypassPermissions", "Bypass"),
      ]
      s.currentMode = "acceptEdits"
      s.settings = [
        SessionSetting(
          id: "effort", name: "Effort", current: "default",
          choices: [ch("default", "Default", "Model default"), ch("low", "Low"), ch("max", "Max")],
          category: "thought_level", detail: "How much the model thinks"),
        SessionSetting(id: "fast", name: "Fast", current: "on", choices: onOff, category: "speed"),
        SessionSetting(
          id: "ultracode", name: "Ultracode", current: "off", choices: onOff, category: "model_config"),
        SessionSetting(
          id: "agent", name: "Agent", current: "default",
          choices: [ch("default", "Default"), ch("explorer", "Explorer")]),
      ]
    }
    return s
  }

  static func render(_ r: Snapshots.Renderer) {
    for agent in ["claude", "codex", "antigravity"] {
      let s = session(agent)
      for w in [800.0, 380.0, 340.0] {
        r.shot("composer-\(agent)-\(Int(w))", CGSize(width: w, height: 110)) {
          VStack {
            Spacer(minLength: 0)
            ComposerView(session: s)
          }
          .background(Theme.bg)
        }
      }
    }
  }
}
