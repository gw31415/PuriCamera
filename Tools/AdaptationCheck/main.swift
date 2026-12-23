import Foundation

@testable import PuriCamera

var checks = 0
func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
  checks += 1
  if !condition {
    print("FAIL line \(line): \(message)")
    exit(1)
  }
}
func near(_ a: Float?, _ b: Float) -> Bool { a.map { abs($0 - b) < 0.001 } ?? false }

final class Memory {
  var data: Data?
  var fails = false
  var storage: AdaptationStorage {
    AdaptationStorage(
      load: { self.data },
      save: {
        if self.fails { return false }
        self.data = $0
        return true
      })
  }
}

let session = UUID()
var clock: Int64 = 0
func frame(_ coefficients: [String: Float] = [:], face: Bool = true, epoch: UInt64 = 1) -> InputFrame {
  clock += 33_333
  var values = [String: Float]()
  for id in AdaptationStep.channels { values["arkit." + id] = coefficients[id] ?? 0.1 }
  let v = { values["arkit." + $0]! }
  values["ParamEyeLOpen"] = 1 - v("eyeBlinkLeft")
  values["ParamEyeROpen"] = 1 - v("eyeBlinkRight")
  values["ParamMouthOpenY"] = v("jawOpen")
  values["ParamMouthForm"] = v("mouthSmileLeft") + v("mouthSmileRight") - v("mouthFrownLeft") - v("mouthFrownRight")
  values["ParamBrowLY"] = v("browInnerUp") - v("browDownLeft")
  values["ParamBrowRY"] = v("browInnerUp") - v("browDownRight")
  values["ParamAngleX"] = 3
  values["ParamAngleY"] = -2
  values["ParamAngleZ"] = 1
  values["ParamEyeBallX"] = 0.3
  values["arkit.eyeLookInLeft"] = 0.2
  return InputFrame(
    sessionID: session, epoch: epoch, sequence: UInt64(clock), captureTime: clock, duration: 33_333,
    faceTime: face ? clock : nil, values: values, confidence: [:])
}
func feed(_ a: Adaptation, _ c: [String: Float] = [:], count: Int = 90) {
  for _ in 0..<count {
    var f = frame(c)
    a.process(&f)
  }
}
func record(_ a: Adaptation, _ step: AdaptationStep, _ c: [String: Float] = [:]) {
  a.begin(step)
  feed(a, c)
}
func same(_ a: InputFrame, _ b: InputFrame) -> Bool { a.values == b.values && a.confidence == b.confidence }
func processed(_ a: Adaptation, _ input: InputFrame) -> InputFrame {
  var output = input
  a.process(&output)
  return output
}

// Default is exact passthrough, including invalid values.
let memory = Memory()
let a = Adaptation(storage: memory.storage)
var odd = frame(["jawOpen": 7])
odd.values["arkit.eyeBlinkLeft"] = -3
expect(same(processed(a, odd), odd), "default passthrough")
expect(!a.state.enabled && !a.state.calibrated && memory.data == nil, "off and unsaved by default")

// Order, stability and range checks.
do {
  let comparison = Adaptation(storage: Memory().storage)
  comparison.setStrength(0.5)
  record(comparison, .neutral)
  let sample = frame(["jawOpen": 0.55, "eyeBlinkLeft": 0.55])
  expect(same(processed(comparison, sample), sample), "neutral preview leaves live unchanged")
  let neutral = comparison.state.metrics
  expect(neutral.count == AdaptationStep.channels.count, "neutral compares every channel")
  expect(near(neutral.first { $0.id == "jawOpen" }?.after, 0.525), "neutral uses saved strength")
  _ = processed(comparison, frame(face: false))
  expect(comparison.state.metrics.isEmpty, "lost face clears comparison")
  record(comparison, .jaw, ["jawOpen": 0.7])
  let next = frame(["jawOpen": 0.55, "eyeBlinkLeft": 0.55])
  expect(same(processed(comparison, next), next), "partial preview leaves live unchanged")
  let metrics = comparison.state.metrics
  expect(near(metrics.first { $0.id == "jawOpen" }?.after, 0.65), "trained channel")
  expect(near(metrics.first { $0.id == "eyeBlinkLeft" }?.after, 0.525), "untrained channel")
  expect(comparison.accept(), "accept partial calibration")
  let applied = processed(comparison, next)
  expect(metrics.allSatisfy { near(applied.values["arkit." + $0.id], $0.after) }, "preview matches acceptance")
}
a.begin(.jaw)
expect(a.state.capturing == nil, "neutral comes first")
record(a, .neutral, ["jawOpen": 0.9])
expect(a.candidate == nil, "tense neutral rejected")
a.begin(.neutral)
for i in 0..<90 {
  var f = frame(["jawOpen": i % 2 == 0 ? 0.0 : 0.4])
  a.process(&f)
}
expect(a.candidate == nil && a.state.capturing == nil, "unstable rejected")
record(a, .neutral)
expect(a.state.counts[.neutral] == 45, "retained count")
a.begin(.jawHalf)
expect(a.state.capturing == nil, "half needs its range")
record(a, .jaw, ["jawOpen": 0.2])
expect(a.state.counts[.jaw] == nil, "small range rejected")
record(a, .jaw, ["jawOpen": 0.7])
record(a, .jawHalf, ["jawOpen": 0.69])
expect(a.state.counts[.jawHalf] == nil, "half too close to full")
record(a, .jawHalf, ["jawOpen": 0.25])
record(a, .blink, ["eyeBlinkLeft": 0.8, "eyeBlinkRight": 0.8])
expect(memory.data == nil, "nothing persists before acceptance")
let raw = frame(["jawOpen": 0.25, "eyeBlinkLeft": 0.8])
expect(same(processed(a, raw), raw), "candidate does not alter the stream")
feed(a, ["jawOpen": 0.25], count: 10)
let jaw = a.state.metrics.first { $0.id == "jawOpen" }
expect(near(jaw?.before, 0.25) && near(jaw?.after, 0.5), "live comparison")

// Cancel discards everything.
a.cancel()
expect(a.candidate == nil && a.state.counts.isEmpty && memory.data == nil, "cancel")

// Accept: corrected channels stay coherent; head, gaze and unrelated axes are untouched.
record(a, .neutral)
record(a, .jaw, ["jawOpen": 0.7])
record(a, .jawHalf, ["jawOpen": 0.25])
record(a, .blink, ["eyeBlinkLeft": 0.8, "eyeBlinkRight": 0.8])
a.accept()
expect(a.state.enabled && a.state.calibrated && a.state.canUndo, "accepted")
let savedOptions = memory.data
var previewOnly = raw
a.correct(&previewOnly, enabled: true, strength: 0.5)
expect(near(previewOnly.values["arkit.jawOpen"], 0.375), "draft strength")
expect(memory.data == savedOptions && a.state.strength == 1, "preview is isolated")
let out = processed(a, raw)
expect(near(out.values["arkit.jawOpen"], 0.5) && near(out.values["ParamMouthOpenY"], 0.5), "response curve")
expect(near(out.values["arkit.eyeBlinkLeft"], 1) && near(out.values["ParamEyeLOpen"], 0), "blink range")
expect(near(out.values["arkit.eyeBlinkRight"], 0) && near(out.values["ParamEyeROpen"], 1), "independent eyes")
for id in ["ParamAngleX", "ParamAngleY", "ParamAngleZ", "ParamEyeBallX", "arkit.eyeLookInLeft"] {
  expect(out.values[id] == raw.values[id], "untouched " + id)
}
expect(a.applyOptions(enabled: true, strength: 0.5), "apply draft")
expect(near(processed(a, raw).values["arkit.jawOpen"], 0.375), "strength")
a.setStrength(0)
expect(same(processed(a, raw), raw), "zero strength is exact")
a.setStrength(1)
a.setEnabled(false)
expect(same(processed(a, raw), raw), "disabled is exact")
a.setEnabled(true)

// Stale, faceless and invalid input.
var stale = frame(["jawOpen": 0.25])
stale.faceTime = stale.captureTime - 300_000
expect(same(processed(a, stale), stale), "stale")
let lost = frame(["jawOpen": 0.25], face: false)
expect(same(processed(a, lost), lost), "lost")
var bad = frame()
bad.values["arkit.jawOpen"] = .nan
let fixed = processed(a, bad)
expect(fixed.values["arkit.jawOpen"]!.isNaN && fixed.values["ParamMouthOpenY"] == bad.values["ParamMouthOpenY"], "invalid")

// Persistence, undo, failed save and deletion.
expect(near(processed(Adaptation(storage: memory.storage), raw).values["arkit.jawOpen"], 0.5), "reload")
record(a, .neutral)
record(a, .jaw, ["jawOpen": 0.4])
memory.fails = true
expect(!a.applyOptions(enabled: false, strength: 0.1), "option save failure")
expect(a.state.enabled && a.state.strength == 1, "failed apply preserves both options")
a.accept()
expect(a.candidate != nil && near(processed(a, raw).values["arkit.jawOpen"], 0.5), "failed save changes nothing")
memory.fails = false
a.accept()
expect(near(processed(a, raw).values["arkit.jawOpen"], 0.5), "half of new range")
expect(near(processed(a, frame(["jawOpen": 0.4])).values["arkit.jawOpen"], 1), "second generation")
a.undo()
expect(near(processed(a, frame(["jawOpen": 0.4])).values["arkit.jawOpen"], 0.7071), "undo restores")
expect(!a.state.canUndo, "single generation")
a.delete()
expect(!a.state.calibrated && !a.state.canUndo && !a.state.enabled, "deleted")
let text = String(data: memory.data!, encoding: .utf8)!
expect(!text.contains("curves"), "no calibration or undo copy remains")
memory.data = Data(#"{"schema":2,"enabled":true,"strength":1}"#.utf8)
expect(!Adaptation(storage: memory.storage).state.enabled, "unknown schema ignored")

// Capture aborts on reset, loss, source switch, stall of new face data and user request.
let b = Adaptation(storage: Memory().storage)
for interrupt in 0..<4 {
  b.begin(.neutral)
  feed(b, count: 50)
  expect(b.state.capturing == .neutral && b.state.progress > 0, "collecting")
  switch interrupt {
  case 0: b.reset()
  case 1: b.abort()
  case 2:
    var f = frame(epoch: 2)
    b.process(&f)
  default:
    for _ in 0..<12 {
      var f = frame(face: false)
      b.process(&f)
    }
    feed(b, count: 1)
  }
  expect(b.state.capturing == nil && b.candidate == nil, "interrupted \(interrupt)")
}
b.begin(.neutral)
for _ in 0..<260 {
  var f = frame(face: false)
  b.process(&f)
}
expect(b.state.capturing == nil, "timeout without a face")

// Missing and non-finite coefficients are never collected, for neutral or a range.
for step in [AdaptationStep.neutral, .jaw] {
  for value in [Float?.none, .nan, .infinity] {
    let c = Adaptation(storage: Memory().storage)
    if step != .neutral { record(c, .neutral) }
    c.begin(step)
    for _ in 0..<260 {
      var f = frame(["jawOpen": 0.7])
      f.values["arkit.jawOpen"] = value
      c.process(&f)
    }
    expect(c.state.capturing == nil && c.state.counts[step] == nil, "missing or invalid \(step)")
  }
}

// Time running backwards or negative cancels the capture.
for time in [Int64(0), .min] {
  b.begin(.neutral)
  feed(b, count: 50)
  var f = frame()
  f.captureTime = time
  f.faceTime = time
  b.process(&f)
  expect(b.state.capturing == nil && b.candidate == nil, "bad time \(time)")
}

// File storage in a throwaway directory: replacement, backup exclusion, corrupt recovery.
let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let url = directory.appendingPathComponent("adaptation.json")
let file = AdaptationStorage.file(url)
func excluded() -> Bool {
  let fresh = URL(fileURLWithPath: url.path)
  return (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true
}
for text in ["first", "second"] {
  expect(file.save(Data(text.utf8)) && file.load() == Data(text.utf8), "saved " + text)
  expect(excluded(), "excluded " + text)
}
expect(
  (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["adaptation.json"],
  "no leftover copy")
let recovered = Adaptation(storage: file)
expect(!recovered.state.enabled && !recovered.state.calibrated, "corrupt file is defaults")
recovered.setStrength(0.5)
expect(Adaptation(storage: file).state.strength == 0.5 && excluded(), "corrupt file replaced")
try? FileManager.default.removeItem(at: directory)

// Optional closed-mouth check works without first replacing a full face calibration.
do {
  let memory = Memory()
  let a = Adaptation(storage: memory.storage)
  func down(_ jaw: Float, pitch: Float = -20, speech: Float = 0) -> InputFrame {
    var f = frame(["jawOpen": jaw])
    f.values["ParamAngleY"] = pitch
    f.values["arkit.mouthClose"] = 0
    f.values["audio.speech"] = speech
    return f
  }
  func feedDown(_ jaw: Float, pitch: Float = -20, speech: Float = 0, count: Int = 90) {
    for _ in 0..<count { _ = processed(a, down(jaw, pitch: pitch, speech: speech)) }
  }
  feedDown(0.3, speech: 1)
  feedDown(0.3, pitch: 0)
  feedDown(0.3, count: 12)
  expect(!a.state.suggestDownClosed, "no suggestion on speech, frontal pose or a brief nod")
  feedDown(0.3)
  expect(a.state.suggestDownClosed && memory.data == nil, "suggest but do not auto-calibrate")
  a.begin(.downClosed)
  feedDown(0.02)
  expect(a.candidate == nil && a.state.message.contains("不要"), "no unnecessary correction")
  a.begin(.downClosed)
  feedDown(0.3)
  expect(a.state.hasCandidate && !a.state.enabled && memory.data == nil, "explicit candidate only")
  expect(a.accept(), "standalone downward capture")
  let reloaded = Adaptation(storage: memory.storage)
  let closed = processed(reloaded, down(0.3))
  expect(near(closed.values["arkit.jawOpen"], 0) && near(closed.values["ParamMouthOpenY"], 0), "both renderers corrected")
  expect(near(processed(reloaded, down(0.3, pitch: 0)).values["arkit.jawOpen"], 0.3), "front unchanged")
  expect(near(processed(reloaded, down(1)).values["arkit.jawOpen"], 1), "full opening preserved")
  let slight = processed(reloaded, down(0.37))
  expect(slight.personalJaw && near(slight.values["arkit.jawOpen"], 0.1), "personal baseline applied once")
  let table = slight.values.keys.sorted()
  let wire = WireInput(slight, session: session, model: "test", revision: UUID(), table: table)
  let remote = try JSONDecoder().decode(WireInput.self, from: JSONEncoder().encode(wire))
    .frame(table: table, validate: ExpressionChannel.validate)!
  for input in [slight, remote] {
    var engine = ExpressionEngine()
    _ = engine.evaluate(input, ExpressionSettings())
    expect(near(engine.output.values["face.mouthOpen"], 0.1), "small opening preserved locally and over wire")
  }
  var draft = slight
  draft.values = down(0.15).values
  reloaded.correct(&draft, enabled: false, strength: 1)
  expect(!draft.personalJaw, "disabled preview clears inherited calibration")
  expect(!processed(reloaded, down(0.3, pitch: 0)).personalJaw, "front uses ordinary noise gate")
  draft = down(0.15)
  reloaded.correct(&draft, enabled: true, strength: 0)
  expect(!draft.personalJaw, "zero strength retains general compensation")
  expect(reloaded.undo() && !reloaded.state.calibrated, "undo standalone capture")
  expect(!processed(reloaded, down(0.3)).personalJaw, "undo restores general compensation")
  record(a, .neutral)
  record(a, .blink, ["eyeBlinkLeft": 0.8, "eyeBlinkRight": 0.8])
  expect(a.accept(), "ordinary calibration")
  let eyes = processed(a, down(0.3)).values["ParamEyeLOpen"]
  a.begin(.downClosed)
  feedDown(0.35)
  expect(a.accept() && a.state.counts[.blink] != nil, "append without losing previous samples")
  expect(processed(a, down(0.35)).values["ParamEyeLOpen"] == eyes, "eye curve untouched")
  expect(a.undo() && a.state.counts[.blink] != nil && a.state.counts[.downClosed] == nil, "undo only mouth addition")
}

print("adaptation: \(checks) checks passed")
