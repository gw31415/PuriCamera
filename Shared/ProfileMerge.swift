import Foundation

/// Three-way merge of settings drafts. It works on the encoded form, so settings an editor
/// does not show (other models, fields added later) are carried over untouched. Dictionaries
/// merge per key and lists of identified items per `id`.
struct ProfileMerge {
  var profile: Profile
  /// Paths changed by the draft, by the latest settings, and by both with different results.
  var mine = [String]()
  var theirs = [String]()
  var conflicts = [String]()

  /// Equal apart from the revision.
  static func same(_ a: Profile, _ b: Profile) -> Bool {
    var b = b
    b.revision = a.revision
    return a == b
  }

  /// A conflicting value takes the draft's side. Returns nil if a profile cannot be encoded.
  init?(base: Profile, draft: Profile, latest: Profile) {
    func object(_ p: Profile) -> [String: Any]? {
      var p = p
      p.revision = base.revision
      guard let data = try? JSONEncoder().encode(p) else { return nil }
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    guard let b = object(base), let m = object(draft), let t = object(latest) else { return nil }
    profile = latest
    guard let merged = merge(b, m, t, path: ""),
      let data = try? JSONSerialization.data(withJSONObject: merged),
      var result = try? JSONDecoder().decode(Profile.self, from: data)
    else { return nil }
    result.revision = latest.revision
    profile = result
  }

  private mutating func merge(_ base: Any?, _ draft: Any?, _ latest: Any?, path: String) -> Any? {
    func equal(_ a: Any?, _ b: Any?) -> Bool {
      guard let a, let b else { return a == nil && b == nil }
      return (a as! NSObject).isEqual(b)
    }
    if equal(draft, latest) { return latest }
    if let m = draft as? [String: Any], let t = latest as? [String: Any],
      base == nil || base is [String: Any]
    {
      let b = base as? [String: Any] ?? [:]
      var out = [String: Any]()
      for key in Set(b.keys).union(m.keys).union(t.keys).sorted() {
        out[key] = merge(b[key], m[key], t[key], path: path.isEmpty ? key : path + "/" + key)
      }
      return out
    }
    func keyed(_ x: Any?) -> (ids: [String], items: [String: Any])? {
      guard let list = x as? [[String: Any]] else { return nil }
      let ids = list.compactMap { $0["id"] as? String }
      guard ids.count == list.count, Set(ids).count == ids.count else { return nil }
      return (ids, Dictionary(uniqueKeysWithValues: zip(ids, list.map { $0 as Any })))
    }
    // A list absent on one side is an empty list, such as the first rule of a model.
    let empty: Any = [Any]()
    if let b = keyed(base ?? empty), let m = keyed(draft ?? empty), let t = keyed(latest ?? empty) {
      let ids = t.ids + m.ids.filter { t.items[$0] == nil }
      return ids.compactMap { merge(b.items[$0], m.items[$0], t.items[$0], path: path + "/" + $0) }
    }
    if equal(base, draft) {
      theirs.append(path)
      return latest
    }
    mine.append(path)
    if !equal(base, latest) {
      theirs.append(path)
      conflicts.append(path)
    }
    return draft
  }

  /// Readable name of a merge path.
  static func label(_ path: String) -> String {
    let names = [
      "model": "配信モデル", "face": "顔入力", "params": "Live2D調整", "v2": "表情", "preset": "プリセット",
      "intensity": "動きの強度", "breath": "呼吸の深さ", "period": "呼吸の周期", "saccade": "視線の微動",
      "bodyLag": "体の遅れ", "lipSync": "音声の口形の割合", "rules": "割り当て", "gestures": "ジェスチャー",
      "rounding": "唇の丸め", "actions": "表情の発動", "neutral": "中立値", "manual.always": "手動表情",
    ]
    // Model digests and item UUIDs add nothing for the reader.
    return path.split(separator: "/").map(String.init)
      .filter { $0.count < 36 }
      .map { names[$0] ?? $0 }.joined(separator: " › ")
  }
}
