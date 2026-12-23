@testable import PuriCamera
import Foundation
import simd

// Deterministic checks of the expression engine against docs §3, §4, §5 and §8.
// Input is synthetic; no camera, microphone, model transfer or permission is involved.

var checks = 0, failures = 0
func check(_ ok: Bool, _ name: String) {
  checks += 1
  if !ok {
    failures += 1
    print("FAIL: " + name)
  }
}
func near(_ a: Float, _ b: Float, _ tolerance: Float = 0.001) -> Bool { abs(a - b) <= tolerance }
func amount(_ out: ExpressionEngine.Output, _ action: String) -> Float { out.actions[action] ?? 0 }

let session = UUID()
func frame(_ t: Double, _ values: [String: Float], face: Bool = true, sequence: UInt64? = nil,
           epoch: UInt64 = 0, confidence: [String: Float] = [:]) -> InputFrame {
  InputFrame(
    sessionID: session, epoch: epoch, sequence: sequence ?? UInt64((t * 1000).rounded()),
    captureTime: Int64((t * 1e6).rounded()), duration: 40_000,
    faceTime: face ? Int64((t * 1e6).rounded()) : nil, values: values, confidence: confidence)
}
/// All 52 coefficients at rest, with overrides.
func arkit(_ overrides: [String: Float] = [:]) -> [String: Float] {
  var v = [String: Float](minimumCapacity: 64)
  for (name, _, _) in ExpressionChannel.arkitTable { v["arkit." + name] = 0 }
  v.merge(overrides) { _, b in b }
  return v
}
/// What a v0.3 phone sends: the 52 coefficients plus the fourteen channels derived as in v0.1.
func face(_ overrides: [String: Float] = [:]) -> [String: Float] {
  let v = arkit(overrides)
  func b(_ n: String) -> Float { v["arkit." + n, default: 0] }
  var out = v
  out["ParamEyeLOpen"] = 1 - b("eyeBlinkLeft")
  out["ParamEyeROpen"] = 1 - b("eyeBlinkRight")
  out["ParamEyeBallX"] = b("eyeLookOutLeft") - b("eyeLookInLeft")
  out["ParamEyeBallY"] = b("eyeLookUpLeft") - b("eyeLookDownLeft")
  out["ParamMouthOpenY"] = b("jawOpen")
  out["ParamMouthForm"] = b("mouthSmileLeft") + b("mouthSmileRight") - b("mouthFrownLeft") - b("mouthFrownRight")
  out["ParamBrowLY"] = b("browInnerUp") - b("browDownLeft")
  out["ParamBrowRY"] = b("browInnerUp") - b("browDownRight")
  for id in ["ParamAngleX", "ParamAngleY", "ParamAngleZ", "ParamBodyAngleX", "ParamBodyAngleY", "ParamBodyAngleZ"] {
    out[id] = overrides[id] ?? 0
  }
  return out
}
let audio: [String: Float] = ["audio.level": 0.8, "audio.speech": 1, "audio.open": 1, "audio.closure": 0]
var glide = [String: (from: Float, at: Int64)]()

struct Run {
  var engine = ExpressionEngine()
  var settings = ExpressionSettings()
  var adjustments = [String: Adjustment]()
  var t = 0.0
  mutating func step(_ values: [String: Float], face: Bool = true, dt: Double = 1.0 / 30, epoch: UInt64 = 0,
                     confidence: [String: Float] = [:]) -> ExpressionEngine.Output {
    t += dt
    engine.evaluate(frame(t, values, face: face, epoch: epoch, confidence: confidence), settings, adjustments)
    return engine.output
  }
}
func settle(_ run: inout Run, _ values: [String: Float], _ count: Int = 30, face: Bool = true,
            confidence: [String: Float] = [:]) -> ExpressionEngine.Output {
  var last = ExpressionEngine.Output()
  for _ in 0..<count { last = run.step(values, face: face, confidence: confidence) }
  return last
}
func axes(_ spec: [(String, Float, Float, Float)]) -> [String: ExpressionAxis] {
  Dictionary(spec.map { ($0.0, ExpressionAxis(low: $0.1, base: $0.2, high: $0.3)) }, uniquingKeysWith: { a, _ in a })
}
func snapshot(_ values: [String: Float], tracked: Set<String> = []) -> ExpressionEngine.Output {
  var out = ExpressionEngine.Output()
  out.values = values
  out.tracked = tracked
  return out
}
func mapped(_ model: ExpressionModel, _ values: [String: Float], tracked: Set<String> = []) -> [String: Float] {
  model.map(snapshot(values, tracked: tracked), at: 1_000_000, glide: &glide, wasFixed: [], previous: [:]).values
}
func rule(_ input: String, _ output: String, id: String = "r", blend: ExpressionRule.Blend = .replace,
          weight: Float = 1, priority: Int = 0, condition: String = "", threshold: Float = 0.5,
          low: Float = 0, neutral: Float = 0, high: Float = 1, minimum: Float? = nil, maximum: Float? = nil,
          curve: Float = 1, invert: Bool = false, dead: Float = 0) -> ExpressionRule {
  ExpressionRule(
    id: id, input: input, output: output, low: low, neutral: neutral, high: high, minimum: minimum,
    maximum: maximum, curve: curve, weight: weight, dead: dead, invert: invert, condition: condition,
    threshold: threshold, blend: blend, priority: priority)
}
func runRules(_ rules: [ExpressionRule], _ inputs: [String: Float], _ axes: [String: ExpressionAxis],
              base: [String: Float] = [:]) -> [String: Float] {
  var values = base
  ExpressionRule.apply(rules, inputs: inputs, axes: axes, values: &values)
  return values
}
func synthesized(_ overrides: [String: Float], _ id: String, gain: Float = 1, rounding: Bool = false) -> Float {
  ExpressionEngine.synthesize(face(overrides), [:], gain: gain, rounding: rounding)[id] ?? .nan
}

// MARK: §3 input contract

do {
  let names = ExpressionChannel.arkitTable.map(\.0)
  check(names.count == 52 && Set(names).count == 52, "52 distinct ARKit coefficients")
  check(ExpressionChannel.dictionary.count == ExpressionChannel.all.count, "channel IDs are unique")
  check(ExpressionChannel.dictionary["audio.fricative"] != nil, "voice contract is fixed where no extractor exists yet")
  for (axis, name) in [("ParamEyeBlinkLeft", "eyeBlinkLeft"), ("EyeBlinkLeft", "eyeBlinkLeft"),
                       ("arkit.jawOpen", "jawOpen"), ("ParamTongueOut", "tongueOut")] {
    check(ExpressionChannel.arkitAlias(axis) == name, "alias \(axis)")
  }
  for axis in ["ParamEyeLOpen", "EyeOpen", "ParamAngleX", "MouthOpen", "ParamEyeBlink"] {
    check(ExpressionChannel.arkitAlias(axis) == nil, "no alias \(axis)")
  }
  check(ExpressionChannel.validate("arkit.jawOpen", 1.05) == 1, "small excess is clamped")
  check(ExpressionChannel.validate("arkit.jawOpen", 1.2) == nil, "beyond the margin is invalid")
  check(ExpressionChannel.validate("arkit.jawOpen", -0.05) == 0, "small negative is clamped")
  check(ExpressionChannel.validate("arkit.jawOpen", -0.2) == nil, "negative is invalid")
  check(ExpressionChannel.validate("arkit.jawOpen", .nan) == nil, "NaN is invalid")
  check(ExpressionChannel.validate("arkit.jawOpen", .infinity) == nil, "infinity is invalid")
  check(ExpressionChannel.validate("nope", 1) == nil, "unknown ID is skipped")
  check(ExpressionChannel.validate("ParamAngleX", 75) == 75, "standard channel keeps the loose v0.1 range")
  check(ExpressionChannel.validate("head.x", 0.3) == 0.3 && ExpressionChannel.validate("head.x", 1.9) == 0.5,
        "head position in metres is clamped")
  check(ExpressionChannel.validate("head.x", 5) == nil, "head position beyond 2 m is invalid")
}

// An invalid sample disables its own channel only.
do {
  var run = Run()
  var broken = face(["arkit.mouthSmileLeft": 0.5, "arkit.mouthSmileRight": 0.5])
  broken["arkit.jawOpen"] = .nan
  broken["ParamMouthOpenY"] = 0.3
  var out = settle(&run, broken)
  check(near(out.values["face.jawOpen", default: .nan], 0.3) && out.validity["ParamMouthOpenY"] == .valid,
        "an invalid coefficient falls back to the v0.1 channel")
  broken["ParamMouthOpenY"] = .nan
  var bare = Run()
  out = settle(&bare, broken)
  check(out.values["face.jawOpen"] == nil && out.values["ParamMouthOpenY"] == 0
        && out.validity["ParamMouthOpenY"] == .missing, "a missing jaw is not a measurement")
  check(near(out.values["ParamMouthForm", default: .nan], 1), "other channels still arrive")
  let partial = run.step(face(["arkit.eyeBlinkLeft": .infinity]))
  check(partial.values["ParamEyeLOpen"] == 1 && partial.values["face.blinkL"] == nil, "non-finite blink is dropped")
}

// Missing values stay missing, a new source holds no old gaze and unusable rules are ignored.
do {
  let bare = ExpressionEngine.synthesize(["arkit.jawOpen": 0.2, "ParamEyeLOpen": 1.4], [:], gain: 1, rounding: false)
  check(bare["face.mouthForm"] == nil && bare["ParamMouthForm"] == nil, "no corners, no mouth form")
  check(bare["face.eyeLOpen"] == 1, "a loose v0.1 eye value stays in the synthesized range")
  let half = ExpressionEngine.synthesize(["ParamEyeBallY": 0.4], [:], gain: 1, rounding: false)
  check(half["face.gazeX"] == nil && half["face.gazeY"] == 0.4, "a missing gaze axis is not zero")
  var run = Run()
  _ = settle(&run, face(["arkit.eyeLookOutLeft": 1, "arkit.eyeLookInRight": 1]))
  var out = settle(&run, ["arkit.jawOpen": 0])
  check(out.values["face.gazeX", default: 0] > 0.9, "the same source keeps its last gaze")
  for _ in 0..<30 { out = run.step(["arkit.jawOpen": 0], epoch: 1) }
  check(abs(out.values["face.gazeX", default: .nan]) < 0.03, "a new source does not hold the old gaze")
  let model = ExpressionModel(axes: axes([("ParamJawOpen", 0, 0, 1)]), rules: [rule("nope", "ParamJawOpen")])
  check(model.rules.count == 1 && model.rules.first?.input == "arkit.jawOpen", "an unusable rule keeps the direct path")
  let axis = ExpressionAxis(low: -1, base: 0, high: 1)
  let signed = ExpressionRule(input: "face.gazeX", output: "A")
  check(signed.low == -1 && near(signed.map(-0.5, axis), -0.5), "a new signed rule is proportional")
  check(rule("face.smile", "A").map(-0.5, axis) == 0, "no range below neutral rests")
}

// MARK: §4 rules

do {
  let a = axes([("A", -1, 0, 1), ("B", 0, 0.5, 1), ("C", -30, 0, 30), ("D", -0.5, 0, 2), ("M", 0, 1, 8)])
  let average = [rule("x1", "A", id: "1", blend: .average, weight: 1), rule("x2", "A", id: "2", blend: .average, weight: 3)]
  check(near(runRules(average, ["x1": 1, "x2": 0], a)["A", default: .nan], 0.25), "average is normalized by the valid weights")
  check(near(runRules(average, ["x2": 0.6], a)["A", default: .nan], 0.6), "a missing input drops out of the average")
  check(runRules(average, [:], a)["A"] == 0, "no valid weight returns to the neutral value")
  check(runRules(average, [:], a, base: ["A": 0.6])["A"] == 0.6, "no valid weight keeps the lower layer")
  let gated = rule("x", "A", condition: "c")
  check(runRules([gated], ["x": 1, "c": 0.3], a)["A"] == 0 && runRules([gated], ["x": 1, "c": 0.7], a)["A"] == 1,
        "condition threshold")
  let inverted = rule("s", "A", neutral: 0.5, invert: true)
  check(runRules([inverted], ["s": 1], a)["A"] == -1 && runRules([inverted], ["s": 0], a)["A"] == 1, "inversion")
  let wide = rule("x", "D", low: -1, high: 1)
  check(runRules([wide], ["x": -1], a)["D"] == -0.5 && runRules([wide], ["x": 1], a)["D"] == 2,
        "asymmetric range reaches each bound separately")
  check(near(runRules([wide], ["x": 0.5], a)["D", default: .nan], 1) && runRules([wide], ["x": 3], a)["D"] == 2,
        "response is monotonic and clamped to the input range")
  let limited = rule("x", "A", low: -1, minimum: -0.2, maximum: 0.9)
  check(runRules([limited], ["x": 1], a)["A"] == 0.9 && runRules([limited], ["x": -1], a)["A"] == -0.2, "rule bounds")
  check(near(runRules([rule("x", "A", curve: 2)], ["x": 0.5], a)["A", default: .nan], 0.25), "curve")
  check(near(runRules([rule("x", "A", dead: 0.5)], ["x": 0.75], a)["A", default: .nan], 0.5), "dead zone")
  check(runRules([rule("x", "A", id: "a", priority: 1), rule("y", "A", id: "b", priority: 5)], ["x": 0.2, "y": 0.9], a)["A"] == 0.9,
        "lower priority is applied first")
  check(runRules([rule("x", "A", id: "b"), rule("y", "A", id: "a")], ["x": 0.2, "y": 0.9], a)["A", default: .nan] - 0.2 < 0.001 && runRules([rule("x", "A", id: "b"), rule("y", "A", id: "a")], ["x": 0.2, "y": 0.9], a)["A", default: .nan] > 0.199,
        "equal priority follows the rule ID, the later one wins")
  check(near(runRules([rule("x", "A", blend: .add)], ["x": 0.5], a, base: ["A": 0.2])["A", default: .nan], 0.7), "add")
  check(near(runRules([rule("x", "A", blend: .add, weight: 0.5)], ["x": 0.5], a, base: ["A": 0.2])["A", default: .nan], 0.45), "add weight")
  check(runRules([rule("x", "M", blend: .multiply, high: 2, maximum: 2)], ["x": 2], a)["M"] == 2
        && runRules([rule("x", "M", blend: .multiply, high: 2, maximum: 2)], ["x": 2], a, base: ["M": 3])["M"] == 6, "multiply")
  check(runRules([rule("x", "A", blend: .maximum, low: -1)], ["x": -0.5], a, base: ["A": 0.2])["A"] == 0.2
        && runRules([rule("x", "A", blend: .minimum, low: -1)], ["x": -0.5], a, base: ["A": 0.2])["A"] == -0.5, "maximum and minimum")
  check(near(runRules([rule("x", "A", weight: 0.5)], ["x": 1], a)["A", default: .nan], 0.5), "partial replacement")
  check(runRules([rule("x", "A", blend: .add)], ["x": 5], a)["A"] == 1, "result stays inside the model range")
  check(runRules([rule("z", "A")], [:], a, base: ["A": 0.6])["A"] == 0.6, "missing input leaves the parameter")
  check(runRules([rule("x", "A")], ["x": .nan], a)["A"] == 0, "non-finite input never fires")
  check(rule("face.smile", "Nothing").issue(axes: a) == "出力先のパラメータがありません", "issue: output")
  check(rule("A", "A").issue(axes: a) == "入力チャンネルがありません", "issue: an output is not an input")
  check(rule("face.smile", "A", condition: "gone").issue(axes: a) == "条件チャンネルがありません", "issue: condition")
  check(rule("face.smile", "A", low: 0.5).issue(axes: a) == "入力範囲を確認してください", "issue: range")
  check(rule("face.smile", "A").issue(axes: a) == nil, "issue: valid rule")
}

// MARK: §4 model fixtures

do {
  // 開閉のみ: nothing is generated from rounding or smiling.
  let only = ExpressionModel(axes: axes([("ParamMouthOpenY", 0, 0, 1)]))
  var smiler = Run(), opener = Run()
  let smiled = settle(&smiler, face(["arkit.mouthSmileLeft": 0.9, "arkit.mouthSmileRight": 0.9, "arkit.mouthPucker": 0.9]))
  check(mapped(only, smiled.values)["ParamMouthOpenY"] == 0, "open-only model stays closed for a smile")
  let opened = settle(&opener, face(["arkit.jawOpen": 0.5]))
  check(near(mapped(only, opened.values)["ParamMouthOpenY", default: .nan], 0.75), "open-only model follows the opening with the v0.1 gain")
  // 開閉＋変形: corners drive the form.
  let plain = ExpressionModel(axes: axes([("ParamMouthOpenY", 0, 0, 1), ("ParamMouthForm", -1, 0, 1)]))
  let corners: [String: Float] = ["arkit.mouthSmileLeft": 0.6, "arkit.mouthSmileRight": 0.6, "arkit.mouthPucker": 0.2,
                                  "arkit.jawOpen": 0.3]
  let shaped = ExpressionEngine.synthesize(face(corners), [:], gain: 1, rounding: false)
  check(mapped(plain, shaped)["ParamMouthForm"] == 1, "corners drive the form")
  check(mapped(plain, ExpressionEngine.synthesize(face(["arkit.mouthPucker": 0.8]), [:], gain: 1, rounding: true))["ParamMouthForm"] == -1,
        "a model that uses the negative side for rounding rounds")
  check(mapped(plain, ExpressionEngine.synthesize(face(["arkit.mouthPucker": 0.8]), [:], gain: 1, rounding: false))["ParamMouthForm"] == 0,
        "other models ignore rounding")
  // 拡張リグ: vowels go to their own axes through rules.
  let vowels = ExpressionModel(
    axes: axes([("VowelA", 0, 0, 1), ("VowelI", 0, 0, 1), ("VowelU", 0, 0, 1), ("Rounded", -1, 0, 1)]),
    rules: [rule("audio.A", "VowelA"), rule("audio.I", "VowelI"), rule("audio.U", "VowelU"),
            rule("face.lipRound", "Rounded", maximum: -0.5)])
  let said = mapped(vowels, ["audio.A": 1, "audio.I": 0, "audio.U": 0, "face.lipRound": 0.4])
  check(said["VowelA"] == 1 && said["VowelI"] == 0 && said["VowelU"] == 0, "per-vowel rig")
  check(near(said["Rounded", default: .nan], -0.2), "custom bound")
  check(mapped(vowels, [:])["VowelA"] == 0, "no audio leaves the vowels at rest")
  // 独自 ID: only an explicit rule moves it.
  let custom = ExpressionModel(axes: axes([("HappyFace", -1, 0.3, 1)]),
                               rules: [rule("face.smile", "HappyFace", maximum: 0.9, curve: 2)])
  check(near(mapped(custom, ["face.smile": 0.5])["HappyFace", default: .nan], 0.45), "custom ID, curve and bound")
  check(mapped(ExpressionModel(axes: axes([("HappyFace", -1, 0.3, 1)])), ["face.smile": 1])["HappyFace"] == nil,
        "an unassigned custom parameter is left to the model")
  // ARKit 互換: a matching coefficient is fed directly, once.
  let compatible = ExpressionModel(axes: axes([("ParamEyeBlinkLeft", 0, 0, 1), ("ParamMouthPucker", -1, 0, 1),
                                               ("ParamJawOpen", 0, 0, 1), ("ParamMouthOpenY", 0, 0, 1)]))
  let direct = mapped(compatible, ["arkit.eyeBlinkLeft": 0.7, "arkit.mouthPucker": 0.5, "arkit.jawOpen": 0.4,
                                   "face.mouthOpen": 0.4, "ParamMouthOpenY": 0.4], tracked: ["arkit.eyeBlinkLeft", "face.mouthOpen"])
  check(near(direct["ParamEyeBlinkLeft", default: .nan], 0.7) && near(direct["ParamMouthPucker", default: .nan], 0.5), "direct coefficients")
  check(direct["ParamJawOpen"] == nil && direct["ParamMouthOpenY"] == 0.4, "no second path beside a standard parameter")
  check(compatible.rules.filter { $0.priority == -1000 }.count == 2, "only unambiguous coefficients are direct")
  let jaw = ExpressionModel(axes: axes([("ParamJawOpen", 0, 0, 1)]))
  check(near(mapped(jaw, ["arkit.jawOpen": 0.4])["ParamJawOpen", default: .nan], 0.4), "direct coefficient without a standard parameter")
  let overridden = ExpressionModel(axes: axes([("ParamJawOpen", 0, 0, 1)]), rules: [rule("face.jawOpen", "ParamJawOpen", curve: 2)])
  check(overridden.rules.count == 1 && overridden.rules[0].input == "face.jawOpen", "a user rule replaces the direct path")
  // v0.1 adjustments keep their meaning where no rule covers the parameter.
  var gain = Adjustment()
  gain.gain = 2
  var follow = Adjustment()
  follow.source = "ParamEyeBallX"
  follow.gain = 3
  follow.lo = -1
  follow.hi = 1
  let adjusted = ExpressionModel(
    axes: axes([("ParamEyeLOpen", 0, 1, 1), ("ParamHairSide", -1, 0, 1), ("ParamMouthForm", -1, 0, 1)]),
    rules: [rule("face.mouthForm", "ParamMouthForm", maximum: 0.5)], adjustments: ["ParamEyeLOpen": gain, "ParamHairSide": follow])
  let moved = adjusted.map(
    snapshot(["ParamEyeLOpen": 0.7, "ParamEyeBallX": 0.5, "face.mouthForm": 1], tracked: ["ParamEyeBallX", "face.mouthForm"]),
    at: 0, glide: &glide, wasFixed: [], previous: [:])
  check(near(moved.values["ParamEyeLOpen", default: .nan], 0.4) && moved.values["ParamHairSide"] == 1, "v0.1 gain, source and range")
  check(moved.values["ParamMouthForm"] == 0.5, "a rule takes the place of a same-parameter adjustment")
  check(moved.tracked == ["ParamHairSide", "ParamMouthForm"], "tracked follows the inputs that move a parameter")
  var pin = Adjustment()
  pin.fixed = true
  pin.value = 0.25
  let pinned = ExpressionModel(axes: axes([("ParamEyeLOpen", 0, 1, 1)]),
                               rules: [rule("face.eyeLOpen", "ParamEyeLOpen")], adjustments: ["ParamEyeLOpen": pin])
  check(mapped(pinned, ["face.eyeLOpen": 0.9])["ParamEyeLOpen"] == 0.25, "fixed value wins over a rule")
  let free = ExpressionModel(axes: axes([("ParamEyeLOpen", 0, 1, 1)]))
  func released(_ t: Int64, was: Set<String>) -> Float {
    free.map(snapshot(["ParamEyeLOpen": 0.8]), at: t, glide: &glide, wasFixed: was, previous: ["ParamEyeLOpen": 0.25]).values["ParamEyeLOpen", default: .nan]
  }
  check(released(2_000_000, was: ["ParamEyeLOpen"]) == 0.25, "release starts at the fixed value")
  let half = released(2_100_000, was: [])
  check(half > 0.4 && half < 0.65 && near(released(2_200_000, was: []), 0.8), "a released fixed value glides back to its rule")
}

// Direct eye angles override neutral blend shapes in both previews.
do {
  var input = frame(1, face())
  input.values["ParamEyeBallX"] = 0.65
  input.values["ParamEyeBallY"] = -0.45
  input.measuredGaze = true
  let table = input.values.keys.sorted()
  let wire = WireInput(input, session: session, model: "eye", revision: UUID(), table: table)
  let remote = try JSONDecoder().decode(WireInput.self, from: JSONEncoder().encode(wire))
    .frame(table: table, validate: ExpressionChannel.validate)!
  for sample in [input, remote] {
    var engine = ExpressionEngine()
    var settings = ExpressionSettings()
    settings.saccade = 0
    _ = engine.evaluate(sample, settings)
    check(near(engine.output.values["ParamEyeBallX"]!, 0.65), "direct horizontal gaze")
    check(near(engine.output.values["ParamEyeBallY"]!, -0.45), "direct vertical gaze")
  }
}

// MARK: §3 gaze, expressions, presets, One Euro

do {
  check(synthesized(["arkit.eyeLookOutLeft": 1, "arkit.eyeLookInRight": 1], "face.gazeX") == 1, "both eyes agree")
  let one: [String: Float] = ["arkit.eyeBlinkLeft": 1, "arkit.eyeLookInRight": 0.6]
  check(synthesized(one, "face.gazeX") == 0.6 && synthesized(one, "face.winkLeft") == 1, "the closed side loses its weight")
  check(near(synthesized(["arkit.eyeLookOutLeft": 1, "arkit.eyeLookInRight": 0.6], "face.gazeX"), 0.8),
        "gaze is the weighted mean of the open eyes")
  var run = Run()
  _ = settle(&run, face(["arkit.eyeLookOutLeft": 1, "arkit.eyeLookInRight": 1]))
  var out = settle(&run, face(one))
  check(near(out.values["face.gazeX", default: .nan], 0.6, 0.01), "gaze follows the open eye")
  out = settle(&run, face(["arkit.eyeBlinkLeft": 1, "arkit.eyeBlinkRight": 1]))
  check(abs(out.values["face.gazeX", default: .nan] - 0.6) < 0.02 && out.values["ParamEyeBallX"] == out.values["face.gazeX"],
        "both eyes closed: the gaze seen just before is kept")

  check(synthesized(["arkit.eyeBlinkLeft": 1, "arkit.eyeBlinkRight": 1, "arkit.eyeSquintLeft": 0.8, "arkit.eyeSquintRight": 0.8], "face.smile") == 0,
        "a blink alone never smiles")
  check(synthesized(["arkit.cheekSquintLeft": 1, "arkit.cheekSquintRight": 1], "face.smile") == 0, "a cheek raise alone never smiles")
  let grin: [String: Float] = ["arkit.mouthSmileLeft": 0.6, "arkit.mouthSmileRight": 0.6, "arkit.cheekSquintLeft": 0.4,
                               "arkit.cheekSquintRight": 0.4, "arkit.eyeSquintLeft": 0.5, "arkit.eyeSquintRight": 0.5]
  check(near(synthesized(grin, "face.smile"), 0.53), "smile is the weighted sum of corners, cheek and squint")
  check(near(synthesized(["arkit.mouthFrownLeft": 0.7, "arkit.mouthFrownRight": 0.7], "face.mouthForm"), -0.7), "frown")
  check(synthesized(["arkit.browInnerUp": 0.9, "arkit.eyeWideLeft": 1, "arkit.eyeWideRight": 1, "arkit.jawOpen": 0.7], "face.surprise") > 0.8,
        "surprise")
  check(synthesized(["arkit.jawOpen": 0.9], "face.surprise") == 0, "speech alone is not surprise")
  let puzzled: [String: Float] = ["arkit.browDownLeft": 0.9, "arkit.mouthFunnel": 0.8]
  check(synthesized(puzzled, "face.confusion") > 0.4
        && synthesized(["arkit.browDownLeft": 0.9, "arkit.browDownRight": 0.9], "face.confusion") == 0,
        "confusion needs asymmetric brows")
  check(synthesized(["arkit.jawOpen": 0.5, "arkit.mouthClose": 1], "face.mouthOpen") == 0
        && synthesized(["arkit.jawOpen": 0.5], "face.jawOpen") == 0.5, "lip closure removes the opening")
  check(near(synthesized(["arkit.eyeSquintLeft": 1], "face.eyeLOpen"), 0.65)
        && near(synthesized(["arkit.eyeSquintLeft": 1], "face.eyeLSmile"), 0.6), "a squint narrows the eye into a smiling eye")
  check(synthesized(["arkit.browInnerUp": 0.5, "arkit.browDownLeft": 0.2, "arkit.browOuterUpLeft": 0.7], "face.browLOuter") == 0.5,
        "inner and outer brow are separate")

  let smiling: [String: Float] = ["arkit.mouthSmileLeft": 0.4, "arkit.mouthSmileRight": 0.4]
  func form(_ preset: ExpressionPreset) -> Float { synthesized(smiling, "ParamMouthForm", gain: preset.gain) }
  check(form(.natural) == 0.8 && form(.anime) == 1 && near(form(.meeting), 0.64) && near(form(.stream), 0.944),
        "preset gain scales the expression")
  check(synthesized(smiling, "face.winkLeft") == 0, "preset leaves gesture triggers alone")

  var euro = OneEuro(minCutoff: 2, beta: 0.03)
  var level = euro.filter(0, dt: 1.0 / 30)
  for _ in 0..<60 { level = euro.filter(1, dt: 1.0 / 30) }
  check(near(level, 1, 0.001), "One Euro reaches a held value")
  var quiet = OneEuro(minCutoff: 2, beta: 0.03)
  var previous = quiet.filter(0, dt: 1.0 / 30)
  var swing: Float = 0
  for i in 0..<120 {
    let y = quiet.filter(i % 2 == 0 ? 0.1 : -0.1, dt: 1.0 / 30)
    swing = max(swing, abs(y - previous))
    previous = y
  }
  check(swing < 0.2, "One Euro reduces jitter at rest")
  func lag(_ beta: Float) -> Float {
    var f = OneEuro(minCutoff: 2, beta: beta)
    var y: Float = 0
    for i in 1...60 { y = f.filter(2 * Float(i) / 30, dt: 1.0 / 30) }
    return 4 - y
  }
  check(lag(0.03) < lag(0), "the adaptive cutoff reduces lag on a ramp")
  func rampEnd(_ hz: Int) -> Float {
    var f = OneEuro(minCutoff: 2, beta: 0.03)
    var y: Float = 0
    for i in 1...(2 * hz) { y = f.filter(2 * Float(i) / Float(hz), dt: 1 / Float(hz)) }
    return y
  }
  check(near(rampEnd(30), rampEnd(120), 0.01), "coefficients follow the measured time step")
  euro.reset(to: 4)
  check(euro.slope == 0 && euro.value == 4, "reset clears the derivative history")
}

// MARK: §3 added motions

for roll: Float in [-20, 20] {
  var run = Run()
  run.settings.intensity = 0
  let values = run.step(face(["ParamAngleZ": roll])).values
  check(near(values["ParamAngleZ", default: .nan], roll)
    && near(values["ParamBodyAngleZ", default: .nan], roll * 0.25),
    "body follows the sign of head roll")
}

do {
  var run = Run()
  run.settings.intensity = 0
  var out = run.step(face(["ParamAngleX": 30]))
  check(out.values["ParamBreath"] == 0.5 && out.values["ParamEyeBallX"] == 0, "intensity 0: no added motion")
  check(near(out.values["ParamBodyAngleX", default: .nan], 30 * 0.28) && near(out.values["ParamAngleX", default: .nan], 30), "intensity 0: body follows at once")
  run.settings.intensity = 1
  for _ in 0..<45 { out = run.step(face(["ParamAngleX": 30])) }
  out = run.step(face(["ParamAngleX": -30]))
  check(out.values["ParamBodyAngleX", default: .nan] > out.values["ParamAngleX", default: .nan] * 0.28 + 0.5, "the body trails the head")
  for _ in 0..<45 { out = run.step(face(["ParamAngleX": -30])) }
  check(near(out.values["ParamBodyAngleX", default: .nan], -30 * 0.28, 0.05), "and catches up")

  var wander = Run()
  var high: Float = 0
  for _ in 0..<240 { high = max(high, abs(wander.step(face()).values["ParamEyeBallX", default: .nan])) }
  check(high > 0.003 && high < 0.009, "micro saccades are small while tracking")
  for _ in 0..<240 { high = max(high, abs(wander.step(face(), face: false).values["ParamEyeBallX", default: .nan])) }
  check(high > 0.012 && high < 0.026, "and grow once the face is gone")

  var breathing = Run()
  var low: Float = 1
  high = 0
  for _ in 0..<120 {
    let b = breathing.step(face()).values["ParamBreath", default: .nan]
    low = min(low, b)
    high = max(high, b)
  }
  check(near(high - low, 0.7, 0.01), "breathing depth and period")
  breathing.settings.preset = .eco
  low = 1
  high = 0
  for _ in 0..<120 {
    let b = breathing.step(face()).values["ParamBreath", default: .nan]
    low = min(low, b)
    high = max(high, b)
  }
  check(near(high - low, 0.7 * 0.25, 0.01), "power saving calms the added motions")

  var talk = Run()
  _ = settle(&talk, audio, 60, face: false)
  var silent = audio
  silent["audio.speech"] = 0
  silent["audio.open"] = 0
  out = talk.step(silent, face: false)
  check(abs(out.values["ParamAngleY", default: .nan]) < 0.01 && (out.values["idle.nod"] ?? 0) > 0.9, "a speech boundary is detected")
  out = talk.step(silent, face: false)
  check(abs(out.values["ParamAngleY", default: .nan]) > 0.1, "a small nod ends an utterance")
  var watched = Run()
  _ = settle(&watched, face().merging(audio) { _, b in b }, 15)
  out = watched.step(face().merging(silent) { _, b in b })
  check(out.values["ParamAngleY"] == 0, "no nod while the face drives the head")
}

// MARK: §5 lip sync

do {
  var run = Run()
  let jaw = face(["arkit.jawOpen": 0.4]).merging(audio) { _, b in b }
  var out = settle(&run, jaw)
  check(near(out.values["face.mouthOpen", default: .nan], 0.55), "0.75 face + 0.25 audio")
  out = settle(&run, face(["arkit.jawOpen": 0.4]))
  check(near(out.values["face.mouthOpen", default: .nan], 0.4) && out.reasons.contains("音声入力なし"), "no microphone: face only")
  var quiet = jaw
  quiet["audio.speech"] = 0
  out = settle(&run, quiet)
  check(near(out.values["face.mouthOpen", default: .nan], 0.4), "silence gives the audio no weight")
  out = settle(&run, jaw, confidence: ["audio.open": 0.5])
  check(near(out.values["face.mouthOpen", default: .nan], 0.4857, 0.0005), "confidence scales the audio")
  out = settle(&run, jaw, confidence: ["audio.open": 0])
  check(near(out.values["face.mouthOpen", default: .nan], 0.4) && out.reasons.contains("音声特徴が更新されていません"), "stale audio is dropped")
  run.settings.lipSync = 0
  out = settle(&run, jaw)
  check(near(out.values["face.mouthOpen", default: .nan], 0.4), "lip sync weight 0")
  run.settings.lipSync = 0.25
  let closed = face(["arkit.jawOpen": 0.4, "arkit.mouthClose": 1]).merging(audio) { _, b in b }
  out = settle(&run, closed)
  check(near(out.values["face.mouthOpen", default: .nan], 0), "a clear lip closure suppresses the audio opening")
  let smiling = face(["arkit.mouthSmileLeft": 0.6, "arkit.mouthSmileRight": 0.6])
  let silentSmile = settle(&run, smiling).values["ParamMouthForm", default: .nan]
  let talkingSmile = settle(&run, smiling.merging(audio) { _, b in b }).values["ParamMouthForm", default: .nan]
  check(near(silentSmile, 1) && silentSmile == talkingSmile, "corners keep the silent smile")
  out = settle(&run, audio, 20, face: false)
  check(near(out.values["face.mouthOpen", default: .nan], 1), "no face: audio alone opens the mouth")
  check(out.values["ParamMouthForm"] == 0 && out.values["ParamEyeLOpen"] == 1 && out.values["ParamBrowLY"] == 0,
        "no face: corners, eyes and brows are not guessed")
  check(out.tracked == ["face.mouthOpen", "ParamMouthOpenY"], "audio-only tracking covers the mouth")
  var consonant = audio
  consonant["audio.closure"] = 0.8
  out = settle(&run, consonant, face: false)
  check(near(out.values["face.mouthOpen", default: .nan], 0.2), "no face: an audio closure closes the mouth")
  out = settle(&run, face(["arkit.jawOpen": 0.3, "arkit.mouthSmileLeft": 0.5]))
  check(out.tracked.contains("ParamEyeLOpen") && out.tracked.contains("face.smile") && out.tracked.contains("ParamMouthOpenY"),
        "tracked channels name what fresh input moves")
}

// MARK: §5 loss and recovery

do {
  var run = Run()
  let shut = face(["arkit.eyeBlinkLeft": 1, "arkit.eyeBlinkRight": 1, "ParamAngleX": 10])
  var out = settle(&run, shut)
  check(near(out.values["ParamEyeLOpen", default: .nan], 0) && near(out.values["ParamAngleX", default: .nan], 10), "tracked with closed eyes")
  var jump: Float = 0
  func advance(_ count: Int) {
    for _ in 0..<count {
      let before = out.values["ParamEyeLOpen", default: .nan]
      out = run.step([:], face: false)
      jump = max(jump, abs(out.values["ParamEyeLOpen", default: .nan] - before))
    }
  }
  advance(4)
  check(out.faceWeight == 1 && out.values["ParamEyeLOpen"] == 0 && out.validity["ParamEyeLOpen"] == .interrupted,
        "held for 150 ms")
  advance(5)
  check(out.faceWeight < 0.7 && out.faceWeight > 0.3, "decaying by 300 ms")
  advance(7)
  check(out.faceWeight == 0 && out.values["ParamEyeLOpen"] == 1 && out.validity["ParamEyeLOpen"] == .expired,
        "neutral by 500 ms")
  check(jump < 0.3 && out.reasons.contains("顔の追跡が途切れています"), "loss never jumps and names its reason")
  advance(45)
  check(out.values["ParamMouthOpenY"] == 0 && out.values["ParamAngleX"] == 0, "only idle motion after 2 s")
  jump = 0
  for _ in 0..<8 {
    let before = out.values["ParamEyeLOpen", default: .nan]
    out = run.step(shut)
    jump = max(jump, abs(out.values["ParamEyeLOpen", default: .nan] - before))
  }
  check(near(out.values["ParamEyeLOpen", default: .nan], 0) && out.faceWeight == 1 && jump < 0.45 && near(out.values["ParamAngleX", default: .nan], 10),
        "re-detection returns over 200 ms without a jump")
  out = run.step([:], face: false)
  check(out.faceWeight == 1, "a single lost frame is held")

  var gap = Run()
  _ = settle(&gap, face())
  out = gap.step(face(), dt: 0.4)
  check(out.faceWeight == 0, "frames skipped beyond the hold count as a loss")
  for _ in 0..<7 { out = gap.step(face()) }
  check(out.faceWeight == 1, "and return over 200 ms")

  var handover = Run()
  var wink = ExpressionGesture()
  wink.action = "winkL"
  handover.settings.gestures = [wink]
  _ = settle(&handover, face(["arkit.eyeBlinkLeft": 1]), 12)
  check(amount(handover.engine.output, "winkL") == 1, "the wink runs before the input source changes")
  out = handover.step([:], face: false, epoch: 7)
  check(amount(out, "winkL") == 0 && out.faceWeight == 1, "a new source starts without the old effects")
  out = handover.step([:], face: false, epoch: 7)
  check(out.faceWeight < 1, "and without holding the old source's face")
}

// A new source never brings back a pose that loss or silence has already faded.
do {
  let turned = face(["ParamAngleX": 20])
  let ahead = face()
  func angle(_ out: ExpressionEngine.Output) -> Float { out.values["ParamAngleX", default: .nan] }

  var tracked = Run()
  _ = settle(&tracked, turned)

  for found in [false, true] {
    let name = found ? "with a fresh face" : "without a face"

    var faded = tracked
    let neutral = settle(&faded, [:], 75, face: false)
    check(near(angle(neutral), 0), "a long loss rests at neutral")
    var out = faded.step(found ? ahead : [:], face: found, epoch: 1)
    check(near(angle(out), 0) && out.faceWeight == 0, "a retry after a long loss stays neutral " + name)

    var silent = tracked
    out = silent.step(found ? ahead : [:], face: found, dt: 2.5, epoch: 1)
    check(near(angle(out), 0) && out.faceWeight == 0, "a gap without ticks does not revive the pose " + name)

    var partial = tracked
    let before = settle(&partial, [:], 9, face: false)
    out = partial.step(found ? ahead : [:], face: found, epoch: 1)
    check(angle(before) > 0 && angle(before) < 20 && angle(out) <= angle(before) + 0.001,
          "a partial fade does not climb back " + name)

    var unticked = tracked
    _ = settle(&unticked, [:], 6, face: false)
    out = unticked.step(found ? ahead : [:], face: found, dt: 2.5, epoch: 1)
    check(near(angle(out), 0), "loss and a later gap add up " + name)
  }

  var stalled = tracked
  var out = stalled.step(ahead, dt: 2.5)
  check(near(angle(out), 0), "a stalled source returns from neutral, not from the old pose")

  var quick = tracked
  out = quick.step([:], face: false, epoch: 1)
  check(near(angle(out), 20) && out.faceWeight == 1, "a quick handover still holds the pose")
}

// MARK: §4 gestures

do {
  var run = Run()
  var wink = ExpressionGesture()
  wink.action = "winkL"
  run.settings.gestures = [wink]
  let left = face(["arkit.eyeBlinkLeft": 1])
  var out = run.step(left)
  for _ in 0..<4 { out = run.step(left) }
  check(amount(out, "winkL") == 0, "a wink shorter than the hold does not fire")
  for _ in 0..<2 { out = run.step(left) }
  check(amount(out, "winkL") > 0.2, "a held wink fires")
  for _ in 0..<6 { out = run.step(left) }
  check(amount(out, "winkL") == 1, "fade reaches 1")
  for _ in 0..<4 { out = run.step(face()) }
  check(amount(out, "winkL") == 0, "released below the release threshold")
  for _ in 0..<3 { out = run.step(left) }
  check(amount(out, "winkL") == 0, "no re-trigger during the cooldown")
  for _ in 0..<20 { out = run.step(left) }
  check(amount(out, "winkL") > 0.5, "re-triggers after the cooldown")
  for _ in 0..<40 { out = run.step(face(["arkit.eyeBlinkLeft": 1, "arkit.eyeBlinkRight": 1])) }
  check(amount(out, "winkL") == 0, "a both-eye blink never fires")

  var lost = Run()
  lost.settings.gestures = [wink]
  _ = settle(&lost, left, 3)
  out = settle(&lost, left, 40, face: false)
  check(amount(out, "winkL") == 0, "nothing starts while tracking is lost")

  var duo = Run()
  var first = ExpressionGesture()
  first.input = "audio.level"
  first.action = "a"
  first.group = "voice"
  var second = ExpressionGesture()
  second.input = "audio.speech"
  second.action = "b"
  second.group = "voice"
  duo.settings.gestures = [first, second]
  let speaking = face().merging(audio) { _, b in b }
  duo.settings.actions = ["audio.level": "direct"]
  _ = settle(&duo, speaking, 3)
  out = settle(&duo, audio, 20, face: false)
  check(amount(out, "a") == 0 && amount(out, "b") == 0 && amount(out, "direct") > 0.5,
        "loss cancels a pending voice gesture but leaves direct audio actions available")
  out = settle(&duo, speaking, 8)
  check(amount(out, "a") == 0 && amount(out, "b") == 0, "voice hold starts only after recovery")
  out = settle(&duo, speaking, 12)
  check(amount(out, "a") > 0.5 && amount(out, "b") == 0, "only one gesture of a group runs")
  var quiet = speaking
  quiet["audio.level"] = 0
  quiet["audio.open"] = 0
  out = settle(&duo, quiet, 12)
  check(amount(out, "a") == 0 && amount(out, "b") > 0.5, "the next gesture of the group takes over")

  var bound = Run()
  bound.settings.actions = ["face.smile": "glad"]
  out = settle(&bound, face(["arkit.mouthSmileLeft": 0.8, "arkit.mouthSmileRight": 0.8, "arkit.cheekSquintLeft": 0.6, "arkit.cheekSquintRight": 0.6]))
  check(amount(out, "glad") > 0.55, "a bound expression fades its action in")
  check(ExpressionSettings().actions.isEmpty && ExpressionSettings().gestures.isEmpty, "nothing is bound by default")
}

// MARK: voice source, pitch, explicit actions

do {
  check(ExpressionChannel.validate("audio.pitch", 185) == 185, "pitch is in Hz")
  var run = Run()
  var unlikely = audio
  unlikely["audio.speech"] = 0.1
  check(near(settle(&run, unlikely, face: false).values["face.mouthOpen", default: .nan], 0.1),
        "without a face an unlikely voice barely opens the mouth")

  var voice = ExpressionGesture()
  voice.input = "audio.level"
  voice.action = "loud"
  run = Run()
  run.settings.gestures = [voice]
  run.settings.actions = ["manual.always": "pose"]
  let talking = face(["arkit.jawOpen": 0.4, "ParamAngleX": 10]).merging(audio) { _, b in b }
  var out = settle(&run, talking)
  check(amount(out, "loud") == 1 && amount(out, "pose") == 1, "voice gesture and manual action run")
  var changed = frame(run.t + 1.0 / 30, talking)
  changed.audioEpoch = 1
  run.engine.evaluate(changed, run.settings)
  out = run.engine.output
  check(amount(out, "loud") == 0 && out.faceWeight == 1 && near(out.values["ParamAngleX", default: .nan], 10),
        "a new microphone drops audio state and keeps the face")

  var order = FrameOrder()
  check(order.accept(frame(1, [:], epoch: 2)) && !order.accept(frame(2, [:], epoch: 1)), "an older epoch is stale")
}

// MARK: old data, determinism, persistence

do {
  var run = Run()
  _ = settle(&run, face())
  let before = run.engine.output.values
  check(!run.engine.evaluate(frame(0.5, face()), run.settings), "an old frame is dropped")
  check(!run.engine.evaluate(frame(1.0, face(), sequence: 1000), run.settings), "a repeated frame is dropped")
  check(run.engine.output.values == before, "a dropped frame changes nothing")
  check(run.engine.evaluate(frame(1.0, face(), sequence: 1001), run.settings), "a newer sequence at the same time is accepted")

  var wink = ExpressionGesture()
  wink.action = "winkL"
  func script(_ run: inout Run) -> [[String: Float]] {
    run.settings.gestures = [wink]
    var out = [[String: Float]]()
    for i in 0..<600 {
      let t = Float(i) / 30
      var v = face([
        "arkit.jawOpen": unit(0.3 + 0.3 * sin(t * 3.1)), "arkit.mouthSmileLeft": unit(0.4 + 0.4 * sin(t * 0.9)),
        "arkit.mouthSmileRight": unit(0.4 + 0.4 * sin(t * 0.9 + 0.2)), "arkit.eyeBlinkLeft": sin(t * 2.3) > 0.9 ? 1 : 0,
        "arkit.eyeBlinkRight": sin(t * 2.3) > 0.9 ? 1 : 0, "arkit.eyeLookOutLeft": unit(0.5 + 0.5 * sin(t * 1.7)),
        "ParamAngleX": 20 * sin(t * 1.3), "ParamAngleY": 12 * sin(t * 1.7 + 1), "ParamAngleZ": 9 * sin(t * 2.1 + 2),
        "head.x": 0.1 * sin(t * 0.7),
      ])
      if i % 7 != 0 {
        v["audio.open"] = unit(0.5 + 0.5 * sin(t * 5))
        v["audio.speech"] = i % 90 < 60 ? 1 : 0
        v["audio.closure"] = sin(t * 7) > 0.8 ? 1 : 0
      }
      let lost = (200..<230).contains(i)
      run.engine.evaluate(frame(Double(i + 1) / 30, lost ? [:] : v, face: !lost, epoch: i < 400 ? 0 : 1), run.settings)
      out.append(run.engine.output.values)
    }
    return out
  }
  var a = Run(), b = Run()
  check(script(&a) == script(&b), "the same frames give the same output")

  let zero = "00000000-0000-0000-0000-000000000000"
  let v1 = try JSONDecoder().decode(Profile.self, from: Data("{\"model\":\"m\",\"face\":{},\"params\":{},\"revision\":\"\(zero)\"}".utf8))
  check(v1.v2 == nil && Profile().v2?.preset == .natural, "a profile saved by v0.1 has no v2 settings")
  var tuning = Adjustment()
  tuning.gain = 1.5
  tuning.both = true
  var saved = v1
  saved.set("ParamEyeLOpen", tuning, faceInput: true)
  saved.v2 = ExpressionSettings(preset: .anime)
  saved.v2?.lipSync = 0.4
  saved.v2?.rules = ["m": [rule("face.smile", "ParamCheek", curve: 1.5)]]
  saved.v2?.gestures = [wink]
  saved.v2?.rounding = ["m": true]
  saved.v2?.neutral = ["ParamAngleX": 2]
  let data = try JSONEncoder().encode(saved)
  check(try JSONDecoder().decode(Profile.self, from: data) == saved, "profile round trip")
  let partial = try JSONDecoder().decode(Profile.self, from: Data(
    "{\"model\":\"m\",\"face\":{},\"params\":{},\"revision\":\"\(zero)\",\"v2\":{\"preset\":\"アニメ\",\"lipSync\":0.5}}".utf8))
  check(partial.v2?.preset == .anime && partial.v2?.lipSync == 0.5 && partial.v2?.breath == 0.7 && partial.v2?.gestures == [],
        "settings saved with fewer fields decode with defaults")
  let future = try JSONDecoder().decode(Profile.self, from: Data(
    "{\"model\":\"m\",\"face\":{},\"params\":{},\"revision\":\"\(zero)\",\"v2\":{\"preset\":\"未来\",\"unknownKey\":1}}".utf8))
  check(future.v2?.preset == .natural, "an unknown preset falls back")
}

// MARK: the bundled model: v0.1 equivalence, physics, performance

/// A v0.1 recording: fourteen channels at 30 fps with two gaps where the face disappears.
func recording(_ count: Int) -> [[String: Float]] {
  (0..<count).map { i in
    if (200..<235).contains(i) || (600..<650).contains(i) { return [:] }
    let t = Float(i) / 30
    func wave(_ f: Float, _ p: Float) -> Float { sin(t * f + p) }
    return [
      "ParamAngleX": 20 * wave(1.3, 0), "ParamAngleY": 12 * wave(1.7, 1), "ParamAngleZ": 9 * wave(2.1, 2),
      "ParamEyeLOpen": unit(0.5 + 0.5 * wave(5.1, 0)), "ParamEyeROpen": unit(0.5 + 0.5 * wave(4.3, 1)),
      "ParamEyeBallX": wave(0.9, 0), "ParamEyeBallY": wave(1.1, 1),
      "ParamMouthOpenY": unit(0.3 + 0.3 * wave(3.7, 0)), "ParamMouthForm": 1.2 * wave(0.7, 2),
      "ParamBrowLY": wave(1.9, 0), "ParamBrowRY": wave(1.5, 1),
    ]
  }
}

let model = try ModelFile(URL(fileURLWithPath: "ArchChan/arch chan model0.model3.json"))
let ids = try Avatar(model).ids
extension InputFrame {
  /// The same frame carrying `values`, with a face unless they are empty.
  func with(_ values: [String: Float]) -> InputFrame {
    var copy = self
    copy.values = values
    copy.faceTime = values.isEmpty ? nil : captureTime
    return copy
  }
}
/// Frame i of a 30 fps recording, and the same instant the way the engine sees it.
func tick(_ i: Int) -> (InputFrame, Double) {
  let input = frame(Double(i) / 30, [:], sequence: UInt64(i))
  return (input, Double(input.captureTime) / 1e6)
}
func played(_ engine: PoseEngine, _ profile: Profile, _ frames: [[String: Float]]) -> [[Float]] {
  frames.enumerated().map { i, raw in
    var input = tick(i).0
    input.values = raw
    input.faceTime = raw.isEmpty ? nil : input.captureTime
    return engine.values(input, profile)
  }
}
do {
  var tuned = Profile()
  tuned.model = model.id
  var eyes = Adjustment(gain: 1.3, offset: 0, response: 0.7, lo: 0.1, hi: 0.8, dead: 0)
  eyes.both = true
  tuned.set("ParamEyeLOpen", eyes, faceInput: true)
  tuned.set("ParamMouthOpenY", Adjustment(gain: 0.8, offset: 0.05, response: 0.4, lo: 0, hi: 1, dead: 0), faceInput: true)
  var turn = Adjustment()
  turn.dead = 0.1
  turn.invert = true
  turn.response = 0.3
  tuned.set("ParamAngleX", turn, faceInput: true)
  var side = Adjustment()
  side.source = "ParamEyeBallX"
  side.gain = 2
  side.response = 0.2
  side.lo = -1
  side.hi = 1
  tuned.set("ParamHairSide", side, faceInput: false)
  tuned.set("Hair1", Adjustment(fixed: true, value: 3), faceInput: false)
  tuned.set("ParamMouthForm", Adjustment(gain: 0.5, offset: 0.1, response: 0.9, lo: -0.5, hi: 0.5, dead: 0), faceInput: false)
  var breath = Adjustment()
  breath.source = "ParamBreath"
  breath.gain = 0.3
  breath.lo = -1
  breath.hi = 1
  tuned.set("ParamHairFront", breath, faceInput: false)
  tuned.v2 = nil
  var legacyPreset = tuned
  legacyPreset.v2 = ExpressionSettings(preset: .legacy)
  var plain = Profile()
  plain.model = model.id
  plain.v2 = nil
  let frames = recording(900)
  // Equivalence with the v0.1.0 sources is compared against the tag separately.
  let expected = played(try PoseEngine(model), tuned, frames)
  check(played(try PoseEngine(model), legacyPreset, frames) == expected, "nil v2 and the legacy preset agree")
  check(played(try PoseEngine(model), tuned, frames) == expected, "legacy replay is deterministic")
  check(frames.contains(where: { $0.isEmpty }), "the recording includes a lost face")
  // The v0.1 entry point still accepts a plain dictionary.
  let streamed = try PoseEngine(model)
  check(streamed.values(face(), plain).allSatisfy(\.isFinite), "raw entry point")
  // A nod can lower the jaw while the lips remain together.
  let nod = try PoseEngine(model)
  for i in 0..<30 {
    let angle = Float(sin(Double(i) * 0.2))
    let jaw = 0.08 + 0.07 * abs(angle)
    let closed = face(["arkit.jawOpen": jaw, "arkit.mouthClose": jaw - 0.02, "ParamAngleY": 20 * angle])
    let recorded = nod.values(tick(i).0.with(closed), plain)
    check(near(recorded[ids["ParamMouthOpenY"]!], 0), "legacy nod keeps lips together")
    let pose = ExpressionEngine.synthesize(closed, [:], gain: 1, rounding: false)
    check(pose["face.mouthOpen"] == 0 && pose["face.jawOpen"] == jaw, "nod preserves jaw, not false opening")
  }
  for angle: Float in [-20, 0, 20] {
    let pose = ExpressionEngine.synthesize(["arkit.jawOpen": 0.45, "arkit.mouthClose": 0.05,
      "ParamAngleY": angle], [:], gain: 1, rounding: false)
    check(near(pose["face.mouthOpen"]!, 0.4), "speaking while nodding")
  }
  check(LipSync.lipOpening(jaw: 0.03, close: 0) == 0, "resting noise")
  check(LipSync.lipOpening(jaw: 0.07, close: 0) > 0, "small deliberate opening")
  // Simulate jaw drift that increases with downward pitch, with no lip-close cue.
  let down = try PoseEngine(model)
  let mouthID = ids["ParamMouthOpenY"]!
  for i in 0...60 {
    let fraction = Float(30 - abs(30 - i)) / 30
    let pitch = -24 * fraction
    let jaw = 0.02 + 0.16 * fraction * fraction
    let sample = face(["ParamAngleY": pitch, "arkit.jawOpen": jaw, "arkit.mouthClose": 0])
    let pose = ExpressionEngine.synthesize(sample, [:], gain: 1, rounding: false)
    check(near(pose["face.mouthOpen"]!, 0), "downward drift suppressed")
    check(near(down.values(tick(i).0.with(sample), plain)[mouthID], 0), "legacy downward drift suppressed")
  }
  for pitch: Float in [-30, -20, -10, 0, 20] {
    let spoken = face(["ParamAngleY": pitch, "arkit.jawOpen": 0.14, "audio.speech": 1])
    let pose = ExpressionEngine.synthesize(spoken, [:], gain: 1, rounding: false)
    check(near(pose["face.mouthOpen"]!, 0.14), "small spoken opening survives pitch")
  }
  check(near(LipSync.lipOpening(jaw: 0.14, close: 0, input: ["ParamAngleY": 0]), 0.14), "front sensitivity unchanged")
  for opening: Float in [0, 0.02, 0.08, 0.15, 0.4] {
    var input = tick(0).0.with(face(["arkit.jawOpen": opening, "ParamAngleY": -20]))
    input.personalJaw = true
    let legacy = try PoseEngine(model)
    check(near(legacy.values(input, plain)[mouthID], opening * 1.5), "legacy honors personal jaw at \(opening)")
    var engine = ExpressionEngine()
    _ = engine.evaluate(input, ExpressionSettings())
    check(near(engine.output.values["face.mouthOpen"]!, opening), "personal jaw remains proportional")
  }
  let dropout = try PoseEngine(model)
  let angleID = ids["ParamAngleY"]!
  let tilted = face(["ParamAngleY": 15])
  let prior = dropout.values(tick(0).0.with(tilted), plain)[angleID]
  check(prior > 0 && dropout.values(tick(1).0.with([:]), plain)[angleID] == prior, "bridge one missing face frame")
  check(dropout.values(tick(6).0.with([:]), plain)[angleID] < prior, "sustained loss releases the pose")
  let restarted = try PoseEngine(model)
  _ = restarted.values(tick(0).0.with(tilted), plain)
  var nextEpoch = tick(1).0.with([:])
  nextEpoch.epoch += 1
  check(restarted.values(nextEpoch, plain)[angleID] < prior, "never hold across camera epochs")
  // A lost face does not take the voice with it.
  let unseen = try PoseEngine(model)
  var voiced = tick(0).0.with(audio)
  voiced.faceTime = nil
  check(unseen.values(voiced, plain)[ids["ParamMouthOpenY", default: 0]] > 0.5, "legacy keeps audio without a face")
  // With a microphone on, only the opening is assisted; every other value stays as without it.
  let assisted = try PoseEngine(model)
  let premixed = try PoseEngine(model)
  for (i, raw) in recording(120).enumerated() where !raw.isEmpty {
    var mixed = raw
    mixed["ParamMouthOpenY"] = 0.75 * raw["ParamMouthOpenY", default: .nan] + 0.25
    let heard = raw.merging(audio) { _, b in b }
    check(assisted.values(tick(i).0.with(heard), plain) == premixed.values(tick(i).0.with(mixed), plain),
          "assisted opening \(i)")
  }
}

func scene(_ i: Int) -> [String: Float] {
  let t = Float(i) / 30
  return face([
    "arkit.jawOpen": unit(0.3 + 0.3 * sin(t * 3.1)), "arkit.mouthSmileLeft": unit(0.4 + 0.4 * sin(t * 0.9)),
    "arkit.mouthSmileRight": unit(0.4 + 0.4 * sin(t * 0.9 + 0.2)), "arkit.eyeBlinkLeft": sin(t * 2.3) > 0.9 ? 1 : 0,
    "arkit.eyeBlinkRight": sin(t * 2.3) > 0.9 ? 1 : 0, "arkit.eyeLookOutLeft": unit(0.5 + 0.5 * sin(t * 1.7)),
    "arkit.browInnerUp": unit(0.5 + 0.5 * sin(t * 1.1)), "arkit.browDownLeft": sin(t * 0.6) > 0.5 ? 0.7 : 0,
    "arkit.cheekSquintLeft": unit(0.5 + 0.5 * sin(t * 0.9)), "arkit.cheekSquintRight": unit(0.5 + 0.5 * sin(t * 0.9)),
    "arkit.mouthPucker": unit(0.5 + 0.5 * sin(t * 2.9)), "arkit.mouthClose": sin(t * 4.1) > 0.7 ? 1 : 0,
    "arkit.tongueOut": sin(t * 0.8) > 0.95 ? 1 : 0,
    "ParamAngleX": 20 * sin(t * 1.3), "ParamAngleY": 12 * sin(t * 1.7 + 1), "ParamAngleZ": 9 * sin(t * 2.1 + 2),
    "head.x": 0.1 * sin(t * 0.7), "head.y": 0.05 * sin(t * 0.5),
  ])
}
do {
  let live = try PoseEngine(model)
  let low = Array(UnsafeBufferPointer(start: csmGetParameterMinimumValues(live.avatar.model), count: live.avatar.count))
  let high = Array(UnsafeBufferPointer(start: csmGetParameterMaximumValues(live.avatar.model), count: live.avatar.count))
  var profile = Profile()
  profile.model = model.id
  var durations = [Double]()
  var speechless = 0
  for i in 0..<900 {
    var v = scene(i)
    if i % 9 != 0 {
      v["audio.open"] = unit(0.5 + 0.5 * sin(Float(i) * 0.17))
      v["audio.speech"] = i % 90 < 60 ? 1 : 0
    }
    if (300..<340).contains(i) { v = v.filter { $0.key.hasPrefix("audio.") } }
    let start = now()
    let pose = live.values(tick(i).0.with(v), profile)
    durations.append(now() - start)
    if i % 9 == 0 && live.status.reasons.contains("音声入力なし") { speechless += 1 }
    check(pose.indices.allSatisfy { pose[$0].isFinite && pose[$0] >= low[$0] && pose[$0] <= high[$0] }, "pose \(i)")
  }
  check(speechless > 50, "the audio source is reported")
  check(live.tracked.contains("Hair1") && live.tracked.contains("ParamEyeLOpen") && !live.tracked.contains("ParamBreath"),
        "idle motions skip tracked and physics-driven parameters")
  let sorted = durations.sorted()
  let p50 = sorted[450] * 1000, p95 = sorted[Int(Double(sorted.count - 1) * 0.95)] * 1000
  print(String(format: "synthesis over 900 frames: p50 %.3f ms, p95 %.3f ms", p50, p95))
  check(p95 < 33.3, "p95 under one frame")

  // The chain takes X inputs only, so it swings and then rests upright: the peak shows the input.
  func settled(_ profile: Profile) throws -> (pose: [Float], swing: Float) {
    let engine = try PoseEngine(model)
    var pose = [Float]()
    var swing: Float = 0
    for i in 0..<150 {
      pose = engine.values(frame(Double(i) / 30, face(), sequence: UInt64(i)), profile)
      swing = max(swing, abs(pose[ids["Hair1", default: 0]]))
    }
    return (pose, swing)
  }
  var pinned = Profile()
  pinned.model = model.id
  pinned.set("ParamAngleZ", Adjustment(fixed: true, value: 12), faceInput: false)
  let current = try settled(pinned)
  check(current.pose[ids["ParamAngleZ", default: 0]] == 12 && current.swing > 0.1, "a fixed value reaches the physics input")
  pinned.v2 = ExpressionSettings(preset: .legacy)
  let old = try settled(pinned)
  check(old.pose[ids["ParamAngleZ", default: 0]] == 12 && old.swing < 0.01, "v0.1 keeps its own physics")
  let chain = try Dynamics(model)
  var poisoned: [String: Float] = ["ParamAngleZ": .nan]
  for _ in 0..<150 { chain.apply(&poisoned, live.avatar) }
  check(poisoned.filter { $0.key != "ParamAngleZ" }.values.allSatisfy(\.isFinite),"a non-finite sample does not poison the chain")
}

// Loss presentation does not create fresh camera samples.
do {
  let s = ExpressionSettings()
  let turned = face(["ParamAngleX": 20])
  let straight = face()
  func missing(_ t: Double) -> InputFrame {
    var f = frame(t, [:], face: false)
    f.faceMissing = true
    return f
  }
  let grin = face(["arkit.mouthSmileLeft": 0.8, "arkit.mouthSmileRight": 0.8, "arkit.jawOpen": 0.6,
                   "arkit.eyeBlinkLeft": 1, "arkit.eyeBlinkRight": 1, "arkit.browInnerUp": 0.5])
  for cup in [false, true] {
    var bridge = ExpressionEngine()
    bridge.evaluate(frame(0, grin), s)
    let smile = bridge.output.values["ParamMouthForm"]!
    let end = cup ? 180 : 100
    for i in 1...end {
      var m = missing(Double(i) / 30)
      if cup && i == 1 { m.mouthCover = 1 }
      bridge.evaluate(m, s)
    }
    check(smile > 0 && near(bridge.output.values["ParamMouthForm"]!, smile), "smile survives temporary cover")
    check(bridge.output.values["ParamEyeLOpen"]! > 0.7 && bridge.output.values["ParamMouthOpenY"]! < 0.01 && (bridge.output.values["face.jawOpen"] ?? 0) < 0.01,
      "blink and syllable finish during cover")
    for i in 1...2 {
      bridge.evaluate(frame(Double(end + i) / 30, straight), s)
      check(near(bridge.output.values["ParamMouthForm"]!, smile), "ignore neutral reacquisition frames")
    }
    for i in 3...16 { bridge.evaluate(frame(Double(end + i) / 30, grin), s) }
    check(near(bridge.output.values["ParamMouthForm"]!, smile, 0.02), "return directly to the live smile")
  }
  var e = ExpressionEngine()
  e.evaluate(frame(0, turned), s)
  for i in 1...9 { e.evaluate(missing(Double(i) / 30), s) }
  check(e.output.faceWeight == 1, "hold an explicit short obstruction")
  e.evaluate(frame(0.33, straight), s)
  check(e.output.faceWeight == 1, "no loss of face influence on brief return")
  for i in 11...25 {
    let t = Double(i) / 30
    e.evaluate(i % 2 == 0 ? frame(t, straight) : missing(t), s)
  }
  let angle = e.output.values["ParamAngleX"] ?? -1
  check(angle > 0 && angle < 18, "alternating detection progresses without jumping")
  for i in 26...230 { e.evaluate(missing(Double(i) / 30), s) }
  check(e.output.faceWeight == 0, "prolonged loss relaxes fully")
  var immediate = TrackingOptions()
  immediate.smoothReturn = false
  e.evaluate(frame(8, turned), s, tracking: immediate)
  check(e.output.faceWeight == 1, "return option off")
  immediate.holdOcclusion = false
  immediate.relax = false
  e.evaluate(missing(8.04), s, tracking: immediate)
  check(e.output.faceWeight == 0, "disable hold and gradual relaxation")
  var leaving = missing(8.4)
  leaving.visibility = 0.9
  e.evaluate(leaving, s, tracking: immediate)
  check(e.output.faceWeight == 0, "fade never rewinds a pose when hold is off")
  let wire = WireInput(missing(3), session: UUID(), model: "m", revision: UUID(), table: [])
  check(wire.frame(table: [], validate: { _, v in v })?.faceMissing == true, "explicit loss reaches preview")
}
if failures > 0 {
  print("\(failures) of \(checks) checks failed")
  exit(1)
}
print("PASS: \(checks) checks — input contract, rules, model fixtures, gaze, One Euro, motions, lip sync, loss, gestures, v0.1 replay, physics, p95")
