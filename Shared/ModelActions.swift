import Foundation

/// Expressions and motions compiled once from the exp3.json and motion3.json files a model
/// references. Formats follow the Cubism runtime: expressions blend Add, Multiply and Overwrite;
/// motion segments are linear, bezier, stepped and inverse stepped. Broken or unsupported parts
/// are skipped individually and reported through `issues`. Nothing here throws.
final class ModelActionSet {
  enum Blend: String { case add = "Add", multiply = "Multiply", overwrite = "Overwrite" }

  struct Effect { let parameter: String; let value: Float; let blend: Blend }
  struct Expression { let id: String; let fadeIn: Double; let fadeOut: Double; let effects: [Effect] }

  struct Key {
    enum Kind: Int { case linear = 0, bezier = 1, stepped = 2, inverseStepped = 3 }
    let time: Double
    let value: Float
    /// Kind of the segment that ends at this key.
    let kind: Kind
    var c1t = 0.0, c1v = 0.0, c2t = 0.0, c2v = 0.0
  }
  struct Curve {
    let parameter: String
    let keys: [Key]
    /// `AreBeziersRestricted`. The runtime then takes bezier time as linear across the key span.
    let restricted: Bool

    func value(at time: Double) -> Float {
      guard time.isFinite, let first = keys.first else { return 0 }
      if time <= first.time { return first.value }
      var lo = 1, hi = keys.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if keys[mid].time > time { hi = mid } else { lo = mid + 1 }
      }
      guard lo < keys.count else { return keys[keys.count - 1].value }
      let a = keys[lo - 1], b = keys[lo]
      let u = (time - a.time) / (b.time - a.time)
      switch b.kind {
      case .linear: return a.value + (b.value - a.value) * Float(u)
      case .stepped: return a.value
      case .inverseStepped: return b.value
      case .bezier:
        var s = u
        if !restricted {
          s = ModelActionSet.parameter(at: time, x0: a.time, x1: b.c1t, x2: b.c2t, x3: b.time)
        }
        return Float(ModelActionSet.cubic(s, Double(a.value), b.c1v, b.c2v, Double(b.value)))
      }
    }
  }
  struct Motion {
    let id: String, group: String
    let duration: Double
    let loop: Bool
    let fadeIn, fadeOut: Double
    let curves: [Curve]
  }
  struct Action {
    let id: String
    let kind: ModelFile.Extra.Kind
    let group: String
    let file: String
    let duration: Double
    let loop: Bool
    let fadeIn, fadeOut: Double
  }

  /// Usable actions in application order: expressions first, then motions by group and index.
  let actions: [Action]
  let expressions: [String: Expression]
  let motions: [String: Motion]
  /// Motions of the "Idle" group. They play without a trigger and leave tracked axes alone.
  let idle: [Motion]
  let issues: [String]

  init(
    _ sources: [(extra: ModelFile.Extra, data: Data)], known: Set<String>, issues: inout [String]
  ) {
    var actions = [Action](), expressions = [String: Expression](), motions = [String: Motion]()
    var idle = [Motion]()
    let note = { (text: String) in issues.append(text) }
    for source in sources {
      let extra = source.extra
      switch extra.kind {
      case .expression:
        guard let x = Self.expression(extra, source.data, issue: note) else { break }
        expressions[x.id] = x
        actions.append(
          Action(
            id: x.id, kind: .expression, group: "", file: extra.name, duration: 0, loop: false,
            fadeIn: x.fadeIn, fadeOut: x.fadeOut))
      case .motion:
        guard let m = Self.motion(extra, source.data, known: known, issue: note) else { break }
        motions[m.id] = m
        if m.group == "Idle" { idle.append(m) }
        actions.append(
          Action(
            id: m.id, kind: .motion, group: m.group, file: extra.name, duration: m.duration,
            loop: m.loop, fadeIn: m.fadeIn, fadeOut: m.fadeOut))
      }
    }
    self.actions = actions
    self.expressions = expressions
    self.motions = motions
    self.idle = idle
    var seen = Set<String>()
    self.issues = issues.filter { seen.insert($0).inserted }
  }

  /// Fade seconds as the Cubism runtime reads them: absent or negative means one second.
  static func fade(_ seconds: Double?) -> Double {
    guard let s = seconds, s.isFinite, s >= 0 else { return 1 }
    return min(10, s)
  }

  static func expression(_ extra: ModelFile.Extra, _ data: Data, issue: (String) -> Void)
    -> Expression?
  {
    struct File: Decodable {
      struct Parameter: Decodable { let Id: String?; let Value: Double?; let Blend: String? }
      let FadeInTime, FadeOutTime: Double?
      let Parameters: ModelElement<[ModelElement<Parameter>]>?
    }
    guard let file = try? JSONDecoder().decode(File.self, from: data) else {
      issue("\(extra.name): 形式を確認できません")
      return nil
    }
    var effects = [Effect](), broken = 0
    for p in (file.Parameters?.value ?? []).compactMap({ $0.value }) {
      guard let id = p.Id, !id.isEmpty, let v = p.Value, v.isFinite, abs(v) < 1e6 else {
        broken += 1
        continue
      }
      effects.append(Effect(parameter: id, value: Float(v), blend: p.Blend.flatMap(Blend.init(rawValue:)) ?? .add))
    }
    if broken > 0 { issue("\(extra.name): 不正なパラメータを \(broken) 個除外しました") }
    guard !effects.isEmpty else {
      issue("\(extra.name): 有効なパラメータがありません")
      return nil
    }
    return Expression(
      id: extra.title, fadeIn: fade(extra.fadeIn ?? file.FadeInTime),
      fadeOut: fade(extra.fadeOut ?? file.FadeOutTime), effects: effects)
  }

  static func motion(
    _ extra: ModelFile.Extra, _ data: Data, known: Set<String>, issue: (String) -> Void
  ) -> Motion? {
    struct File: Decodable {
      struct Meta: Decodable {
        let Duration: Double?
        let Loop: Bool?
        let AreBeziersRestricted: Bool?
        let FadeInTime, FadeOutTime: Double?
      }
      struct Curve: Decodable {
        let Target: String?
        let Id: String?
        let Segments: [ModelElement<Double>]?
      }
      let Meta: ModelElement<Meta>?
      let Curves: ModelElement<[ModelElement<Curve>]>?
    }
    guard let file = try? JSONDecoder().decode(File.self, from: data) else {
      issue("\(extra.name): 形式を確認できません")
      return nil
    }
    let meta = file.Meta?.value
    let restricted = meta?.AreBeziersRestricted == true
    var curves = [Curve](), broken = 0, unsupported = Set<String>()
    for c in (file.Curves?.value ?? []).compactMap({ $0.value }) {
      guard let target = c.Target else {
        broken += 1
        continue
      }
      guard target == "Parameter", let id = c.Id, !id.isEmpty else {
        unsupported.insert(target)
        continue
      }
      guard let s = c.Segments, !s.contains(where: { $0.value == nil }),
        let keys = Self.keys(s.map { $0.value! }, restricted: restricted)
      else {
        broken += 1
        continue
      }
      if known.isEmpty || known.contains(id) {
        curves.append(Curve(parameter: id, keys: keys, restricted: restricted))
      }
    }
    if broken > 0 { issue("\(extra.name): 壊れた曲線を \(broken) 本除外しました") }
    if !unsupported.isEmpty {
      issue(
        "\(extra.name): 未対応の曲線（\(unsupported.sorted().joined(separator: "、"))）は再生しません")
    }
    guard !curves.isEmpty else {
      issue("\(extra.name): モデルに対応するパラメータ曲線がないため再生しません")
      return nil
    }
    let last = curves.map { $0.keys.last?.time ?? 0 }.max() ?? 0
    guard let duration = meta?.Duration.flatMap({ $0.isFinite && $0 > 0 ? $0 : nil }) ?? (last > 0 ? last : nil) else {
      issue("\(extra.name): 長さを確認できません")
      return nil
    }
    // An idle motion is continuous by definition, whatever its file says.
    let loop = extra.group == "Idle" || meta?.Loop == true
    return Motion(
      id: extra.title, group: extra.group, duration: duration, loop: loop,
      fadeIn: fade(extra.fadeIn ?? meta?.FadeInTime), fadeOut: fade(extra.fadeOut ?? meta?.FadeOutTime),
      curves: curves)
  }

  /// Keyframes from the flat segment list. Any defect drops the whole curve rather than
  /// guessing where it was meant to continue.
  static func keys(_ s: [Double], restricted: Bool) -> [Key]? {
    guard s.count >= 2, s[0].isFinite, abs(s[0]) < 1e9, s[1].isFinite, abs(s[1]) < 1e6 else {
      return nil
    }
    var keys = [Key(time: s[0], value: Float(s[1]), kind: .linear)]
    var i = 2
    while i < s.count {
      guard s[i].isFinite, s[i] >= 0, s[i] <= 3, s[i] == s[i].rounded(),
        let kind = Key.Kind(rawValue: Int(s[i]))
      else { return nil }
      let n = kind == .bezier ? 6 : 2
      guard i + n < s.count, s[(i + 1)...(i + n)].allSatisfy({ $0.isFinite && abs($0) < 1e9 })
      else { return nil }
      let last = i + n
      keys.append(
        Key(
          time: s[last - 1], value: Float(s[last]), kind: kind,
          c1t: kind == .bezier ? s[i + 1] : 0, c1v: kind == .bezier ? s[i + 2] : 0,
          c2t: kind == .bezier ? s[i + 3] : 0, c2v: kind == .bezier ? s[i + 4] : 0))
      i += n + 1
    }
    guard zip(keys, keys.dropFirst()).allSatisfy({ $0.time < $1.time }) else { return nil }
    return keys
  }

  static func cubic(_ s: Double, _ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double) -> Double {
    let t = 1 - s
    return t * t * t * p0 + 3 * t * t * s * p1 + 3 * t * s * s * p2 + s * s * s * p3
  }

  /// Curve parameter whose time equals `time` on an unrestricted bezier. Newton is enough for
  /// the usual monotonic times; otherwise the root nearest the middle wins, as in the closed form
  /// the Cubism runtime prefers.
  static func parameter(at time: Double, x0: Double, x1: Double, x2: Double, x3: Double) -> Double {
    let span = x3 - x0
    func x(_ s: Double) -> Double { cubic(s, x0, x1, x2, x3) }
    var s = min(1, max(0, (time - x0) / span))
    for _ in 0..<6 {
      let t = 1 - s
      let slope = 3 * t * t * (x1 - x0) + 6 * t * s * (x2 - x1) + 3 * s * s * (x3 - x2)
      guard abs(slope) > 1e-9 else { break }
      let next = s - (x(s) - time) / slope
      guard next.isFinite else { break }
      s = min(1, max(0, next))
    }
    if abs(x(s) - time) <= 1e-7 * max(1, abs(span)) { return s }
    var low = 0.0, high = 1.0, previous = x(0), left = 0.0, found = false
    for step in 1...32 {
      let probe = Double(step) / 32, current = x(probe)
      if (previous - time) * (current - time) <= 0 {
        let middle = (left + probe) / 2
        if !found || abs(middle - 0.5) < abs((low + high) / 2 - 0.5) { low = left; high = probe; found = true }
      }
      previous = current
      left = probe
    }
    guard found else { return time <= x(0) ? 0 : 1 }
    for _ in 0..<28 {
      let middle = (low + high) / 2
      if x(middle) > time { high = middle } else { low = middle }
    }
    return (low + high) / 2
  }
}

/// Plays the expressions and motions of one model onto parameter values. Keep one per model and
/// call `apply` from a single queue: the same calls in the same order give the same result.
final class ModelActionPlayer {
  private let actionSet: ModelActionSet?
  private let base: [String: Float]
  private var starts = [String: Double]()

  init(file: ModelFile) {
    actionSet = file.actionSet
    base = Dictionary(file.axes.map { ($0.id, $0.base) }, uniquingKeysWith: { a, _ in a })
  }

  var actions: [ModelActionSet.Action] { actionSet?.actions ?? [] }
  var issues: [String] { actionSet?.issues ?? [] }

  /// - time: monotonic seconds.
  /// - tracked: parameters currently driven by face tracking. Idle motions leave them alone;
  ///   only actions named in `actions` are layered onto them.
  /// - actions: fade weight from 0 to 1 for each identifier in `actions`. Idle motions default
  ///   to 1 and stop at 0. Other motions start when their weight leaves 0 and restart after it
  ///   returns to 0; their own fade in and fade out times are applied on top of the weight.
  func apply(
    _ values: inout [String: Float], at time: Double, tracked: Set<String>,
    actions: [String: Float], fading: Set<String> = [], influence: Float = 0
  ) {
    guard let set = actionSet, time.isFinite else { return }
    func weight(_ id: String, _ fallback: Float) -> Double {
      guard let w = actions[id] else { return Double(fallback) }
      return w.isFinite ? Double(min(1, max(0, w))) : 0
    }
    // Idle motions follow the clock alone, so they need no state of their own.
    let idle = set.idle.filter { weight($0.id, 1) > 0 }
    if !idle.isEmpty {
      var phase = time.truncatingRemainder(dividingBy: idle.reduce(0) { $0 + $1.duration })
      for motion in idle {
        guard phase < motion.duration else {
          phase -= motion.duration
          continue
        }
        // Motions that take turns fade at both ends so the hand-over does not jump.
        let turn = idle.count > 1 ? envelope(motion, phase, loop: false) : 1
        overlay(motion, &values, at: phase, weight: weight(motion.id, 1) * turn, excluding: tracked, fading: fading, influence: influence)
        break
      }
    }
    for action in set.actions where action.kind == .motion && action.group != "Idle" {
      let w = weight(action.id, 0)
      guard w > 0, let motion = set.motions[action.id] else {
        starts[action.id] = nil
        continue
      }
      var local = 0.0
      if let start = starts[action.id], start <= time { local = time - start } else {
        starts[action.id] = time
      }
      guard motion.loop || local < motion.duration else { continue }
      overlay(motion, &values, at: local, weight: w * envelope(motion, local, loop: motion.loop), excluding: nil)
    }
    for action in set.actions where action.kind == .expression {
      let w = weight(action.id, 0)
      guard w > 0, let expression = set.expressions[action.id] else { continue }
      for effect in expression.effects {
        let current = values[effect.parameter] ?? base[effect.parameter] ?? 0
        let next: Float
        switch effect.blend {
        case .add: next = current + effect.value * Float(w)
        case .multiply: next = current * (1 + (effect.value - 1) * Float(w))
        case .overwrite: next = current + (effect.value - current) * Float(w)
        }
        if next.isFinite { values[effect.parameter] = next }
      }
    }
  }

  /// Shared fade of a motion, as the Cubism queue weighs it: eased in and out, the smaller wins.
  private func envelope(_ motion: ModelActionSet.Motion, _ local: Double, loop: Bool) -> Double {
    var out = 1.0
    if !loop,motion.fadeOut > 0, local > motion.duration - motion.fadeOut {
      out = ease((motion.duration - local) / motion.fadeOut)
    }
    return min(motion.fadeIn > 0 ? ease(local / motion.fadeIn) : 1, out)
  }
  private func ease(_ progress: Double) -> Double {
    let p = min(1, max(0, progress))
    return 0.5 - 0.5 * cos(p * .pi)
  }

  private func overlay(
    _ motion: ModelActionSet.Motion, _ values: inout [String: Float], at local: Double,
    weight: Double, excluding tracked: Set<String>?, fading: Set<String> = [], influence: Float = 0
  ) {
    guard weight > 0, local.isFinite, motion.duration > 0 else { return }
    let time = motion.loop ? local.truncatingRemainder(dividingBy: motion.duration) : local
    let w = Float(weight)
    for curve in motion.curves {
      if tracked?.contains(curve.parameter) == true { continue }
      let current = values[curve.parameter] ?? base[curve.parameter] ?? 0
      let amount = fading.contains(curve.parameter) ? w * (1 - influence) : w
      let next = current + (curve.value(at: time) - current) * amount
      if next.isFinite { values[curve.parameter] = next }
    }
  }
}
