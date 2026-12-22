@testable import PuriCamera
import Foundation

// Fusion of the optional estimates into the v0.3 synthesis (§10.1-2). Synthetic input only.

var checks = 0, failures = 0
func check(_ ok: Bool, _ name: String) {
  checks += 1
  if !ok {
    failures += 1
    print("FAIL: " + name)
  }
}

let session = UUID()
typealias Estimates = [String: (Float, Float)]

func frame(_ i: Int, _ values: [String: Float], _ estimates: Estimates = [:], face: Bool = true) -> InputFrame {
  let t = Int64(i + 1) * 33_333
  return InputFrame(
    sessionID: session, epoch: 0, sequence: UInt64(i), captureTime: t, duration: 33_333,
    faceTime: face ? t : nil, values: values.merging(estimates.mapValues { $0.0 }) { _, b in b },
    confidence: estimates.mapValues { $0.1 })
}

func run(_ values: [String: Float], _ estimates: Estimates = [:], face: Bool = true,
         settings: ExpressionSettings = .init()) -> ExpressionEngine.Output {
  var engine = ExpressionEngine()
  for i in 0..<30 { engine.evaluate(frame(i, values, estimates, face: face), settings) }
  return engine.output
}

let face: [String: Float] = ["ParamMouthOpenY": 0.2, "arkit.jawOpen": 0.2, "arkit.mouthClose": 0]
let voice: [String: Float] = ["audio.speech": 1, "audio.open": 0.8, "audio.closure": 0]
let both = face.merging(voice) { a, _ in a }
let open = "face.mouthOpen"
let opening: Estimates = [InferenceChannel.mouthOpen: (0.2, 0.5)]

check(Inference.channels.allSatisfy { ExpressionChannel.dictionary[$0] != nil }, "every estimate is a channel")

// No estimate, or an unusable one, is exactly the v0.3 result.
for (name, values, present) in [("combined", both, true), ("face only", face, true), ("audio only", voice, false)] {
  let base = run(values, face: present)
  let unusable: [(String, Estimates)] = [
    ("zero confidence", [InferenceChannel.mouthOpen: (1, 0), InferenceChannel.smile: (1, 0)]),
    ("invalid", [InferenceChannel.mouthOpen: (.nan, 1), InferenceChannel.smile: (5, 1)]),
  ]
  for (kind, estimates) in unusable {
    let out = run(values, estimates, face: present)
    check(base.values.allSatisfy { out.values[$0.key] == $0.value } && out.tracked == base.tracked, "\(name), \(kind)")
  }
}

for (name, values, present) in [("combined", both, true), ("audio only", voice, false)] {
  let base = run(values, face: present).values[open]!
  let lower = run(values, opening, face: present).values[open]!
  check(lower < base && lower > 0, "\(name): the estimate interpolates the opening")
  let closed = run(values, [InferenceChannel.lipClose: (1, 1), InferenceChannel.mouthOpen: (0, 1)], face: present)
  check(closed.values[open]! < base, "\(name): closure lowers the opening")
  var muted = ExpressionSettings()
  muted.lipSync = 0
  check(run(values, opening, face: present, settings: muted).values[open]
    == run(values, face: present, settings: muted).values[open], "\(name): no lip sync, no estimate")
}
check(run(face, opening).values[open] == run(face).values[open], "face only is unchanged by a voice estimate")

var closing = both
closing["audio.closure"] = 1
check(abs(run(closing, [InferenceChannel.mouthOpen: (1, 1)]).values[open]! - run(closing).values[open]!) < 0.0001,
      "a measured closure prevails over an estimated opening")

var silent = both
silent["audio.speech"] = 0
let shape: Estimates = [InferenceChannel.lipRound: (1, 1), InferenceChannel.lipWidth: (-0.6, 1)]
check(run(silent, shape).values["face.lipRound"] == run(silent).values["face.lipRound"], "silence keeps the lips")
let shaped = run(both, shape).values
check((shaped["face.lipRound"] ?? 0) > 0 && (shaped["face.lipWidth"] ?? 0) < 0, "lip shape follows the voice")

let style: Estimates = [InferenceChannel.smile: (0.5, 0.8), InferenceChannel.laugh: (0.7, 0.9)]
let laughing = run(face, style)
check(laughing.values["face.smile"] == 0.7 && laughing.values["face.eyeLSmile"] == 0.7, "the stronger effect, not a sum")
check(laughing.values[InferenceChannel.laugh] == 0.7, "explicit rules can read the raw estimate")
check(laughing.values[open] == run(face).values[open], "a laugh does not open the mouth by itself")

// An expired estimate leaves nothing behind, and only a sigh takes the breath from the idle motion.
var engine = ExpressionEngine(), plain = ExpressionEngine()
var all = style.merging(opening) { a, _ in a }
all[InferenceChannel.sigh] = (1, 1)
engine.evaluate(frame(0, both, all), .init())
plain.evaluate(frame(0, both), .init())
check(engine.output.values["ParamBreath"] == 1 && engine.output.tracked.contains("ParamBreath"), "sigh drives breath")
engine.evaluate(frame(1, both), .init())
plain.evaluate(frame(1, both), .init())
for id in ["ParamBreath", "face.smile", open] {
  check(engine.output.values[id] == plain.output.values[id], "expired: " + id)
}
check(!engine.output.tracked.contains("ParamBreath") && engine.output.values[InferenceChannel.sigh] == nil, "handed back")

if failures > 0 {
  print("\(failures) of \(checks) checks failed")
  exit(1)
}
print("PASS: \(checks) checks — estimate fusion")
