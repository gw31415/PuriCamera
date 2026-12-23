@testable import PuriCamera
import AVFoundation
import CoreMedia
import Foundation
import os

// Synthetic-data checks for the v0.3 audio path. Only temporary files, no microphone or network.
var failures = 0, checks = 0
func check(_ ok: Bool, _ name: String) {
  checks += 1
  if !ok {
    failures += 1
    print("FAIL:", name)
  }
}
func finish() -> Never {
  print(failures == 0 ? "PASS: \(checks) checks" : "FAILED: \(failures) of \(checks) checks")
  exit(failures == 0 ? 0 : 1)
}

enum Synth {
  static let rate = 16000.0
  static let vowels: [(name: String, f0: Float, formants: [(Float, Float)])] = [
    ("A", 120, [(730, 60), (1090, 80), (2440, 120)]),
    ("I", 135, [(270, 60), (2290, 100), (3010, 150)]),
    ("U", 125, [(300, 60), (870, 80), (2240, 120)]),
    ("E", 130, [(530, 60), (1840, 100), (2480, 120)]),
    ("O", 115, [(450, 60), (800, 80), (2830, 120)]),
  ]
  struct Random {
    var state: UInt64
    mutating func next() -> Float {
      state ^= state << 13
      state ^= state >> 7
      state ^= state << 17
      return Float(Int64(bitPattern: state >> 12)) / Float(Int64.max >> 11) * 2 - 1
    }
  }
  static func rms(_ x: [Float]) -> Float { sqrt(x.reduce(Float.zero) { $0 + $1 * $1 } / Float(x.count)) }
  /// Constant-peak band-pass: a vocal-tract resonator.
  struct Resonator {
    let b0, a1, a2: Float
    var s1: Float = 0, s2: Float = 0
    init(_ f: Float, _ bw: Float) {
      let w = 2 * Float.pi * f / Float(rate), alpha = sin(w) / (2 * f / bw)
      b0 = alpha / (1 + alpha)
      a1 = -2 * cos(w) / (1 + alpha)
      a2 = (1 - alpha) / (1 + alpha)
    }
    mutating func process(_ x: Float) -> Float {
      let y = b0 * x + s1
      s1 = -a1 * y + s2
      s2 = -a2 * y
      return y
    }
  }
  /// Glottal pulse train through three formants with ±3 % pitch drift, plus white noise.
  static func vowel(
    _ name: String, seconds: Double, db: Float, pitch: Float? = nil, floorDb: Float = -70,
    seed: UInt64 = 1, drift: Float = 0.03
  ) -> [Float] {
    let v = vowels.first { $0.name == name }!
    let f0 = pitch ?? v.f0
    let n = Int(seconds * rate)
    var random = Random(state: seed)
    var filters = v.formants.map { Resonator($0.0, $0.1) }
    let gains: [Float] = [1, 0.5, 0.25]
    // Glottal pulse with a 0.5 ms rise and exponential fall (gamma-like, as in the LF model).
    let tau = 0.0005
    var phase = 0.0, age = tau
    var out = [Float](repeating: 0, count: n)
    for i in 0..<n {
      phase += Double(f0 * (1 + drift * sin(2 * .pi * Float(i) / Float(n)))) / rate
      age += 1 / rate
      if phase >= 1 {
        phase -= 1
        age = 0
      }
      let t = Float(age / tau)
      let x = t * exp(1 - t)
      for k in filters.indices { out[i] += gains[k] * filters[k].process(x) }
    }
    // Uniform samples in ±σ have RMS σ/√3, so scale to the requested RMS.
    let gain = pow(10, db / 20) / max(1e-9, rms(out)), sigma = pow(10, floorDb / 20) * sqrt(3)
    for i in 0..<n { out[i] = out[i] * gain + random.next() * sigma }
    return out
  }
  static func noise(seconds: Double, db: Float, seed: UInt64 = 7) -> [Float] {
    var random = Random(state: seed)
    let sigma = pow(10, db / 20) * sqrt(3)
    return (0..<Int(seconds * rate)).map { _ in random.next() * sigma }
  }
  static func clipped(_ x: [Float]) -> [Float] { x.map { min(1, max(-1, $0 * 1.5)) } }
  /// Keeps relative levels but stays below full scale.
  static func headroom(_ x: [Float]) -> [Float] {
    let peak = x.map { abs($0) }.max() ?? 1
    return peak > 0.9 ? x.map { $0 * 0.9 / peak } : x
  }
}

struct Scratch: @unchecked Sendable {
  let buffer: UnsafeMutableBufferPointer<Float>
}
func pull(_ ring: inout AudioSampleRing, into out: inout [Float], now: Double) -> (center: Double, gap: Bool)? {
  out.withUnsafeMutableBufferPointer { ring.pull(into: $0, now: now) }
}
func pull(_ lock: OSAllocatedUnfairLock<AudioSampleRing>, into out: inout [Float], now: Double) -> (center: Double, gap: Bool)? {
  out.withUnsafeMutableBufferPointer { buffer in
    let scratch = Scratch(buffer: buffer)
    return lock.withLock { $0.pull(into: scratch.buffer, now: now) }
  }
}
let extractor = AudioFeatureExtractor()!
func measure(_ x: [Float], _ e: AudioFeatureExtractor = extractor) -> [VoiceFrame] {
  stride(from: 0, through: x.count - AudioAnalysis.window, by: AudioAnalysis.hop).map { start in
    x.withUnsafeBufferPointer { e.measure($0.baseAddress! + start) }
  }.compactMap { $0 }
}
func analyse(_ x: [Float], _ e: AudioFeatureExtractor = extractor) -> [AudioFeatureFrame] {
  measure(x, e).map { e.features($0) }
}
func values(_ key: String, _ frames: [AudioFeatureFrame]) -> [Float] {
  frames.compactMap { $0.values[key] }
}
func mean(_ x: [Float]) -> Float { x.isEmpty ? .nan : x.reduce(Float.zero, +) / Float(x.count) }
func near(_ a: Float, _ b: Float, _ tolerance: Float) -> Bool { abs(a - b) <= tolerance }
func slice(_ f: [AudioFeatureFrame], _ fromMs: Int, _ toMs: Int) -> [AudioFeatureFrame] {
  f.enumerated().filter { $0.offset * 10 >= fromMs && $0.offset * 10 <= toMs }.map(\.element)
}

// MARK: Measurement

do {
  let silent = analyse(Synth.noise(seconds: 0.5, db: -60))
  check(silent.allSatisfy { $0.values[AudioChannel.pitch] == nil }, "silence has no pitch")
  check(values(AudioChannel.level, silent).allSatisfy { $0 == 0 }, "silence level is 0")
  for f0: Float in [70, 100, 150, 220, 330, 450] {
    // The first windows contain the onset transient of the synthesised source.
    let pitches = measure(Synth.vowel("A", seconds: 0.25, db: -20, pitch: f0, drift: 0)).dropFirst(3).compactMap(\.pitch)
    let error = mean(pitches.map { abs($0 / f0 - 1) })
    check(pitches.count >= 10 && error < 0.005, "YIN \(f0) Hz: \(pitches.count) voiced, error \(error)")
  }
  let drifting = measure(Synth.vowel("E", seconds: 0.4, db: -20, pitch: 180)).compactMap(\.pitch)
  check(drifting.count >= 20 && drifting.allSatisfy { abs($0 / 180 - 1) < 0.035 }, "YIN follows a ±3 % pitch drift")
  let noise = measure(Synth.noise(seconds: 0.4, db: -20))
  check(noise.filter { $0.pitch != nil }.count <= noise.count / 20, "noise is unvoiced")
  check(measure(Synth.clipped(Synth.vowel("A", seconds: 0.2, db: -4))).allSatisfy(\.clipped), "clipping is detected")
  check(measure(Synth.vowel("A", seconds: 0.2, db: -20)).allSatisfy { !$0.clipped }, "headroom is not clipping")
  var broken = [Float](repeating: .nan, count: AudioAnalysis.window)
  check(broken.withUnsafeBufferPointer { extractor.measure($0.baseAddress!) } == nil, "NaN window is rejected")
  check(extractor.features(nil) == .missing, "missing frame is explicit")
  broken[10] = 5
  broken[0] = .infinity
  check(broken.withUnsafeBufferPointer { extractor.measure($0.baseAddress!) } == nil, "infinite sample is rejected")
  broken = [Float](repeating: 0, count: AudioAnalysis.window)
  check(broken.withUnsafeBufferPointer { extractor.measure($0.baseAddress!) } != nil, "digital silence is measured")
}

// MARK: Calibration with held-out takes

func learningTakes() -> [[VoiceFrame]] {
  var takes: [[VoiceFrame]] = (0..<3).map { measure(Synth.noise(seconds: 0.6, db: -50, seed: UInt64(300 + $0))) }
  for v in Synth.vowels {
    for rep in 0..<3 {
      let take = Synth.vowel(v.name, seconds: 0.6, db: -22, pitch: v.f0 * [1.04, 0.96, 1][rep], seed: UInt64(400 + takes.count))
      takes.append(measure(take))
    }
  }
  return takes
}
let profile: VoiceProfile
do {
  let takes = learningTakes()
  let own = (1...5).map { i in
    VoiceStatistics(takes[i * 3 + 1])!.distance(VoiceStatistics(takes[i * 3])!.mean)
  }
  let cross = (1...5).map { i in
    (1...5).filter { $0 != i }.map { k in VoiceStatistics(takes[k * 3])!.distance(VoiceStatistics(takes[i * 3])!.mean) }.min()!
  }
  print("MFCC distance between repetitions \(own.map { String(format: "%.1f", $0) }.joined(separator: " ")), nearest other vowel \(cross.map { String(format: "%.1f", $0) }.joined(separator: " "))")
  check(own.allSatisfy { $0 < 1 } && cross.allSatisfy { $0 > 3 }, "vowel classes are separated in MFCC space")
  switch VoiceProfile.build(takes) {
  case .success(let p): profile = p
  case .failure(let issue):
    print("build failed:", issue.message)
    finish()
  }
  check(near(profile.reference, -22, 1.5), "reference level \(profile.reference) dB")
  check(near(profile.fundamental ?? 0, 125, 1), "reference F0 \(profile.fundamental ?? 0) Hz")
}

// A saved per-mic profile must drive actual mouth outputs on held-out vowels.
do {
  var data: Data?
  let store = VoiceProfileStore(storage: .init(load: { data }, save: { data = $0; return true }))
  let key = "iOS:test-input"
  store.save(profile, for: key)
  let e = AudioFeatureExtractor()!
  e.setProfile(store.profile(for: key))
  let engine = Inference(defaults: nil, constrained: { false })
  engine.options.voiceShape.enabled = true
  let id = UUID()
  var t: Int64 = 1_000_000
  for v in Synth.vowels {
    let frames = analyse(Synth.vowel(v.name, seconds: 0.5, db: -26, pitch: v.f0 * 1.04, seed: 982), e)
    var applied = 0
    for f in frames {
      t += 10_000
      var input = InputFrame(sessionID: id, epoch: 1, sequence: UInt64(t), captureTime: t,
        duration: 10_000, faceTime: nil, values: f.values, confidence: f.values.mapValues { _ in f.confidence },
        audioEpoch: 1, audioSource: "iphone")
      input.values[InferenceChannel.audioAge] = 0.03
      Microphone.inferLive(&input, using: engine)
      if input.values[InferenceChannel.mouthOpen] != nil { applied += 1 }
    }
    check(applied > frames.count / 2, "saved mic profile drives \(v.name): \(applied)/\(frames.count)")
  }
}

// MARK: Features with the profile

do {
  let e = AudioFeatureExtractor()!
  e.setProfile(profile)
  var correct = 0, total = 0, confident: Float = 0
  for (n, v) in Synth.vowels.enumerated() {
    let f = analyse(Synth.vowel(v.name, seconds: 0.5, db: -22 - Float(n % 2) * 6, pitch: v.f0 * 1.06, seed: UInt64(900 + n)), e)
    let voiced = f.filter { $0.values[AudioChannel.speech]! > 0.5 }
    for frame in voiced {
      let keys = AudioChannel.vowels.map { ($0, frame.values[$0] ?? 0) }
      let best = keys.max { $0.1 < $1.1 }!
      total += 1
      if best.0 == "audio." + v.name { correct += 1 }
      confident += best.1
    }
    for key in AudioChannel.all {
      let x = values(key, voiced)
      let bounded = key == AudioChannel.pitch ? x.allSatisfy { $0 > 50 && $0 < 600 } : x.allSatisfy { $0 >= 0 && $0 <= 1 }
      check(bounded, "\(v.name) \(key) in range")
    }
    check(values(AudioChannel.unknown, voiced).allSatisfy { $0 >= 0 && $0 < 1 }, "unknown in range")
    let pitches = values(AudioChannel.pitch, voiced)
    check(near(mean(pitches), v.f0 * 1.06, v.f0 * 0.03), "\(v.name) pitch \(mean(pitches)) Hz")
  }
  print("held-out vowel accuracy \(correct)/\(total), mean confidence \(confident / Float(total))")
  check(total > 200 && correct >= total * 95 / 100, "held-out vowels are recognised")

  let quiet = slice(analyse(Synth.noise(seconds: 0.6, db: -55), e), 350, 600)
  check(mean(values(AudioChannel.silence, quiet)) > 0.9, "silence after speech")
  check(mean(values(AudioChannel.speech, quiet)) < 0.1, "no speech in silence")
  check(values(AudioChannel.closure, quiet).allSatisfy { $0 < 0.05 }, "no closure in silence")
  check(values(AudioChannel.unknown, quiet).allSatisfy { $0 < 0.1 }, "silence is not unknown")
  check(values(AudioChannel.pitch, quiet).isEmpty, "no pitch in silence")

  let room = slice(analyse(Synth.noise(seconds: 0.5, db: -35, seed: 21), e), 100, 500)
  check(mean(values(AudioChannel.speech, room)) < 0.1, "louder steady background matches learned silence")
  let hiss = slice(analyse(Synth.noise(seconds: 0.4, db: -25), e), 100, 400)
  check(mean(values(AudioChannel.speech, hiss)) > 0.9, "unvoiced noise is speech")
  check(mean(values(AudioChannel.unknown, hiss)) > 0.9, "unvoiced noise is unknown")
  check(hiss.allSatisfy { $0.values[AudioChannel.pitch] == nil }, "unvoiced noise has no pitch")
  check(AudioChannel.vowels.allSatisfy { values($0, hiss).allSatisfy { $0 < 0.1 } }, "noise is no vowel")

  for (ratio, expected): (Float, Float) in [(1.0, 0.5), (1.25, 0.822), (0.8, 0.18)] {
    let intonation = values(AudioChannel.intonation, analyse(Synth.vowel("A", seconds: 0.5, db: -22, pitch: 125 * ratio, seed: 77), e))
    check(near(mean(intonation), Float(expected), 0.05), "intonation ×\(ratio) = \(mean(intonation))")
  }
  let same = slice(analyse(Synth.vowel("E", seconds: 0.3, db: -22, seed: 3), e), 100, 300)
  check(near(mean(values(AudioChannel.level, same)), Float(25) / 34, 0.05), "level at the reference is \((25.0 / 34))")
  let softer = slice(analyse(Synth.vowel("E", seconds: 0.3, db: -34, seed: 3), e), 100, 300)
  check(mean(values(AudioChannel.level, softer)) < 0.5, "softer speech has a lower level")

  // Closure: a short low-energy interval inside an utterance, then real silence.
  let gap = Synth.vowel("A", seconds: 0.2, db: -22, seed: 4) + Synth.noise(seconds: 0.14, db: -50, seed: 5)
    + Synth.vowel("A", seconds: 0.2, db: -22, seed: 6) + Synth.noise(seconds: 0.6, db: -50, seed: 8)
  let g = analyse(gap, e)
  let inside = slice(g, 200, 300)
  check(inside.count == 11, "closure window count \(inside.count)")
  check(inside.allSatisfy { $0.values[AudioChannel.closure]! > 0.7 }, "closure inside the gap")
  check(inside.allSatisfy { $0.values[AudioChannel.speech]! > 0.9 }, "speech bridges the gap")
  check(inside.allSatisfy { $0.values[AudioChannel.open]! < 0.3 }, "mouth closes in the gap")
  let bridge = slice(g, 560, 750)
  check(bridge.count == 20 && bridge.allSatisfy { $0.values[AudioChannel.speech]! > 0.5 }, "hangover keeps speech about 220 ms")
  let after = slice(g, 850, 1100)
  check(!after.isEmpty && after.allSatisfy { $0.values[AudioChannel.silence]! > 0.9 }, "long silence follows")
  check(after.allSatisfy { $0.values[AudioChannel.closure]! < 0.1 }, "no closure in long silence")
  check(after.allSatisfy { $0.values[AudioChannel.unknown]! < 0.1 }, "long silence is not unknown")
}

// MARK: Onset and background with a known reference

do {
  let e = AudioFeatureExtractor()!
  e.setProfile(profile)
  let onset = analyse(Synth.vowel("O", seconds: 0.6, db: -25, seed: 17), e)
  check(values(AudioChannel.speech, onset).allSatisfy { $0 > 0.9 }, "immediate speech with a known reference is not suppressed")
  e.setProfile(profile)
  let soft = analyse(Synth.vowel("A", seconds: 0.4, db: -36, seed: 18), e)
  check(mean(values(AudioChannel.speech, soft)) > 0.9, "voiced start above learned silence is speech")
  e.setProfile(profile)
  let room = analyse(Synth.noise(seconds: 0.6, db: -36, seed: 19), e)
  check(values(AudioChannel.speech, slice(room, 100, 600)).allSatisfy { $0 < 0.1 }, "unvoiced floor above learned silence is background")
  e.setProfile(profile)
  let learned = analyse(Synth.noise(seconds: 0.6, db: -50, seed: 20), e)
  check(values(AudioChannel.speech, learned).allSatisfy { $0 < 0.1 }, "learned silence is background")
}

// MARK: Without a profile

do {
  let e = AudioFeatureExtractor()!
  let f = slice(analyse(Synth.noise(seconds: 0.3, db: -60, seed: 10) + Synth.vowel("I", seconds: 0.5, db: -30, pitch: 200, seed: 11), e), 500, 800)
  check(mean(values(AudioChannel.speech, f)) > 0.9, "uncalibrated speech")
  check(mean(values(AudioChannel.unknown, f)) > 0.9, "uncalibrated speech is unknown")
  check(AudioChannel.vowels.allSatisfy { values($0, f).isEmpty }, "no vowels without learning")
  check(near(mean(values(AudioChannel.pitch, f)), 200, 5), "pitch without learning")
  check(near(mean(values(AudioChannel.intonation, f)), 0.5, 0.2), "intonation adapts")
  check(mean(values(AudioChannel.level, f)) > 0.1, "level without learning")

  // A noisy room raises the floor; speech must be found relative to it within 100 ms.
  e.reset()  // the preceding vowel's intended hangover is not part of this case
  let loud = analyse(Synth.noise(seconds: 0.5, db: -45, seed: 12) + Synth.vowel("A", seconds: 0.4, db: -20, seed: 13), e)
  check(mean(values(AudioChannel.speech, slice(loud, 100, 500))) < 0.1, "noise floor is learned")
  check(mean(values(AudioChannel.speech, slice(loud, 600, 900))) > 0.9, "speech above the learned floor")
  // Sustained speech does not raise the floor once the first second has passed.
  let sustained = analyse(Synth.noise(seconds: 1.2, db: -60, seed: 15) + Synth.vowel("O", seconds: 0.9, db: -25, seed: 16), e)
  check(values(AudioChannel.speech, slice(sustained, 1300, 2100)).allSatisfy { $0 > 0.8 }, "sustained vowel stays speech")
  // Limitation: without learned silence, a steady level at the very start is taken as background.
  let onset = analyse(Synth.vowel("O", seconds: 0.6, db: -25, seed: 17), AudioFeatureExtractor()!)
  check(mean(values(AudioChannel.speech, slice(onset, 100, 400))) < 0.2, "steady onset without learning is background")
  e.reset()
  check(values(AudioChannel.speech, analyse(Synth.noise(seconds: 0.4, db: -60, seed: 14), e)).allSatisfy { $0 < 0.1 }, "reset clears the hangover")
}

// MARK: Quality checks reject bad learning data

do {
  func fails(_ takes: [[VoiceFrame]], _ issue: CalibrationIssue, _ name: String) {
    if case .failure(let got) = VoiceProfile.build(takes) { check(got == issue, "\(name): \(got.message)") } else { check(false, "\(name): accepted") }
  }
  func replace(_ takes: [[VoiceFrame]], _ i: Int, _ frames: [VoiceFrame]) -> [[VoiceFrame]] {
    var t = takes
    t[i] = frames
    return t
  }
  if case .success = VoiceProfile.build(learningTakes()) { check(true, "valid data accepted") } else { check(false, "valid data rejected") }
  var silent = learningTakes()
  let zeros = measure([Float](repeating: 0, count: 16000))
  for i in 0..<3 { silent[i] = zeros }
  if case .failure(let error) = VoiceProfile.build(silent) {
    check(false, "digital silence rejected: \(error)")
  } else { check(true, "digital silence accepted") }
  fails(replace(silent, 3, zeros), .quiet(3), "only the first vowel requires speech")
  fails(Array(learningTakes().dropLast()), .count(17), "missing take")
  fails(replace(learningTakes(), 4, Array(measure(Synth.vowel("I", seconds: 0.3, db: -22, seed: 31)).prefix(20))), .short(4), "short take")
  fails(replace(learningTakes(), 6, measure(Synth.clipped(Synth.vowel("U", seconds: 0.6, db: -4)))), .clipped(6), "clipped take")
  var loud = learningTakes()
  for i in 0..<3 { loud[i] = measure(Synth.noise(seconds: 0.6, db: -30, seed: UInt64(320 + i))) }
  fails(loud, .loudSilence, "loud silence")
  fails(replace(learningTakes(), 1, measure(Synth.noise(seconds: 0.6, db: -40, seed: 33))), .unevenSilence(1), "uneven silence")
  fails(replace(learningTakes(), 9, measure(Synth.vowel("E", seconds: 0.6, db: -50, seed: 34))), .quiet(9), "quiet vowel")
  fails(replace(learningTakes(), 7, measure(Synth.noise(seconds: 0.6, db: -22, seed: 35))), .unvoiced(7), "unvoiced take")
  var fading = [Float]()
  for step in 0..<6 { fading += Synth.vowel("U", seconds: 0.1, db: -34 + Float(step) * 5, seed: UInt64(360 + step)) }
  fails(replace(learningTakes(), 8, measure(Synth.headroom(fading))), .unsteady(8), "unsteady take")
  fails(replace(learningTakes(), 5, measure(Synth.vowel("E", seconds: 0.6, db: -22, pitch: 135, seed: 36))), .mixed(5), "mislabeled take")
  var invalid = measure(Synth.vowel("O", seconds: 0.6, db: -22, seed: 37))
  invalid[5] = VoiceFrame(db: -22, pitch: nil, coefficients: [Float](repeating: .nan, count: 12), clipped: false)
  fails(replace(learningTakes(), 15, invalid), .invalid(15), "invalid frame")
}

// MARK: Learning session and store

do {
  let c = VoiceCalibration()
  let frame = learningTakes()[0][0]
  check(!c.ingest(frame), "ingest outside a take is ignored")
  check(c.label == "無音" && c.repetition == 1, "starts with silence")
  c.beginTake()
  for i in 0..<VoiceCalibration.recorded {
    c.ingest(frame)
    if i == 20 { check(c.progress > 0.3 && c.progress < 0.4, "progress \(c.progress)") }
  }
  check(c.takes.count == 1 && c.takes[0].count == VoiceCalibration.recorded - 2 * VoiceCalibration.trim, "take is trimmed")
  check(c.label == "無音" && c.repetition == 2, "second repetition")
  c.beginTake()
  for _ in 0..<VoiceCalibration.recorded {
    c.ingest(VoiceFrame(db: 0, pitch: nil, coefficients: [Float](repeating: .nan, count: 12), clipped: false))
  }
  check(c.takes.count == 1 && c.progress == 0 && c.recording, "invalid frames do not count")
  c.cancel()
  check(c.takes.isEmpty && !c.recording && !c.complete, "cancel discards takes")

  let detector = VoiceCalibration()
  let samples = learningTakes()
  func supply(_ take: Int) {
    detector.beginTake()
    for i in 0..<60 { detector.ingest(samples[take][min(i, samples[take].count - 1)]) }
  }
  let noisy = VoiceFrame(db: -37, pitch: nil, coefficients: frame.coefficients, clipped: false)
  supply(0)
  detector.beginTake()
  for _ in 0..<60 { detector.ingest(noisy) }
  supply(2)
  check(detector.index == 1 && detector.takes.count == 3, "retry just the noisy middle take")
  let retained = detector.takes[2]
  supply(1)
  check(detector.index == 3 && detector.takes[2] == retained, "preserve later quiet take")
  detector.beginTake()
  for _ in 0..<90 { detector.ingest(frame) }
  check(detector.progress == 0 && detector.index == 3, "ignore quiet lead-in")
  for f in samples[3].prefix(50) { detector.ingest(f) }
  detector.ingest(frame)
  check(detector.index == 4 && detector.needsPause, "accept trimmed vowel at speech endpoint")
  for _ in 0..<100 { detector.observePause(samples[3][10]) }
  check(detector.needsPause, "held vowel cannot start next take")
  for _ in 0..<15 { detector.observePause(frame) }
  check(!detector.needsPause, "brief pause arms next take")
  detector.beginTake()
  for f in samples[4].prefix(20) { detector.ingest(f) }
  detector.ingest(frame)
  check(detector.index == 4 && detector.progress == 0, "drop a short burst")
  supply(4)
  supply(5)
  check(detector.index == 6, "advance after three usable vowels")

  let session = VoiceCalibration()
  let recorded = learningTakes()
  for index in 0..<VoiceProfile.takes {
    check(session.label == VoiceProfile.labels[index / 3] && session.repetition == index % 3 + 1, "session order \(index)")
    session.beginTake()
    for i in 0..<VoiceCalibration.recorded { session.ingest(recorded[index][min(i, recorded[index].count - 1)]) }
  }
  check(session.complete, "session completes after 18 takes")
  if case .success(let p) = session.finish() { check(p.classes.count == 6, "session builds a profile") } else { check(false, "session build") }

  var data: Data?
  let store = VoiceProfileStore(storage: .init(load: { data }, save: { data = $0; return true }))
  check(store.profile(for: "mic") == nil, "empty store")
  store.save(profile, for: "mic")
  check(store.profile(for: "mic") == profile && store.profile(for: "other") == nil, "store is per mic")
  store.save(VoiceProfile(classes: []), for: "bad")
  check(store.profile(for: "bad") == nil, "invalid statistics are not applied")
  store.save(profile, for: "")
  check(store.profile(for: "") == nil, "unnamed input is not stored")
  for i in 0..<12 { store.save(profile, for: "mic\(i)") }
  check(store.profile(for: "mic") != nil && (0..<12).allSatisfy { store.profile(for: "mic\($0)") != nil },
    "adding inputs keeps every other profile")
  var mirrorData: Data?
  let mirror = VoiceProfileStore(storage: .init(load: { mirrorData }, save: { mirrorData = $0; return true }))
  check(mirror.merge(store.snapshot(), removing: []) && mirror.profile(for: "mic3") == profile,
    "sync imports per-input statistics")
  check(mirror.merge([:], removing: [store.identifier("mic3")!])
    && mirror.profile(for: "mic3") == nil && mirror.profile(for: "mic4") == profile,
    "sync removes only the deleted input")
  store.remove(for: "mic3")
  check(store.profile(for: "mic3") == nil && store.profile(for: "mic4") != nil, "remove is per mic")
  store.reset()
  check(store.profile(for: "mic11") == nil, "reset deletes statistics")
}

// MARK: Pending candidate and previous generation

do {
  let older = VoiceProfile(classes: Array(profile.classes.reversed()))
  var data: Data?
  var writable = true
  let store = VoiceProfileStore(storage: .init(load: { data }, save: {
    guard writable else { return false }
    data = $0
    return true
  }))
  store.save(older, for: "mic")
  store.save(older, for: "mic")
  store.restore(for: "mic")
  store.save(profile, for: "other")

  let pending = VoiceCandidate(input: "mic", profile: profile, before: store.profile(for: "mic"))
  let frame = measure(Synth.vowel("A", seconds: 0.1, db: -22)).last!
  let compared = pending.compare(frame.coefficients)
  check(compared.after == profile.classify(frame.coefficients).probabilities
    && compared.before == older.classify(frame.coefficients).probabilities, "comparison uses both profiles")
  check(VoiceCandidate(input: "new", profile: profile, before: nil).compare(frame.coefficients).before == nil,
    "no before values for an unlearned mic")
  check(store.profile(for: "mic") == older && !store.canRestore(for: "mic"), "candidate alone saves nothing")
  check(!pending.accept(UUID(), input: "mic", into: store), "stale decision is refused")
  check(!pending.accept(pending.id, input: "other", into: store), "another mic is refused")
  check(store.profile(for: "mic") == older && store.profile(for: "other") == profile, "refusals change nothing")
  check(pending.accept(pending.id, input: "mic", into: store) && store.profile(for: "mic") == profile, "accept saves")
  check(store.canRestore(for: "mic") && store.canRestore(for: "other"), "both mics have undo")
  writable = false
  let snapshot = data
  check(!store.save(older, for: "mic") && !store.restore(for: "mic")
    && !store.remove(for: "mic") && !store.reset() && data == snapshot, "write failures preserve both generations")
  writable = true
  check(store.restore(for: "mic") && store.profile(for: "mic") == older, "restore previous")
  check(!store.restore(for: "mic") && store.profile(for: "other") == profile, "one generation only")

  store.save(profile, for: "new")
  check(store.restore(for: "new") && store.profile(for: "new") == nil, "restore to initially empty")
  store.save(profile, for: "mic")
  store.save(older, for: "mic")
  check(store.restore(for: "mic") && store.profile(for: "mic") == profile, "keeps the latest previous generation")
  store.save(older, for: "mic")
  store.remove(for: "mic")
  check(store.profile(for: "mic") == nil && !store.canRestore(for: "mic") && !store.restore(for: "mic"),
    "delete removes both generations")
  store.save(profile, for: "mic")
  store.reset()
  check(!store.canRestore(for: "mic") && store.profile(for: "other") == nil, "reset removes both generations")

  data = Data("{".utf8)
  check(!store.save(profile, for: "mic") && !store.canRestore(for: "mic")
    && !store.remove(for: "mic") && data == Data("{".utf8), "damaged data is not overwritten")
  check(store.reset() && store.save(profile, for: "mic"), "explicit full reset recovers damaged storage")
}

do {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("voice.json")
  func reload() -> VoiceProfileStore { VoiceProfileStore(storage: .file(url)) }
  let mic = "../private-device-id"
  let older = VoiceProfile(classes: Array(profile.classes.reversed()))
  check(reload().save(older, for: mic) && reload().save(profile, for: mic)
    && reload().save(profile, for: "other"), "save across reloads")
  let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
  let contents = try String(contentsOf: url, encoding: .utf8)
  check(values.isExcludedFromBackup == true && !contents.contains("private-device-id"), "local statistics only")
  check(reload().profile(for: mic) == profile && reload().restore(for: mic)
    && reload().profile(for: mic) == older && !reload().canRestore(for: mic), "durable undo")
  check(reload().save(profile, for: mic) && reload().remove(for: mic)
    && reload().profile(for: mic) == nil && !reload().canRestore(for: mic)
    && reload().profile(for: "other") == profile && reload().canRestore(for: "other"), "durable per-input deletion")
  check(reload().reset() && reload().profile(for: "other") == nil
    && !reload().canRestore(for: "other"), "durable full deletion")
  check(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["voice.json"], "no recovery file")
  check(!VoiceProfileStore(storage: .file(dir)).save(profile, for: mic), "read error is not absence")
} catch {
  check(false, "temporary voice store: \(error)")
}

// MARK: Ring buffer

do {
  var ring = AudioSampleRing(capacity: 1600)
  var out = [Float](repeating: -1, count: AudioAnalysis.window)
  let block = (0..<320).map { Float($0) }
  let t0 = 100.0
  check(pull(&ring, into: &out, now: t0) == nil, "empty ring")
  block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 320, time: t0) }
  check(pull(&ring, into: &out, now: t0 + 0.02) == nil, "partial window")
  block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 320, time: t0 + 0.02) }
  let first = pull(&ring, into: &out, now: t0 + 0.02)!
  check(near(Float(first.center - t0), 0.02, 0.0005), "centre is the window middle")
  check(out == block + block, "samples in order")
  check(ring.available == 480, "one window consumed per pull")
  for i in 0..<6 {
    let b = (0..<320).map { _ in Float(i) }
    b.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 320, time: t0 + 0.04 + Double(i) * 0.02) }
  }
  // 2400 unread samples into 1600: only the newest window survives, reported once.
  let pulled = pull(&ring, into: &out, now: t0 + 0.16)
  check(pulled?.gap == true && out.first == 4 && pulled?.center == t0 + 0.14, "overflow keeps the newest window and reports a gap")
  block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 320, time: t0 + 0.16) }
  check(pull(&ring, into: &out, now: t0 + 0.18)?.gap == false, "gap reported once")
  ring.reset()
  check(ring.available == 0, "reset")
  // Everything older than the latency is discarded, never analysed late.
  block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 640, time: t0) }
  check(pull(&ring, into: &out, now: t0 + 1.0) == nil && ring.available == 0, "stale data is dropped")
  block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 640, time: t0 + 1.0) }
  let fresh = pull(&ring, into: &out, now: t0 + 1.04)
  check(fresh?.gap == true && fresh?.center == t0 + 1.02, "gap after a drop, then fresh data")
  // A late burst keeps only the newest window.
  for i in 0..<4 { block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 320, time: t0 + 1.05 + Double(i) * 0.02) } }
  let late = pull(&ring, into: &out, now: t0 + 1.14)
  check(late?.gap == true && near(Float(late!.center - t0), 1.11, 0.001), "late burst keeps the newest window only")
  check(ring.available == AudioAnalysis.window - AudioAnalysis.hop, "bounded remainder")
}

// MARK: Capture invariants and reasons

do {
  func wanted(
    demand: Bool = true, consent: Bool = true, permission: AudioPermission = .granted,
    held: Bool = false, input: Bool = true
  ) -> Bool {
    AudioCapture.wanted(demand: demand, consent: consent, permission: permission, held: held, input: input)
  }
  check(wanted(), "all conditions allow recording")
  for (name, w) in [
    ("no demand", wanted(demand: false)), ("no consent", wanted(consent: false)),
    ("undetermined", wanted(permission: .undetermined)), ("denied", wanted(permission: .denied)),
    ("held", wanted(held: true)), ("no input", wanted(input: false)),
  ] { check(!w, "\(name) forbids recording") }
  var meter = AudioCaptureState()
  meter.active = true
  meter.updateMeter([AudioChannel.level: 0.75, AudioChannel.speech: 0.5], at: 1)
  meter.expireMeter(at: 1.1)
  check(meter.level == 0.75 && meter.speech == 0.5, "live meters without learning")
  meter.updateMeter([AudioChannel.level: 0.25], at: 1.2)
  check(meter.level == 0.25 && meter.speech == 0, "refresh meters without retaining missing speech")
  meter.expireMeter(at: 1.5)
  check(meter.level == 0 && meter.speech == 0, "clear stalled meters")
  meter.updateMeter([AudioChannel.level: 1, AudioChannel.speech: 1], at: 2)
  meter.active = false
  meter.expireMeter(at: 2)
  check(meter.level == 0 && meter.speech == 0, "clear both meters immediately on stop")

  var learner = AudioCaptureState()
  learner.consent = true
  learner.permission = .granted
  check(!AudioCapture.canLearn(learner), "learning cannot start an inactive mic")
  learner.active = true
  check(AudioCapture.canLearn(learner), "learning runs on the active mic")
  learner.consent = false
  check(!AudioCapture.canLearn(learner), "learning needs consent")
  learner.testing = true
  check(AudioCapture.canLearn(learner), "testing lets an active granted mic learn without consent")
  learner.active = false
  check(!AudioCapture.canLearn(learner), "testing cannot learn on an inactive mic")
  // Otherwise fully usable, so only consent can hold it back.
  learner.active = true
  learner.input = AudioInput(id: "x", name: "内蔵マイク")
  check(AudioCapture.availability(learner, hold: nil) == (false, "この端末のマイクはオフです"), "testing never makes a usable mic available without consent")
  check(!learner.canPublishFeatures, "local-only test never publishes audio features")
  learner.consent = true
  check(AudioCapture.availability(learner, hold: nil) == (true, "内蔵マイクを使用できます"), "testing does not hide a consented mic")
  var s = AudioCaptureState()
  check(AudioCapture.availability(s, hold: nil) == (false, "この端末のマイクはオフです"), "reason: off")
  s.consent = true
  check(AudioCapture.availability(s, hold: nil).1 == "マイクの許可が未確認です", "reason: undetermined")
  s.permission = .denied
  check(AudioCapture.availability(s, hold: nil).1 == "マイクの許可がありません", "reason: denied")
  s.permission = .granted
  check(AudioCapture.availability(s, hold: nil).1 == "マイクが見つかりません", "reason: missing")
  check(AudioCapture.availability(s, hold: "通話などでマイクを中断されました").0 == false, "reason: held")
  s.input = AudioInput(id: "x", name: "内蔵マイク")
  check(AudioCapture.availability(s, hold: nil) == (true, "内蔵マイクを使用できます"), "reason: available")
}

// MARK: Device conversion path (synthetic buffers, no device)

#if os(macOS)
  do {
    let ring = OSAllocatedUnfairLock(initialState: AudioSampleRing())
    let sink = AudioSink(ring: ring)
    let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4800)!
    buffer.frameLength = 4800
    for ch in 0..<2 {
      for i in 0..<4800 { buffer.floatChannelData![ch][i] = sin(2 * .pi * 200 * Float(i) / 48_000) * 0.25 }
    }
    sink.receive(buffer, start: 100)
    check(ring.withLock { $0.written } == 0, "disabled sink copies nothing")
    sink.enable()
    sink.receive(buffer, start: .nan)
    check(ring.withLock { $0.written } == 0, "invalid time is refused")
    sink.receive(buffer, start: 100)
    let written = ring.withLock { $0.written }
    check(written >= 1200 && written <= 1600, "48 kHz stereo → 16 kHz mono count \(written)")
    var out = [Float](repeating: 0, count: AudioAnalysis.window)
    var pitches: [Float] = []
    var pulled = pull(ring, into: &out, now: 100.1)
    while pulled != nil {
      pitches.append(out.withUnsafeBufferPointer { extractor.measure($0.baseAddress!) }?.pitch ?? .nan)
      pulled = pull(ring, into: &out, now: 100.1)
    }
    check(near(mean(pitches), 200, 3), "converted pitch \(mean(pitches)) Hz")

    // 44.1 kHz mono Int16, a format change on the same sink.
    let mono = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true)!
    let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4410)!
    m.frameLength = 4410
    for i in 0..<4410 { m.int16ChannelData![0][i] = Int16(sin(2 * .pi * 150 * Float(i) / 44_100) * 8000) }
    sink.receive(m, start: 200)
    let total = ring.withLock { $0.written }
    check(total - written >= 1200 && total - written <= 1600, "format change resamples \(total - written)")
    check(ring.withLock { $0.time(of: 0) }.map { near(Float($0 - 100), 0, 0.0005) } == true, "first output keeps its input time")
    check(ring.withLock { $0.time(of: written) }.map { abs($0 - 200) < 0.02 } == true, "converter delay is compensated")
    sink.disable()
    sink.receive(m, start: 300)
    check(ring.withLock { $0.written } == total, "disabled after stop")

    // Input held inside the resampler at stop must not appear in the next generation.
    sink.enable()
    sink.receive(buffer, start: 400)
    sink.disable()
    ring.withLock { $0.reset() }
    sink.enable()
    let hush = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4800)!
    hush.frameLength = 4800
    for ch in 0..<2 { hush.floatChannelData![ch].update(repeating: 0, count: 4800) }
    sink.receive(hush, start: 500)
    var leak: Float = 1
    if pull(ring, into: &out, now: 500.1) != nil { leak = out.map(abs).max()! }
    check(leak == 0, "restart carries no earlier audio (\(leak))")
    sink.disable()
    let old = sink.enable()
    sink.disable()
    let fresh = sink.enable()
    let before = ring.withLock { $0.written }
    sink.receive(buffer, start: 600, token: old)
    check(ring.withLock { $0.written } == before, "a late callback from an old capture is refused")
    sink.receive(buffer, start: 600, token: fresh)
    check(ring.withLock { $0.written } > before, "the current capture is accepted")
    sink.disable()
  }
  do {
    let n = 1000, rate = 48_000.0
    var asbd = AudioStreamBasicDescription(
      mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
      mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
      allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
      magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    let samples = (0..<n).map { Float($0) / 1000 }
    let bytes = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
      customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag,
      blockBufferOut: &block)
    _ = bytes.withUnsafeBytes {
      CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes.count)
    }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var size = 4
    var sample: CMSampleBuffer?
    let status = CMSampleBufferCreate(
      allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
      formatDescription: format, sampleCount: n, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
      sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
    check(status == noErr, "CMSampleBuffer created")
    let pcm = DeviceRelay.decode(sample!)
    check(pcm?.frameLength == AVAudioFrameCount(n) && pcm?.format.sampleRate == rate, "CMSampleBuffer decoded")
    check(pcm?.floatChannelData?[0][500] == 0.5, "decoded samples match")
  }
#endif

// MARK: Budget

do {
  let e = AudioFeatureExtractor()!
  let x = Synth.vowel("A", seconds: 0.3, db: -20, pitch: 160, seed: 50)
  let windows = stride(from: 0, through: x.count - AudioAnalysis.window, by: AudioAnalysis.hop).map { start in
    Array(x[start ..< start + AudioAnalysis.window])
  }
  var samples: [Double] = []
  for w in windows {
    let t = DispatchTime.now().uptimeNanoseconds
    _ = w.withUnsafeBufferPointer { e.measure($0.baseAddress!) }
    samples.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1000)
  }
  samples.sort()
  let p95 = samples[min(samples.count - 1, Int(Double(samples.count) * 0.95))]
  print(String(format: "measure: mean %.0f µs, p95 %.0f µs per 10 ms hop", samples.reduce(0, +) / Double(samples.count), p95))
  check(p95 < 2000, "analysis fits the 10 ms hop")
}

finish()
