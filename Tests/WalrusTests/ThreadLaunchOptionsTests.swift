import Foundation
import WalrusCore

func threadLaunchOptionsTests(_ t: T) throws {
  let offer = AgentOffer(
    id: "claude", name: "Claude",
    models: [SessionChoice(id: "opus", name: "Opus"), SessionChoice(id: "sonnet", name: "Sonnet")],
    effortsByModel: ["opus": ["low", "high", "max"], "sonnet": ["low", "high"]],
    modes: [SessionChoice(id: "auto", name: "Auto"), SessionChoice(id: "plan", name: "Plan")])

  t.expect(ThreadLaunchOptions().isDefault, "empty options are default")

  var thread = ThreadInfo(projectID: UUID(), agent: "claude", title: "x", cwd: "/tmp")
  ThreadLaunchOptions().apply(to: &thread)
  t.eq(thread.model, nil)
  t.eq(thread.mode, nil)
  t.eq(thread.settings, nil)

  ThreadLaunchOptions(model: "opus", mode: "plan", effort: "max").apply(to: &thread)
  t.eq(thread.model, "opus")
  t.eq(thread.mode, "plan")
  t.eq(thread.settings, ["effort": "max"])

  let keep = ThreadLaunchOptions(model: "opus", mode: "plan", effort: "max").normalized(for: offer)
  t.eq(keep, ThreadLaunchOptions(model: "opus", mode: "plan", effort: "max"))
  // Effort that the chosen model lacks is dropped; unknown picks reset.
  t.eq(
    ThreadLaunchOptions(model: "sonnet", effort: "max").normalized(for: offer),
    ThreadLaunchOptions(model: "sonnet"))
  t.eq(ThreadLaunchOptions(model: "gpt", mode: "yolo").normalized(for: offer), ThreadLaunchOptions())
  t.eq(ThreadLaunchOptions(model: "opus").normalized(for: nil), ThreadLaunchOptions())

  // Older hosts only sent model-specific efforts.
  let old = #"{"id":"a","name":"A","models":[{"id":"m","name":"M"}],"effortsByModel":{"m":["high"]}}"#.data(using: .utf8)!
  let decoded = try JSONDecoder().decode(AgentOffer.self, from: old)
  t.eq(decoded.modes, [])
  t.eq(decoded.effortsWithoutModel, nil)
  t.eq(decoded.efforts(for: nil), ["high"])
  t.eq(decoded.settings(for: nil), [])
  let oldLaunch = try JSONDecoder().decode(ThreadLaunchOptions.self, from: Data(#"{"model":"opus"}"#.utf8))
  t.eq(oldLaunch, ThreadLaunchOptions(model: "opus"))
}

/// An agent's other settings (ultracode, fast mode) can be picked before a session exists.
func launchSettingsTests(_ t: T) throws {
  let onOff = [SessionChoice(id: "off", name: "Off"), SessionChoice(id: "on", name: "On")]
  let ultracode = SessionSetting(id: "ultracode", name: "Ultracode", current: "off", choices: onOff)
  let fast = SessionSetting(id: "fast", name: "Fast", current: nil, choices: onOff)
  let offer = AgentOffer(
    id: "claude", name: "Claude",
    models: ["default", "opus", "haiku", "unseen"].map { SessionChoice(id: $0, name: $0) },
    effortsByModel: ["opus": ["low", "high"]],
    settingsByModel: ["opus": [fast, ultracode], "default": [ultracode], "haiku": []],
    startModel: "default")
  t.eq(offer.settings(for: "opus").map(\.id), ["fast", "ultracode"])
  // a model seen without settings has none
  t.eq(offer.settings(for: "haiku"), [])
  // an unseen model offers what others do
  t.eq(offer.settings(for: "unseen").map(\.id), ["fast", "ultracode"])
  // no pick reads the model a session starts on, whatever it is called
  t.eq(offer.settings(for: String?.none).map(\.id), ["ultracode"])
  var pinned = offer
  pinned.startModel = "opus"
  t.eq(pinned.settings(for: String?.none).map(\.id), ["fast", "ultracode"])
  pinned.startModel = nil
  t.eq(pinned.settings(for: String?.none).map(\.id), ["fast", "ultracode"])  // unknown: every setting seen
  t.eq(try JSONDecoder().decode(AgentOffer.self, from: JSONEncoder().encode(offer)), offer)

  var launch = ThreadLaunchOptions(model: "opus", effort: "high")
  launch.setSetting("ultracode", "on")
  t.expect(!launch.isDefault)
  t.eq(launch.normalized(for: offer), launch)
  t.eq(offer.settings(for: launch).map(\.isOn), [false, true])
  t.eq(try JSONDecoder().decode(ThreadLaunchOptions.self, from: JSONEncoder().encode(launch)), launch)
  var thread = ThreadInfo(projectID: UUID(), agent: "claude", title: "x", cwd: "/tmp")
  launch.apply(to: &thread)
  t.eq(thread.settings, ["effort": "high", "ultracode": "on"])

  // Another model, a value that isn't offered and an unknown setting all fall away.
  launch.model = "haiku"
  t.eq(launch.normalized(for: offer).settings, nil)
  t.eq(ThreadLaunchOptions(settings: ["ultracode": "max", "gone": "on"]).normalized(for: offer), ThreadLaunchOptions())
  launch.setSetting("ultracode", nil)
  t.eq(launch.settings, nil)
}
