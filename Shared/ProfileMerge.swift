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
  static func label(_ path: String, profiles: [Profile] = []) -> String {
    let keys = path.split(separator: "/").map(String.init)
    if keys == ["v2", "actions", "manual.always"] { return "表情 › 手動で表示" }
    let names = [
      "model": "配信モデル", "face": "顔の動き", "params": "Live2Dパラメータ", "v2": "表情", "preset": "プリセット",
      "intensity": "動きの強さ", "breath": "呼吸の深さ", "period": "呼吸の周期（秒）", "saccade": "視線の微動",
      "bodyLag": "頭の動きに対する体の遅れ（秒）", "lipSync": "口の開きに使う音声の割合（%）",
      "rules": "モデル別の割り当て", "gestures": "ジェスチャー",
      "rounding": "口の形の値がマイナスのとき、唇を丸める（このモデルのみ）",
      "actions": "入力の強さに応じて表情・モーションを表示", "neutral": "中立値の補正",
      "gain": "感度", "offset": "オフセット", "response": "滑らかさ", "lo": "最小値", "hi": "最大値",
      "dead": "遊び", "invert": "反転", "both": "左右に同じ設定を使う", "fixed": "動作",
      "value": "固定値", "source": "入力", "input": "入力", "output": "出力パラメータ",
      "low": "入力の下端", "high": "入力の上端", "minimum": "出力の下限", "maximum": "出力の上限",
      "curve": "応答曲線", "weight": "重み", "condition": "発動条件", "threshold": "条件のしきい値",
      "blend": "合成方法", "priority": "優先度", "start": "開始しきい値", "release": "解除しきい値",
      "hold": "最短の持続時間（秒）", "cooldown": "再発動までの待ち時間（秒）",
      "fade": "フェード（秒）", "group": "排他グループ", "action": "表情・モーション",
    ]
    func input(_ id: String) -> String {
      guard let c = ExpressionChannel.dictionary[id] else { return id }
      return c.group + "・" + c.name
    }
    var labels: [String] = []
    for (index, key) in keys.enumerated() {
      if keys.first == "face", keys.count > 1, let c = Channel.all.first(where: { $0.id == keys[1] }) {
        if index == 1 { labels.append(c.group + "・" + c.name); continue }
        let face = ["offset": "顔の動きの基準位置", "response": "追従の速さ", "dead": "中央の遊び",
                    "lo": c.eye ? "閉じたとみなす値" : "開き始め", "hi": c.eye ? "全開とみなす値" : "最大入力",
                    "gain": c.eye ? "開きの感度" : "感度"]
        if let label = face[key] { labels.append(label); continue }
      }
      if index == 1 && keys.first == "params" { continue }
      if index == 2 && keys.first == "params" { labels.append(key); continue }
      if index >= 2 && keys.first == "v2" {
        switch keys[1] {
        case "actions", "neutral": labels.append(input(key)); continue
        case "rounding": continue
        case "rules":
          if index == 2 { continue }
          if index == 3 {
            if let rule = profiles.compactMap({ $0.v2?.rules[keys[2]]?.first { $0.id == key } }).first {
              labels.append(rule.output + " ← " + input(rule.input))
            }
            continue
          }
          if key == "neutral" { labels.append("入力の中立"); continue }
        case "gestures" where index == 2:
          if let g = profiles.compactMap({ $0.v2?.gestures.first { $0.id == key } }).first {
            labels.append(input(g.input) + " → " + (g.action.isEmpty ? "なし" : g.action))
          }
          continue
        default: break
        }
      }
      labels.append(names[key] ?? key)
    }
    return labels.joined(separator: " › ")
  }
}
