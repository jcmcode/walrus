import Foundation
import WalrusCore

func islandConfigTests(_ t: T) throws {
  let fresh = IslandConfig()
  t.eq(fresh.enabled, false)
  t.eq(fresh.showCompletions, true)
  t.eq(fresh.showPermissionPeek, true)
  t.eq(fresh.showWhenIdle, false)
  t.eq(fresh.display, .auto)
  t.eq(WalrusConfig().island, fresh)

  // A config saved before the island existed keeps its other fields and the quiet defaults.
  let old = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"defaultAgent":"codex"}"#.utf8))
  t.eq(old.island, fresh)
  t.eq(old.defaultAgent, "codex")
  t.eq(old.notifications, true)

  // An absent switch fills from the defaults.
  let partial = try JSONDecoder().decode(
    WalrusConfig.self, from: Data(#"{"island":{"enabled":true},"defaultAgent":"agy"}"#.utf8))
  t.eq(partial.island, IslandConfig(enabled: true))
  t.eq(partial.island.showCompletions, true)
  t.eq(partial.island.showPermissionPeek, true)
  t.eq(partial.island.showWhenIdle, false)
  t.eq(partial.island.display, .auto)
  t.eq(partial.defaultAgent, "agy")

  let quiet = IslandConfig(
    enabled: true, showCompletions: false, showPermissionPeek: false, showWhenIdle: false, display: .primary)
  t.eq(quiet.showCompletions, false)
  t.eq(quiet.showPermissionPeek, false)
  t.eq(quiet.showWhenIdle, false)
  t.eq(quiet.display, .primary)

  let empty = try JSONDecoder().decode(IslandConfig.self, from: Data(#"{}"#.utf8))
  t.eq(empty, fresh)

  // Wrong types and unknown keys keep the fields they don't touch.
  let hostile = try JSONDecoder().decode(
    IslandConfig.self,
    from: Data(
      #"{"enabled":"yes","showCompletions":0,"showPermissionPeek":"no","showWhenIdle":null,"display":"bogus","future":1}"#
        .utf8))
  t.eq(hostile, fresh)

  let kept = try JSONDecoder().decode(
    IslandConfig.self,
    from: Data(#"{"enabled":true,"showCompletions":false,"showWhenIdle":"sometimes","display":"active"}"#.utf8))
  t.eq(kept, IslandConfig(enabled: true, showCompletions: false, showPermissionPeek: true, showWhenIdle: false, display: .active))

  for junk in ["\"nope\"", "5", "[]", "null", "true"] {
    let cfg = try JSONDecoder().decode(
      WalrusConfig.self, from: Data(#"{"island":\#(junk),"notifications":false}"#.utf8))
    t.expect(cfg.island == fresh, junk)
    t.eq(cfg.notifications, false)
  }

  var cfg = WalrusConfig()
  cfg.island = IslandConfig(
    enabled: true, showCompletions: false, showPermissionPeek: false, showWhenIdle: true, display: .primary)
  let encoded = try JSONEncoder().encode(cfg)
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: encoded).island, cfg.island)
  let flat = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
  let island = flat?["island"] as? [String: Any]
  let keys = Set(island?.keys.map { $0 } ?? [])
  t.eq(keys, ["enabled", "showCompletions", "showPermissionPeek", "showWhenIdle", "display"])
  t.expect(island?["enabled"] as? Bool == true)
  t.expect(island?["showCompletions"] as? Bool == false)
  t.expect(island?["showPermissionPeek"] as? Bool == false)
  t.expect(island?["showWhenIdle"] as? Bool == true)
  t.expect(island?["display"] as? String == "primary")

  // The file encoder writes the defaults explicitly, so a hand edit can see every switch.
  let enc = JSONEncoder()
  enc.outputFormatting = [.prettyPrinted, .sortedKeys]
  let pretty = try JSONSerialization.jsonObject(with: try enc.encode(WalrusConfig())) as? [String: Any]
  let defaults = pretty?["island"] as? [String: Any]
  t.expect(defaults?["enabled"] as? Bool == false)
  t.expect(defaults?["showCompletions"] as? Bool == true)
  t.expect(defaults?["showPermissionPeek"] as? Bool == true)
  t.expect(defaults?["showWhenIdle"] as? Bool == false)
  t.expect(defaults?["display"] as? String == "auto")
}
