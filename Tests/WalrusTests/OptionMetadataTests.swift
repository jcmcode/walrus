import Foundation
@testable import WalrusCore

// Session option metadata (category / description / toggles)

func acpOptionMetadataTests(_ t: T) throws {
  let cfg = try JSON.parse(
    #"""
    [{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"default","description":"How hard to think",
      "options":[{"value":"default","name":"Default","description":"Model default"},{"value":"low","name":"Low"}]},
     {"id":"fast","name":"Fast","category":"speed","type":"select","currentValue":"on",
      "options":[{"value":"off","name":"Off"},{"value":"on","name":"On"}]},
     {"id":"agent","name":"Agent","type":"select","currentValue":"default",
      "options":[{"value":"default","name":"Default"},{"value":"x","name":"X"}]},
     {"id":"other","name":"Other","type":"select","currentValue":"a",
      "options":[{"value":"a","name":"A"},{"value":"b","name":"B"}]}]
    """#)
  let o = SessionOptions(modes: nil, models: nil, configOptions: cfg)
  // claude-agent-acp's "agent" persona picker is deliberately hidden.
  t.expect(!o.settings.contains { $0.id == "agent" })
  t.eq(o.settings.count, 3)
  let e = o.settings[0]
  t.eq(e.category, "thought_level")
  t.eq(e.detail, "How hard to think")
  t.eq(e.choices[0].detail, "Model default")
  t.expect(!e.isToggle)
  let f = o.settings[1]
  t.eq(f.category, "speed")
  t.expect(f.isToggle)
  t.expect(f.isOn)
  t.eq(f.onChoice?.id, "on")
  t.eq(f.offChoice?.id, "off")
  t.expect(o.settings[2].category == nil && !o.settings[2].isToggle)
}
