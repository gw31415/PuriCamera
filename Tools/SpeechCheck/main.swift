import AVFoundation
import Foundation
@testable import PuriCamera

// Smoke and quantitative comparison for §8 and §10.4: the unassisted v0.3 path against the
// optional v0.4 voice shape on the same held-out synthetic utterances. Calibration uses the
// "-125" vowels, evaluation the "-152" vowels and "japanese", all from one synthetic speaker.
// Nothing here says anything about real users, rooms or microphones.

setvbuf(stdout, nil, _IOLBF, 0)
guard let fixtures = ProcessInfo.processInfo.environment["PURI_SPEECH_FIXTURES"], !fixtures.isEmpty
else {
  // Not part of the default suites: the synthetic WAV files are not in the repository.
  print("SpeechCheck needs PURI_SPEECH_FIXTURES=<directory of synthetic 16 kHz mono WAV files>")
  exit(2)
}

var checks = 0, failures = 0
func check(_ ok: Bool, _ name: String) {
  checks += 1
  if !ok {
    failures += 1
    print("FAIL: " + name)
  }
}

let rate = 16_000, window = 640, hop = 160
let vowels = ["A", "I", "U", "E", "O"]

func load(_ name: String) throws -> [Float] {
  let url = URL(fileURLWithPath: fixtures).appendingPathComponent(name + ".wav")
  let audio = try AVAudioFile(forReading: url)
  guard audio.processingFormat.channelCount == 1, audio.processingFormat.sampleRate == Double(rate),
    let buffer = AVAudioPCMBuffer(
      pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length))
  else { fatalError("\(name).wav is not 16 kHz mono") }
  try audio.read(into: buffer)
  return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
}

guard let extractor = AudioFeatureExtractor() else { fatalError("no DSP") }
func measure(_ x: [Float], at offset: Int) -> VoiceFrame? {
  x.withUnsafeBufferPointer { extractor.measure($0.baseAddress! + offset) }
}
func voiced(_ x: [Float]) -> [VoiceFrame] {
  stride(from: 0, through: x.count - window, by: hop).compactMap { measure(x, at: $0) }
    .filter { $0.db > -40 && !$0.clipped && $0.pitch != nil }
}
func percentile(_ x: [Double], _ p: Double) -> Double {
  let s = x.sorted()
  return s.isEmpty ? .nan : s[max(0, Int((p * Double(s.count)).rounded(.up)) - 1)]
}
func mean(_ x: [Float]) -> Float { x.isEmpty ? 0 : x.reduce(0, +) / Float(x.count) }
func f(_ x: Float) -> String { String(format: "%.3f", x) }

// Calibration: three consecutive thirds of each vowel stand in for three takes (short parts
// repeat to the minimum) and digital silence for the silent takes.
let silent = measure([Float](repeating: 0, count: window), at: 0)!
var takes = [[VoiceFrame]](repeating: [VoiceFrame](repeating: silent, count: 44), count: 3)
for v in vowels {
  let rows = voiced(try load(v + "-125"))
  guard rows.count >= 18 else { fatalError("\(v)-125: only \(rows.count) voiced windows") }
  for i in 0..<3 {
    let part = Array(rows[(i * rows.count / 3)..<((i + 1) * rows.count / 3)])
    takes.append((0..<max(VoiceProfile.minimum, part.count)).map { part[$0 % part.count] })
  }
}
let profile: VoiceProfile
switch VoiceProfile.build(takes) {
case .success(let built): profile = built
case .failure(let issue):
  print("FAIL: calibration rejected: \(issue)")
  exit(1)
}

// Held-out classification. Both versions use this classifier.
print("confusion, held-out windows (rows truth; columns A I U E O unknown)")
var right = 0, unknown = 0, total = 0
for (truth, v) in vowels.enumerated() {
  var row = [Int](repeating: 0, count: 6)
  for frame in voiced(try load(v + "-152")) {
    let (p, confidence) = profile.classify(frame.coefficients)
    row[confidence < 0.25 ? 5 : p.indices.max { p[$0] < p[$1] }!] += 1
  }
  let n = row.reduce(0, +)
  check(n > 0, "\(v)-152 has voiced windows")
  print("  \(v) \(row.map(String.init).joined(separator: " ")) (n=\(n))")
  right += row[truth]
  unknown += row[5]
  total += n
}
print("  correct \(right) wrong \(total - right - unknown) unknown \(unknown) of \(total)")

enum Face { case none, closedLips }

/// One 30 fps output tick. `time` is in samples of the padded signal.
struct Tick {
  var time: Int
  var open, round, width, corner, smile: Float
  var shaped: Bool
}

var cost: [Bool: [Double]] = [false: [], true: []]

/// Runs features -> (optional Inference) -> pose synthesis. Each tick sees only the newest
/// window that has ended, so nothing looks ahead.
func run(_ x: [Float], assisted: Bool, face: Face = .none) -> [Tick] {
  extractor.setProfile(profile)
  let inference = Inference(defaults: nil, clock: { 0 }, constrained: { false })
  if assisted { inference.options.voiceShape.enabled = true }  // default strength
  var engine = ExpressionEngine()
  let session = UUID()
  var next = 0, sequence: UInt64 = 0
  var latest = AudioFeatureFrame.missing
  var center = 0
  var out: [Tick] = []
  var tick = window
  while tick <= x.count {
    while next + window <= tick {
      latest = extractor.features(measure(x, at: next))
      center = next + window / 2
      next += hop
    }
    let time = 1_000_000 + Int64(tick) * 1_000_000 / Int64(rate)
    var values = latest.values
    var confidence = values.mapValues { _ in latest.confidence }
    values[InferenceChannel.audioAge] = Float(tick - center) / Float(rate)
    if face == .closedLips {
      for (id, v) in ["arkit.jawOpen": Float(0.4), "arkit.mouthClose": 1, "ParamMouthOpenY": 0.4] {
        values[id] = v
        confidence[id] = 1
      }
    }
    var input = InputFrame(
      sessionID: session, epoch: 1, sequence: sequence, captureTime: time, duration: 33_333,
      faceTime: face == .none ? nil : time, values: values, confidence: confidence, audioEpoch: 1,
      audioSource: "iphone")
    let began = DispatchTime.now().uptimeNanoseconds
    inference.process(&input)
    engine.evaluate(input, .init())
    cost[assisted]!.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
    let pose = engine.output.values
    out.append(
      Tick(
        time: tick, open: pose["face.mouthOpen"] ?? 0, round: pose["face.lipRound"] ?? 0,
        width: pose["face.lipWidth"] ?? 0,
        corner: max(abs(pose["face.mouthForm"] ?? 0), abs(pose["ParamMouthForm"] ?? 0)),
        smile: pose["face.smile"] ?? 0,
        shaped: input.values[InferenceChannel.mouthOpen] != nil))
    sequence += 1
    tick += rate / 30
  }
  return out
}

let pad = rate / 2
func padded(_ x: [Float]) -> [Float] {
  let zeros = [Float](repeating: 0, count: pad)
  return zeros + x + zeros
}
/// Reference span of the synthetic signal itself: first to last 10 ms block above -40 dBFS.
func speechSpan(_ x: [Float]) -> (onset: Int, offset: Int) {
  let loud = stride(from: 0, through: x.count - hop, by: hop).filter { i in
    x[i..<(i + hop)].reduce(Float(0)) { $0 + $1 * $1 } / Float(hop) > 1e-4
  }
  guard let first = loud.first, let last = loud.last else { fatalError("no speech in fixture") }
  return (first, last + hop)
}

let threshold: Float = 0.15
let names = vowels.map { $0 + "-152" } + ["japanese"]
var opening: [Bool: [Double]] = [false: [], true: []]
var closing: [Bool: [Double]] = [false: [], true: []]
var shape: [String: (open: Float, round: Float, width: Float)] = [:]
var closedMax: [Bool: Float] = [false: 0, true: 0]
var closedCount = 0

for name in names {
  let signal = padded(try load(name))
  let span = speechSpan(signal)
  for assisted in [false, true] {
    let label = "\(name) \(assisted ? "v0.4" : "v0.3")"
    let ticks = run(signal, assisted: assisted)
    let inside = ticks.filter { $0.time > span.onset && $0.time <= span.offset }
    let ms = { (samples: Int) in Double(samples) * 1000 / Double(rate) }
    check(
      !ticks.contains { $0.time <= span.onset && $0.open > threshold },
      "\(label): no opening before speech")
    if let first = ticks.first(where: { $0.time > span.onset && $0.open > threshold }) {
      opening[assisted]!.append(ms(first.time - span.onset))
    } else {
      check(false, "\(label): never opens")
    }
    // Closure is the first closed tick after which the mouth stays closed.
    let lastOpen = ticks.lastIndex { $0.open > threshold } ?? -1
    let after = ticks.indices.first { $0 > lastOpen && ticks[$0].time > span.offset }
    if let after {
      closing[assisted]!.append(ms(ticks[after].time - span.offset))
      check(ms(ticks[after].time - span.offset) <= 500, "\(label): closes within 500 ms")
    } else {
      check(false, "\(label): stays open")
    }
    check(!ticks.contains { $0.corner != 0 || $0.smile != 0 }, "\(label): voice only, no corners or smile")
    shape[label] = (mean(inside.map(\.open)), mean(inside.map(\.round)), mean(inside.map(\.width)))
    let s = shape[label]!
    print(
      "\(label): speech ticks \(inside.count), with estimate \(inside.filter(\.shaped).count), "
        + "mean open \(f(s.open)) round \(f(s.round)) width \(f(s.width))")

    let closed = run(signal, assisted: assisted, face: .closedLips)
    closedMax[assisted] = max(closedMax[assisted]!, closed.map(\.open).max() ?? 0)
    if assisted { closedCount += closed.count }
  }
}

for assisted in [false, true] {
  let label = assisted ? "v0.4" : "v0.3"
  print(
    String(
      format: "%@ latency ms: opening p50 %.1f p95 %.1f (n=%d), closure p50 %.1f p95 %.1f (n=%d)",
      label, percentile(opening[assisted]!, 0.5), percentile(opening[assisted]!, 0.95),
      opening[assisted]!.count, percentile(closing[assisted]!, 0.5),
      percentile(closing[assisted]!, 0.95), closing[assisted]!.count))
}

// Lip contrast, voice only: rounded O and U against spread I.
for version in ["v0.3", "v0.4"] {
  let i = shape["I-152 " + version]!, o = shape["O-152 " + version]!, u = shape["U-152 " + version]!
  let round = (o.round + u.round) / 2 - i.round
  let width = i.width - (o.width + u.width) / 2
  print("\(version) contrast: round(O,U)-round(I) \(f(round)), width(I)-width(O,U) \(f(width))")
  if version == "v0.3" {
    check(round == 0 && width == 0, "v0.3 has no voice-only lip shape")
  } else {
    check(round > 0, "O and U are rounder than I")
    check(width > 0, "I is wider than O and U")
  }
}

print("clear closed lips: max open v0.3 \(f(closedMax[false]!)) v0.4 \(f(closedMax[true]!)) (ticks \(closedCount) each)")
for assisted in [false, true] {
  check(closedMax[assisted]! <= 0.01, "closed face lips stay closed (\(assisted ? "v0.4" : "v0.3"))")
}

// Silence: digital zero matches the calibration; faint deterministic noise (about -65 dBFS)
// does not, so its count is a comparison only.
var seed: UInt32 = 1
let noise = (0..<(rate * 5)).map { _ -> Float in
  seed = seed &* 1_664_525 &+ 1_013_904_223
  return (Float(seed >> 16) / 32768 - 1) * 0.001
}
for (name, signal) in [("zero", [Float](repeating: 0, count: rate * 5)), ("noise", noise)] {
  let results = [false, true].map { run(signal, assisted: $0) }
  let opened = results.map { $0.filter { $0.open > threshold }.count }
  print("silence \(name): false openings v0.3 \(opened[0]) v0.4 \(opened[1]) of \(results[0].count) ticks")
  if name == "zero" { check(opened == [0, 0], "digital silence never opens") }
  check(opened[1] <= opened[0], "\(name): the estimate adds no false opening")
}

for assisted in [false, true] {
  print(
    String(
      format: "%@ inference+pose wall ms (this machine, not asserted): p50 %.3f p95 %.3f (n=%d)",
      assisted ? "v0.4" : "v0.3", percentile(cost[assisted]!, 0.5), percentile(cost[assisted]!, 0.95),
      cost[assisted]!.count))
}

if failures > 0 {
  print("\(failures) of \(checks) checks failed")
  exit(1)
}
print("PASS: \(checks) checks — synthetic speech comparison")
