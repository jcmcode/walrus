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
}
