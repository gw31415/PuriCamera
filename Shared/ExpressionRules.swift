import Foundation

enum ExpressionPreset: String, Codable, CaseIterable {
  case legacy = "互換", natural = "自然", anime = "アニメ", meeting = "Web会議", stream = "配信", eco = "省電力"
  /// Multiplier for expression-related channels around their neutral value.
  var gain: Float {
    switch self {
    case .anime: return 1.45
    case .meeting: return 0.8
    case .stream: return 1.18
    default: return 1
    }
  }
  /// Multiplier for the added motions. Legacy keeps the v0.1 pipeline instead.
  var idle: Float {
    switch self {
    case .anime: return 1.25
    case .meeting: return 0.7
    case .stream: return 1.1
    case .eco: return 0.25
    default: return 1
    }
  }
}

/// Per-model expression settings. A preset only scales what is already enabled: it never
/// changes a microphone permission or a manual fixed value.
struct ExpressionSettings: Codable, Equatable {
  var preset: ExpressionPreset = .natural
  /// Strength of the added motions (§3 step 6). 0 leaves breathing, gaze and body at rest.
  var intensity: Float = 1, breath: Float = 0.7, period: Float = 3.7, saccade: Float = 0.025
  /// Seconds by which the body trails the head.
  var bodyLag: Float = 0.12
  /// Share of the audio-driven opening. The face takes the rest (§5).
  var lipSync: Float = 0.25
  /// Model ID to the rules that map common channels onto that model's parameters.
  var rules = [String: [ExpressionRule]]()
  var gestures = [ExpressionGesture]()
  /// Model ID: the negative direction of the mouth form means rounded lips.
  var rounding = [String: Bool]()
  /// Expression channel to the model action it fades in. Empty by default.
  var actions = [String: String]()
  /// Channel ID to its resting value, removed before any response curve.
  var neutral = [String: Float]()
}

extension ExpressionSettings {
  private enum CodingKeys: String, CodingKey {
    case preset, intensity, breath, period, saccade, bodyLag, lipSync, rules, gestures, rounding, actions, neutral
  }
  // Fields added later decode with their defaults, and an unknown preset falls back.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    preset = (try? c.decodeIfPresent(ExpressionPreset.self, forKey: .preset)) ?? .natural
    intensity = try c.decodeIfPresent(Float.self, forKey: .intensity) ?? 1
    breath = try c.decodeIfPresent(Float.self, forKey: .breath) ?? 0.7
    period = try c.decodeIfPresent(Float.self, forKey: .period) ?? 3.7
    saccade = try c.decodeIfPresent(Float.self, forKey: .saccade) ?? 0.025
    bodyLag = try c.decodeIfPresent(Float.self, forKey: .bodyLag) ?? 0.12
    lipSync = try c.decodeIfPresent(Float.self, forKey: .lipSync) ?? 0.25
    rules = try c.decodeIfPresent([String: [ExpressionRule]].self, forKey: .rules) ?? [:]
    gestures = try c.decodeIfPresent([ExpressionGesture].self, forKey: .gestures) ?? []
    rounding = try c.decodeIfPresent([String: Bool].self, forKey: .rounding) ?? [:]
    actions = try c.decodeIfPresent([String: String].self, forKey: .actions) ?? [:]
    neutral = try c.decodeIfPresent([String: Float].self, forKey: .neutral) ?? [:]
  }
}

/// A gesture turns a common channel into a model action. Start and release thresholds
/// give hysteresis, `hold` is the minimum duration, `cooldown` the wait before a new
/// start, `group` a set of gestures of which only one runs and `fade` the fade time.
struct ExpressionGesture: Codable, Equatable, Identifiable {
  var id = UUID().uuidString
  var input = "face.winkLeft"
  var start: Float = 0.8, release: Float = 0.4, hold: Float = 0.18
  var cooldown: Float = 0.4, fade: Float = 0.12
  var group = "wink"
  var action = ""
}

extension ExpressionGesture {
  private enum CodingKeys: String, CodingKey { case id, input, start, release, hold, cooldown, fade, group, action }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
    input = try c.decodeIfPresent(String.self, forKey: .input) ?? "face.winkLeft"
    start = try c.decodeIfPresent(Float.self, forKey: .start) ?? 0.8
    release = try c.decodeIfPresent(Float.self, forKey: .release) ?? 0.4
    hold = try c.decodeIfPresent(Float.self, forKey: .hold) ?? 0.18
    cooldown = try c.decodeIfPresent(Float.self, forKey: .cooldown) ?? 0.4
    fade = try c.decodeIfPresent(Float.self, forKey: .fade) ?? 0.12
    group = try c.decodeIfPresent(String.self, forKey: .group) ?? "wink"
    action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
  }
}

/// One mapping rule (§4). It reads a single common channel from the input snapshot and
/// writes one model parameter. `neutral` splits the response into a negative and a positive
/// half, each reaching its own bound along a monotonic curve.
struct ExpressionRule: Codable, Equatable, Identifiable {
  enum Blend: String, Codable, CaseIterable {
    case average = "加重平均", add = "加算", multiply = "乗算", maximum = "最大", minimum = "最小", replace = "上書き"
  }
  var id = UUID().uuidString
  var input, output: String
  var low: Float = 0, neutral: Float = 0, high: Float = 1
  var minimum: Float?, maximum: Float?
  var curve: Float = 1, weight: Float = 1, dead: Float = 0
  var invert = false
  var condition = ""
  var threshold: Float = 0.5
  var blend = Blend.replace
  var priority = 0

  func map(_ value: Float, _ axis: ExpressionAxis) -> Float {
    let span = value < neutral ? neutral - low : high - neutral
    // A side without a range (a unipolar input below neutral) rests at the base value.
    let t = span <= 0 ? 0 : unit((abs(value - neutral) / span - dead) / max(1 - dead, 0.00001))
    let bound = (value < neutral) != invert ? minimum ?? axis.low : maximum ?? axis.high
    return axis.base + (bound - axis.base) * pow(t, max(0.01, curve))
  }

  /// Why the rule cannot run, or nil. Rules read the snapshot only, so a rule whose input is
  /// another rule's output is reported as a missing input rather than followed.
  func issue(channels: [String: ExpressionChannel] = ExpressionChannel.dictionary, axes: [String: ExpressionAxis]) -> String? {
    guard axes[output] != nil else { return "出力先のパラメータがありません" }
    guard channels[input] != nil else { return "入力チャンネルがありません" }
    guard condition.isEmpty || channels[condition] != nil else { return "条件チャンネルがありません" }
    guard [low, neutral, high, curve, weight, dead, threshold].allSatisfy(\.isFinite), curve >= 0,
          high > neutral, neutral >= low, dead >= 0, dead < 1 else { return "入力範囲を確認してください" }
    if [minimum, maximum].contains(where: { $0.map { !$0.isFinite } ?? false }) {
      return "出力範囲を確認してください"
    }
    return nil
  }

  static func apply(_ rules: [Self], inputs: [String: Float], axes: [String: ExpressionAxis],
                     values: inout [String: Float]) {
    for (id, group) in Dictionary(grouping: rules, by: \.output) {
      guard let axis = axes[id] else { continue }
      let ordered = group.sorted { ($0.priority, $0.id) < ($1.priority, $1.id) }
      var sum: Float = 0, total: Float = 0
      func target(_ r: Self) -> Float? {
        guard let x = inputs[r.input], x.isFinite, r.weight.isFinite,
          r.condition.isEmpty || (inputs[r.condition] ?? -.infinity) >= r.threshold else { return nil }
        return r.map(x, axis)
      }
      for r in ordered where r.blend == .average && r.weight > 0 {
        if let x = target(r) { sum += x * r.weight; total += r.weight }
      }
      // The weighted average replaces the layer below it (a direct channel or a v0.1
      // adjustment). Without a valid weight that layer stays, or the neutral value if none.
      var result = total > 0 ? sum / total : values[id] ?? axis.base
      for r in ordered where r.blend != .average {
        guard let x = target(r) else { continue }
        let k = unit(r.weight)
        switch r.blend {
        case .add: result += (x - axis.base) * r.weight
        case .multiply: result *= 1 + (x - 1) * k
        case .minimum: result += (min(x, result) - result) * k
        case .maximum: result += (max(x, result) - result) * k
        case .replace: result += (x - result) * k
        case .average: break
        }
      }
      values[id] = axis.clamp(result)
    }
  }
}
extension ExpressionRule {
  init(input: String, output: String) {
    self.init(id: UUID().uuidString, input: input, output: output)
    // A signed or wide channel keeps its own range, so both of its sides respond.
    if let c = ExpressionChannel.dictionary[input] {
      low = min(0, c.low)
      high = c.high
    }
  }
  private enum CodingKeys: String, CodingKey {
    case id, input, output, low, neutral, high, minimum, maximum, curve, weight, dead, invert, condition, threshold, blend
    case priority
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
    input = try c.decode(String.self, forKey: .input)
    output = try c.decode(String.self, forKey: .output)
    low = try c.decodeIfPresent(Float.self, forKey: .low) ?? 0
    neutral = try c.decodeIfPresent(Float.self, forKey: .neutral) ?? 0
    high = try c.decodeIfPresent(Float.self, forKey: .high) ?? 1
    minimum = try c.decodeIfPresent(Float.self, forKey: .minimum)
    maximum = try c.decodeIfPresent(Float.self, forKey: .maximum)
    curve = try c.decodeIfPresent(Float.self, forKey: .curve) ?? 1
    weight = try c.decodeIfPresent(Float.self, forKey: .weight) ?? 1
    dead = try c.decodeIfPresent(Float.self, forKey: .dead) ?? 0
    invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
    condition = try c.decodeIfPresent(String.self, forKey: .condition) ?? ""
    threshold = try c.decodeIfPresent(Float.self, forKey: .threshold) ?? 0.5
    blend = (try? c.decodeIfPresent(Blend.self, forKey: .blend)) ?? .replace
    priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
  }
}
struct ExpressionAxis {
  var low, base, high: Float
  func clamp(_ x: Float) -> Float { x.isFinite ? min(high, max(low, x)) : base }
}
func unit(_ x: Float) -> Float { min(1, max(0, x)) }
