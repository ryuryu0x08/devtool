// The models Claude Desktop offers in its picker. Desktop keeps the catalog it fetched in
// <Claude-3p>/model-catalog/published.json: "documentBytes" is the catalog document in base64,
// and its "ccd" surface lists the models, each with where it is offered ("offered_on").
import Foundation

public enum DesktopModels {
  /// The models built into Desktop's app (the ones its catalog lists on a gateway, as of Desktop's
  /// own build); used when its catalog file can't be read. Never a gateway's list.
  public static let builtIn = [
    "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-haiku-5-5", "claude-fable-5-1",
    "claude-haiku-4-5-20251001", "claude-sonnet-5", "claude-opus-5", "claude-fable-5",
    "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6", "claude-sonnet-4-6",
  ]

  /// The ids Desktop offers on a gateway, in the catalog's order; `builtIn` if the file isn't there
  /// or isn't a catalog. `root` is the Claude-3p folder.
  public static func ids(root: String) -> [String] {
    let file = URL(fileURLWithPath: (root as NSString).expandingTildeInPath, isDirectory: true)
      .appendingPathComponent("model-catalog/published.json")
    guard let data = try? Data(contentsOf: file) else { return builtIn }
    let ids = ids(published: data)
    return ids.isEmpty ? builtIn : ids
  }

  static func ids(published: Data) -> [String] {
    guard let o = try? JSONSerialization.jsonObject(with: published) as? [String: Any],
          let b64 = o["documentBytes"] as? String,
          let doc = Data(base64Encoded: b64),
          let c = try? JSONSerialization.jsonObject(with: doc) as? [String: Any],
          let surfaces = c["surfaces"] as? [String: Any],
          let ccd = surfaces["ccd"] as? [String: Any],
          let configs = ccd["model_selector_config"] as? [[String: Any]] else { return [] }
    var seen = Set<String>()
    var out: [String] = []
    for cfg in configs {
      for m in cfg["models"] as? [[String: Any]] ?? [] {
        guard let id = m["id"] as? String else { continue }
        if let on = m["offered_on"] as? [String], !on.contains("gateway") { continue }
        if seen.insert(id).inserted { out.append(id) }
      }
    }
    return out
  }
}
