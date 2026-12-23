import Foundation
@testable import PuriCamera

var failures = 0
func check(_ ok: Bool, _ name: String, line: Int = #line) {
  if !ok {
    failures += 1
    print("FAIL \(line): \(name)")
  }
}

final class Mock: InferenceProvider {
  let info: InferenceInfo
  var calls: [(InferenceRequest, (InferenceResult) -> Void)] = []
  init(_ feature: InferenceFeature = .voiceShape) {
    info = InferenceInfo(
      feature: feature, version: 1, outputs: [InferenceChannel.smile], window: 40_000,
      lookahead: 0, budget: 0.01)
  }
  var releases = 0, prepares = 0
  var load: ((String?) -> Void)?
  var deferred = false
  func prepare(completion: @escaping (String?) -> Void) {
    prepares += 1
    if deferred { load = completion } else { completion(nil) }
  }
  func release() { releases += 1 }
  func reset() {}
  func infer(_ r: InferenceRequest, completion: @escaping (InferenceResult) -> Void) {
    calls.append((r, completion))
  }
  func answer(_ i: Int, _ edit: (inout InferenceResult) -> Void = { _ in }) {
    var r = InferenceResult(calls[i].0, info)
    r.values = [InferenceChannel.smile: 1]
    r.confidence = [InferenceChannel.smile: 1]
    edit(&r)
    calls[i].1(r)
  }
}

var time = 0.0
var hot = false
let session = UUID()
func make(_ providers: [InferenceProvider]) -> Inference {
  let i = Inference(providers: providers, defaults: nil, clock: { time }, constrained: { hot })
  for f in InferenceFeature.allCases { i.options[f] = .init(enabled: true, strength: 1) }
  return i
}
func frame(_ t: Int64, _ values: [String: Float] = [:], audio: UInt64 = 1) -> InputFrame {
  InputFrame(
    sessionID: session, epoch: 1, sequence: UInt64(clamping: t), captureTime: t, duration: 33_333,
    faceTime: t, values: values, confidence: values.mapValues { _ in 1 }, audioEpoch: audio,
    audioSource: "iphone")
}
@discardableResult func run(_ i: Inference, _ t: Int64, _ v: [String: Float] = [:], audio: UInt64 = 1)
  -> [String: Float]
{
  var f = frame(t, v, audio: audio)
  i.process(&f)
  return f.values.filter { $0.key.hasPrefix("inference.") }
}

// Disabled by default: the frame is identical.
let off = Inference(defaults: nil)
var untouched = frame(1_000_000, ["audio.speech": 1])
off.process(&untouched)
check(untouched.values == ["audio.speech": 1] && untouched.confidence == ["audio.speech": 1], "off")

// Voice shape.
var voice: [String: Float] = [
  "audio.speech": 1, "audio.open": 0.8, "audio.closure": 0, "audio.A": 0.9, "audio.I": 0.02,
  "audio.U": 0.02, "audio.E": 0.02, "audio.O": 0.02,
]
let builtin = make([VoiceShapeProvider(), StyleProvider()])
var out = run(builtin, 1_000_000, voice)
check((out[InferenceChannel.mouthOpen] ?? 0) > 0.7, "A opens")
check(out[InferenceChannel.smile] == nil, "no style without intonation")
voice["audio.A"] = 0.4
check(run(builtin, 1_033_000, voice).isEmpty, "low confidence vowel")
voice["audio.A"] = .nan
check(run(builtin, 1_066_000, voice).isEmpty, "NaN vowel")
voice["audio.A"] = nil
check(run(builtin, 1_099_000, voice).isEmpty, "missing vowel")
voice["audio.A"] = 0.9
voice["audio.closure"] = 0.9
out = run(builtin, 1_132_000, voice)
check(out[InferenceChannel.mouthOpen] == 0 && out[InferenceChannel.lipClose] == 0.9, "closure")

// Distinguish audio routing, missing calibration and weak evidence without inventing motion.
do {
  let probe = make([VoiceShapeProvider()])
  func reason(_ text: String) {
    check(probe.status[.voiceShape]?.contains(text) == true, "voice status: " + text)
  }
  run(probe, 1_000_000)
  reason("音声データ")
  run(probe, 1_033_000, ["audio.speech": 0])
  reason("声を待って")
  run(probe, 1_066_000, ["audio.speech": 1])
  reason("母音を学習")
  var v = voice
  v["audio.closure"] = 0
  v["audio.A"] = 0.3
  run(probe, 1_099_000, v)
  reason("判別できません")
  v["audio.A"] = 0.9
  v[InferenceChannel.audioAge] = 0.11
  check(run(probe, 1_132_000, v).isEmpty, "expired voice stays out")
  reason("遅れて")
  v[InferenceChannel.audioAge] = 0.025
  run(probe, 1_165_000, v)
  reason("口を動かして")
  check(run(probe, 1_198_000, ["audio.speech": 0]).isEmpty, "only the label persists")
  reason("直前")
  for n in 1...39 {
    let outputs = run(probe, 1_165_000 + Int64(n * 100_000), ["audio.speech": 0])
    check(outputs.isEmpty && probe.feedback.contains(.voiceShape), "stable confirmation without stale motion")
  }
  run(probe, 5_165_000, ["audio.speech": 0])
  check(probe.feedback.isEmpty, "confirmation expires after four seconds")
  run(probe, 5_198_000, v)
  check(probe.feedback.contains(.voiceShape), "new confirmation")
  run(probe, 5_231_000, ["audio.speech": 0], audio: 2)
  check(probe.feedback.isEmpty, "mic change clears confirmation")
  reason("声を待って")
}

// Style needs both face and intonation.
let smile: [String: Float] = ["arkit.mouthSmileLeft": 0.6, "arkit.mouthSmileRight": 0.6]
check(run(builtin, 1_165_000, smile).isEmpty, "silent smile")
var lively = smile
lively["audio.speech"] = 1
lively["audio.intonation"] = 0.8
check((run(builtin, 1_198_000, lively)[InferenceChannel.smile] ?? 0) > 0.6, "corroborated")
check(run(builtin, 1_231_000, ["audio.speech": 1, "audio.intonation": 0.8]).isEmpty, "voice only")

// Negotiation.
builtin.configure(negotiated: [:])
check(run(builtin, 1_264_000, lively).isEmpty, "incompatible peer")
builtin.configure(negotiated: Inference.outputs)
check(!run(builtin, 1_297_000, lively).isEmpty, "compatible peer")

// One in flight, latest pending.
var mock = Mock()
var i = make([mock])
for t in [1_000_000, 1_033_000, 1_066_000] as [Int64] { run(i, t) }
check(mock.calls.count == 1, "one in flight")
mock.answer(0)
check(mock.calls.count == 2 && mock.calls[1].0.target == 1_066_000, "latest pending")

// Old generation.
i.reset()
mock.answer(1)
check(run(i, 1_099_000).isEmpty, "old generation")

// Impossible times, versions, devices and expiry.
let edits: [(inout InferenceResult) -> Void] = [
  { $0.start = $0.end + 1 }, { $0.target += 1_000_000 }, { $0.expiry = $0.target },
  { $0.expiry += 10_000_000 }, { $0.generation += 1 }, { $0.version = 2 }, { $0.device = "mac" },
  { $0.values[InferenceChannel.smile] = .nan }, { $0.confidence = [:] },
]
for (n, edit) in edits.enumerated() {
  mock = Mock()
  i = make([mock])
  run(i, 1_000_000)
  mock.answer(0, edit)
  check(run(i, 1_033_000).isEmpty, "invalid result \(n)")
}
mock = Mock()
i = make([mock])
run(i, 1_000_000)
mock.answer(0)
check(!run(i, 1_033_000).isEmpty, "valid result")
check(run(i, 1_130_000).isEmpty, "expired")
check(run(i, 1_150_000, audio: 2).isEmpty, "audio epoch change")

// Slow and hot.
mock = Mock()
i = make([mock])
run(i, 1_000_000)
time += 1
mock.answer(0)
run(i, 1_033_000)
check(mock.calls.count == 1, "cooldown")
time += 6
run(i, 1_066_000)
check(mock.calls.count == 2, "cooldown ends")
hot = true
run(i, 1_099_000)
mock.answer(1)
check(mock.calls.count == 2 && run(i, 1_132_000).isEmpty, "thermal")
hot = false

// Events: dedup, end, missing end.
mock = Mock(.events)
i = make([mock])
func event(_ t: Int64, _ phase: InferenceEvent.Phase, _ id: String = "a") -> Float? {
  let before = mock.calls.count
  run(i, t)
  mock.answer(before) {
    $0.values = [:]
    $0.events = [
      .init(id: id, kind: .laughter, phase: phase, time: t, expiry: t + 500_000, confidence: 0.9)
    ]
  }
  return run(i, t + 1_000)[InferenceChannel.laugh].also { mock.answer(mock.calls.count - 1) { $0.values = [:] } }
}
extension Optional {
  func also(_ body: () -> Void) -> Self {
    body()
    return self
  }
}
check(event(1_000_000, .start) == 0.9, "start")
check(event(1_100_000, .start) == 0.9, "duplicate keeps first")
check(event(1_200_000, .end) == nil, "end")
check(event(1_300_000, .start) == nil, "ended id stays ended")
check(event(1_400_000, .start, "b") == 0.9, "new id")
check(run(i, 1_850_000)[InferenceChannel.laugh] == 0.9, "held until expiry")
mock.answer(mock.calls.count - 1) { $0.values = [:] }
check(run(i, 1_901_000).isEmpty, "missing end expires")

// Strength: opening keeps its value and loses confidence.
let half = make([VoiceShapeProvider()])
half.options.voiceShape.strength = 0.5
var full = voice
full["audio.closure"] = 0
var shaped = frame(1_000_000, full)
half.process(&shaped)
check((shaped.values[InferenceChannel.mouthOpen] ?? 0) > 0.7, "opening unscaled")
check(shaped.confidence[InferenceChannel.mouthOpen] == 0.5, "confidence scaled")

// The 120 ms deadline counts from when the audio was heard, not from the frame or completion.
mock = Mock()
i = make([mock])
run(i, 1_000_000, [InferenceChannel.audioAge: 0.07])
check(abs(mock.calls[0].0.target - 930_000) < 10, "target is audio time")
mock.answer(0) { $0.expiry = $0.target + 500_000 }
check(!run(i, 1_049_000).isEmpty, "within deadline")
check(run(i, 1_051_000).isEmpty, "past deadline")

// Mac microphone: only what the Mac estimated is used.
let remote = make([VoiceShapeProvider()])
func mac(_ t: Int64, _ extra: [String: Float]) -> InputFrame {
  var f = frame(t, full.merging(extra) { $1 })
  f.audioSource = "mac"
  remote.process(&f)
  return f
}
check(mac(1_000_000, [:]).values[InferenceChannel.mouthOpen] == nil, "no estimate on the iPhone")
let derived = [InferenceChannel.remote(InferenceChannel.lipWidth): Float(-0.5)]
check(mac(1_033_000, derived).values[InferenceChannel.lipWidth] == -0.5, "Mac estimate")

// Provider contract: slow preparation, failure, release, duplicate and missing answers.
mock = Mock()
mock.deferred = true
i = make([mock])
run(i, 1_000_000)
run(i, 1_033_000)
check(mock.calls.isEmpty && mock.prepares == 1, "waits for preparation")
let stale = mock.load
mock.load?("load failed")
run(i, 1_066_000)
check(mock.calls.isEmpty && i.status[.voiceShape] == "利用不可: load failed", "failure is a state")
i.options.voiceShape.enabled = false
check(mock.releases == 1, "release on disable")
i.options.voiceShape.enabled = true
run(i, 1_099_000)
stale?(nil)
run(i, 1_132_000)
check(mock.calls.isEmpty && mock.prepares == 2, "stale preparation ignored")
mock.load?(nil)
run(i, 1_165_000)
check(mock.calls.count == 1, "ready")
i.options.voiceShape.enabled = false
i.options.voiceShape.enabled = true
run(i, 1_198_000)
mock.load?(nil)
run(i, 1_231_000)
mock.answer(0)
check(mock.calls.count == 2 && run(i, 1_264_000).isEmpty, "released work ignored")
mock = Mock()
i = make([mock])
run(i, 1_000_000)
run(i, 1_033_000)
mock.answer(0)
mock.answer(0)
check(mock.calls.count == 2, "duplicate completion")
time += 1
run(i, 1_066_000)
time += 10
run(i, 1_099_000)
check(mock.calls.count == 2, "no second request beside an unanswered one")
mock.answer(1)
time += 10
run(i, 1_132_000)
check(mock.calls.count == 3, "recovers once answered")

// A preparation that never answers fails once; only a toggle retries it.
mock = Mock()
mock.deferred = true
i = make([mock])
run(i, 1_000_000)
let lost = mock.load
time += 6
run(i, 1_033_000)
time += 60
run(i, 1_066_000)
check(mock.prepares == 1 && mock.releases == 1, "prepare timeout, no retry")
check(i.status[.voiceShape]?.hasPrefix("利用不可") == true, "prepare timeout status")
lost?(nil)
run(i, 1_099_000)
check(mock.calls.isEmpty, "late preparation after timeout")
i.options.voiceShape.enabled = false
lost?(nil)
run(i, 1_132_000)
check(mock.calls.isEmpty && mock.prepares == 1, "disabled stays disabled")
i.options.voiceShape.enabled = true
run(i, 1_165_000)
check(mock.prepares == 2, "toggle retries")

// Toggling releases once; unrelated changes leave a disabled slot alone.
i.options.voiceShape.enabled = false
let released = mock.releases
i.options.voiceShape.strength = 0.2
check(mock.releases == released, "released once")

// A request never answered does not survive a source change, before or after it stalls.
for resetFirst in [true, false] {
  mock = Mock()
  i = make([mock])
  run(i, 1_000_000)
  if resetFirst { run(i, 1_033_000, audio: 2) }
  time += 1
  run(i, 1_066_000, audio: resetFirst ? 2 : 1)
  if !resetFirst { run(i, 1_099_000, audio: 3) }
  let audio: UInt64 = resetFirst ? 2 : 3
  time += 6
  run(i, 1_132_000, audio: audio)
  check(mock.releases == 1 && mock.calls.count == 2, "recovers after reset \(resetFirst)")
  mock.answer(0)
  check(run(i, 1_165_000, audio: audio).isEmpty, "abandoned answer ignored")
}

// Invalid clocks and frame times neither trap nor activate.
mock = Mock()
i = make([mock])
let valid = time
time = .nan
run(i, 1_000_000)
check(mock.calls.isEmpty && mock.prepares == 0, "invalid clock starts nothing")
time = valid
run(i, 1_000_000)
time = .nan
mock.answer(0)
time = valid
check(run(i, 1_033_000).isEmpty, "answer at invalid time")
time += 6
run(i, 1_066_000)
check(mock.calls.count == 2, "clock recovery")
run(i, .min)
time += 6
run(i, 1_099_000)
mock.answer(mock.calls.count - 1) { $0.expiry = .max }
check(run(i, 1_132_000).isEmpty, "extreme expiry")

// Late events never start; a paused detector leaves none active.
mock = Mock(.events)
i = make([mock])
func laughter(_ t: Int64) -> (inout InferenceResult) -> Void {
  {
    $0.values = [:]
    $0.events = [
      .init(id: "x", kind: .laughter, phase: .start, time: t, expiry: t + 2_000_000, confidence: 0.9)
    ]
  }
}
run(i, 1_000_000, [InferenceChannel.audioAge: 0.2])
mock.answer(0, laughter(1_000_000))
check(run(i, 1_033_000).isEmpty, "event from old audio")
mock.answer(1, laughter(1_033_000))
check(!run(i, 1_066_000).isEmpty, "fresh event")
time += 1
run(i, 1_099_000)
time += 6
mock.answer(2)
time += 6
check(run(i, 1_132_000).isEmpty, "paused detector keeps no event")

print(failures == 0 ? "inference checks passed" : "\(failures) failures")
exit(failures == 0 ? 0 : 1)
