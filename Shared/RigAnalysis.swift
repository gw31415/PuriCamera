import Foundation

/// Rendered change of one parameter from its default toward each bound.
struct RigEffect: Equatable {
  var low: Bool, high: Bool
}

enum RigDecision: String, Codable, CaseIterable {
  case pending = "未確認", confirmed = "採用", rejected = "却下", disabled = "無効"
}

/// One suggested mapping and the user's review of it.
struct RigCandidate: Codable, Equatable, Identifiable {
  var output, name, input: String
  var confidence: Float
  /// nil when the render probe did not run.
  var lowChanges, highChanges: Bool?
  var low, base, high: Float
  var inverted = false
  var gain: Float = 1, strength: Float = 1
  var decision = RigDecision.pending
  var id: String { output }

  var rule: ExpressionRule? {
    guard let c = ExpressionChannel.dictionary[input], low <= base, base <= high, low < high,
      gain.isFinite, strength.isFinite else { return nil }
    // A two-state channel rests where the parameter's default already is.
    var neutral = c.neutral
    if c.low == 0, c.high == 1, c.neutral == 1, base < (low + high) / 2 { neutral = 0 }
    let gain = min(2, max(0.5, self.gain)), k = unit(strength)
    var r = ExpressionRule(input: input, output: output)
    r.id = "rig." + output
    r.neutral = neutral
    r.low = neutral - (neutral - c.low) / gain
    r.high = neutral + (c.high - neutral) / gain
    r.invert = inverted
    // A side without a visible change stays at the default.
    r.minimum = lowChanges == false && highChanges == true ? base : base + (low - base) * k
    r.maximum = highChanges == false && lowChanges == true ? base : base + (high - base) * k
    r.dead = 0.02
    return r
  }
}

/// Names a mapping only when the parameter's ID or display name says what it is.
enum RigAnalyzer {
  static let version = 1

  private static func words(_ text: String) -> Set<String> {
    var spaced = ""
    var previous: Character = " "
    // Preserve the side marker in names like EyeLSmile, as well as EyeSmileLeft.
    let characters = Array(text)
    for (i, c) in characters.enumerated() {
      let startsWord = i + 1 < characters.count && characters[i + 1].isLowercase
      if c.isUppercase && (previous.isLowercase || (previous.isUppercase && startsWord)) {
        spaced.append(" ")
      }
      spaced.append(c.isLetter ? c : " ")
      previous = c
    }
    var out = Set(spaced.lowercased().split(separator: " ").map(String.init))
    for w in out {
      if ["lx", "ly", "rx", "ry"].contains(w) { out.formUnion([String(w.prefix(1)), String(w.suffix(1))]) }
      if w == "eyeball" { out.formUnion(["eye", "ball"]) }
    }
    let japanese = [
      "左": "l", "右": "r", "口": "mouth", "唇": "lip", "目": "eye", "眉": "brow", "舌": "tongue", "頬": "cheek",
      "顎": "jaw", "鼻": "nose", "開": "open", "閉": "close", "笑": "smile", "すぼ": "round", "丸": "round",
      "幅": "width", "膨": "puff", "視線": "gaze", "瞳": "ball", "髪": "hair",
    ]
    for (key, value) in japanese where text.contains(key) { out.insert(value) }
    return out
  }

  private static func match(_ w: Set<String>) -> (String, Float)? {
    func has(_ any: String...) -> Bool { any.contains(where: w.contains) }
    if has("hair", "physic", "physics", "mouse", "toggle") { return nil }
    let left = has("l", "left"), right = has("r", "right")
    let side = left == right ? nil : left ? "L" : "R"
    let mouth = has("mouth", "lip", "lips")
    if has("tongue") { return has("x", "y") ? nil : ("face.tongueOut", 1) }
    if has("jaw") { return has("open") ? ("face.jawOpen", 1) : nil }
    if has("cheek") {
      // Cubism's customary cheek parameter is often a blush rather than a muscle movement.
      return has("puff") ? ("face.cheekPuff", 1) : ("face.cheek", 0.45)
    }
    if has("nose") { return has("sneer") ? ("face.noseSneer", 1) : nil }
    if mouth {
      if has("close") { return ("face.lipClose", 1) }
      if has("pucker", "funnel", "round") { return ("face.lipRound", 1) }
      if has("wide", "width", "stretch") { return ("face.lipWidth", 1) }
      if has("open") { return ("face.mouthOpen", 1) }
      if has("form") { return ("face.mouthForm", 1) }
      if has("x", "shift") { return ("face.mouthShift", 1) }
      return nil
    }
    if has("gaze") || has("eye") && has("ball") {
      return has("x") != has("y") ? (has("x") ? "face.gazeX" : "face.gazeY", 1) : nil
    }
    guard let side else { return nil }
    if has("eye") {
      if has("smile") { return ("face.eye\(side)Smile", 1) }
      if has("wide") { return ("face.eye\(side)Wide", 1) }
      if has("squint") { return ("face.eye\(side)Squint", 1) }
      if has("close", "blink") { return ("face.blink\(side)", 1) }
      if has("open") { return ("face.eye\(side)Open", 1) }
    }
    if has("brow") {
      if has("inner") { return ("face.brow\(side)Inner", 1) }
      if has("outer") { return ("face.brow\(side)Outer", 1) }
      if has("y") { return ("face.brow\(side)Inner", 0.7) }
    }
    return nil
  }

  /// Outputs that already have an owner: built-in channels, direct ARKit, rules or adjustments.
  static func protected(_ profile: Profile, _ model: String) -> Set<String> {
    Set((profile.v2?.rules[model] ?? []).map(\.output))
      .union((profile.params[model] ?? [:]).keys)
      .union(Channel.all.map(\.id))
      .union(["ParamBreath"])
  }

  static func suggest(
    _ axes: [ModelAxis], labels: [String: String], effects: [String: RigEffect] = [:], profile: Profile,
    model: String
  ) -> [RigCandidate] {
    let taken = protected(profile, model)
    return axes.compactMap { axis in
      guard !taken.contains(axis.id), ExpressionChannel.arkitAlias(axis.id) == nil,
        [axis.low, axis.base, axis.high].allSatisfy(\.isFinite), axis.high > axis.low
      else { return nil }
      let id = words(axis.id), name = words(labels[axis.id] ?? "")
      // Opposite sides in ID and label are not resolved by guessing.
      guard let found = match(id.union(name)) else { return nil }
      var confidence: Float = match(id)?.0 == found.0 && match(name)?.0 == found.0 ? 0.8 : 0.6
      confidence *= found.1
      let effect = effects[axis.id]
      if effect.map({ !$0.low && !$0.high }) == true { confidence *= 0.5 }
      return RigCandidate(
        output: axis.id, name: labels[axis.id] ?? axis.id, input: found.0, confidence: confidence,
        lowChanges: effect?.low, highChanges: effect?.high, low: axis.low, base: axis.base,
        high: axis.high, strength: confidence < 0.6 ? 0.6 : 1)
    }
  }

  /// Moves each parameter on a private instance and compares geometry and opacity, at rest and
  /// with the mouth open. A live avatar is never touched. Run off the main thread.
  static func measure(_ file: ModelFile, only: Set<String>) throws -> [String: RigEffect] {
    let avatar = try Avatar(file), model = avatar.model
    func render(_ values: [Float]) -> [Float] {
      for i in values.indices { csmGetParameterValues(model)[i] = values[i] }
      csmUpdateModel(model)
      var out = [Float]()
      for i in 0..<Int(csmGetDrawableCount(model)) {
        out.append(csmGetDrawableOpacities(model)[i])
        guard let p = csmGetDrawableVertexPositions(model)[i] else { continue }
        for v in 0..<Int(csmGetDrawableVertexCounts(model)[i]) {
          out.append(p[v].X)
          out.append(p[v].Y)
        }
      }
      return out
    }
    var poses = [avatar.base]
    if let j = avatar.ids["ParamMouthOpenY"] {
      var open = avatar.base
      open[j] = csmGetParameterMaximumValues(model)[j]
      poses.append(open)
    }
    var result = [String: RigEffect]()
    for pose in poses {
      let rest = render(pose)
      for (id, j) in avatar.ids where only.contains(id) {
        try Task.checkCancellation()
        func changes(_ bound: Float) -> Bool {
          var values = pose
          values[j] = bound
          return zip(rest, render(values)).contains { abs($0 - $1) > 0.0001 }
        }
        var e = result[id] ?? RigEffect(low: false, high: false)
        e.low = changes(csmGetParameterMinimumValues(model)[j]) || e.low
        e.high = changes(csmGetParameterMaximumValues(model)[j]) || e.high
        result[id] = e
      }
    }
    return result
  }

  static func analyze(_ file: ModelFile, profile: Profile) throws -> [RigCandidate] {
    let labels = file.labels.compactMapValues(\.Name)
    let first = suggest(file.axes, labels: labels, profile: profile, model: file.id)
    let effects = try measure(file, only: Set(first.map(\.output)))
    return suggest(file.axes, labels: labels, effects: effects, profile: profile, model: file.id)
  }
}

/// Device-local review state for one model, its attached files and this analyzer. It is kept
/// outside `profile.v2`, so only rules the user adds to the draft ever reach another device.
struct RigRecord: Codable, Equatable {
  var candidates = [RigCandidate]()
  /// The assignments the candidates were computed against.
  var fingerprint: Fingerprint?
  var disabled = Set<String>()
  /// The rules of the latest addition, for one undo.
  var added = [ExpressionRule]()
  /// Keep the candidates and the previous undo intact until these unique rule IDs
  /// return in an applied profile. An abandoned draft cannot match a later addition.
  private var staged: [ExpressionRule]?

  struct Fingerprint: Codable, Equatable {
    var rules: [ExpressionRule]
    var params: [String: Adjustment]
    init(_ profile: Profile, _ model: String) {
      rules = profile.v2?.rules[model] ?? []
      params = profile.params[model] ?? [:]
    }
  }

  static func key(_ file: ModelFile) -> String {
    "rig.v\(RigAnalyzer.version).\(file.id).\(file.manifest)"
  }
  static func load(_ file: ModelFile, _ defaults: UserDefaults) -> RigRecord {
    defaults.data(forKey: key(file)).flatMap { try? JSONDecoder().decode(RigRecord.self, from: $0) }
      ?? RigRecord()
  }
  func save(_ file: ModelFile, _ defaults: UserDefaults) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key(file)) }
  }
  static func delete(_ file: ModelFile, _ defaults: UserDefaults) {
    defaults.removeObject(forKey: key(file))
  }

  mutating func replace(_ found: [RigCandidate], profile: Profile, model: String) {
    candidates = found.map {
      var c = $0
      if disabled.contains(c.output) { c.decision = .disabled }
      return c
    }
    fingerprint = Fingerprint(profile, model)
  }

  mutating func decide(_ output: String, _ decision: RigDecision) {
    guard let i = candidates.firstIndex(where: { $0.output == output }) else { return }
    candidates[i].decision = decision
    if decision == .disabled { disabled.insert(output) } else { disabled.remove(output) }
  }

  /// Project onto a draft without consuming the saved candidates or undo.
  func projected(_ profile: Profile, model: String) -> RigRecord {
    var copy = self
    copy.reconcile(profile, model: model)
    return copy
  }

  private mutating func reconcile(_ profile: Profile, model: String) {
    guard profile.model == model else { return }
    let rules = profile.v2?.rules[model] ?? []
    let accepted = (staged ?? []).filter { rules.contains($0) }
    if !accepted.isEmpty {
      added = accepted
      candidates.removeAll { c in accepted.contains { $0.output == c.output } }
      // Preserve staleness for unrelated changes, including manual edits.
      let existing = fingerprint?.rules ?? []
      fingerprint?.rules += accepted.filter { !existing.contains($0) }
      staged = nil
    } else {
      let removed = added.filter { !rules.contains($0) }
      fingerprint?.rules.removeAll { removed.contains($0) }
      added.removeAll { removed.contains($0) }
    }
  }

  static func confirm(_ profile: Profile, file: ModelFile, defaults: UserDefaults = .standard) {
    guard profile.model == file.id else { return }
    let saved = load(file, defaults)
    let applied = saved.projected(profile, model: file.id)
    if applied != saved { applied.save(file, defaults) }
  }

  func stale(_ profile: Profile, model: String) -> Bool {
    profile.model != model || fingerprint != Fingerprint(profile, model)
  }

  /// Adds confirmed candidates to the draft. Refuses results computed for another model or
  /// for assignments that have since changed.
  @discardableResult mutating func apply(to profile: inout Profile, model: String) -> Bool {
    let view = projected(profile, model: model)
    guard !view.stale(profile, model: model) else { return false }
    let taken = RigAnalyzer.protected(profile, model)
    let rules = view.candidates.filter { $0.decision == .confirmed && !taken.contains($0.output) }
      .compactMap(\.rule).map { rule in
        var unique = rule
        unique.id = UUID().uuidString
        return unique
      }
    guard !rules.isEmpty else { return false }
    profile.expression.rules[model, default: []] += rules
    staged = (staged ?? []).filter { view.added.contains($0) } + rules
    return true
  }

  /// Removes only the added rules that are still exactly as generated.
  func undo(in profile: inout Profile, model: String) {
    guard profile.model == model, let rules = profile.v2?.rules[model] else { return }
    let undoable = projected(profile, model: model).added
    let kept = rules.filter { !undoable.contains($0) }
    if kept != rules { profile.expression.rules[model] = kept.isEmpty ? nil : kept }
  }
}
