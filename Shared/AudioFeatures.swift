import Accelerate
import Foundation

/// v0.3 audio input contract. An absent key is missing, which differs from a measured 0.
enum AudioChannel {
  static let level = "audio.level"  // 0...1, relative to the speaker's reference level
  static let speech = "audio.speech"  // 0...1, volume VAD probability
  static let pitch = "audio.pitch"  // Hz, present only while voiced
  static let intonation = "audio.intonation"  // 0...1, 0.5 at the reference F0, ±1 octave
  static let open = "audio.open"  // 0...1, level × speech
  static let closure = "audio.closure"  // 0...1, low-energy interval inside an utterance
  static let silence = "audio.silence"  // 0...1, 1 − speech
  static let unknown = "audio.unknown"  // 0...1, speech not attributed to a vowel
  static let vowels = ["audio.A", "audio.I", "audio.U", "audio.E", "audio.O"]
  static let all = [level, speech, pitch, intonation, open, closure, silence, unknown] + vowels
}

enum AudioAnalysis {
  static let rate: Double = 16_000
  static let window = 640  // 40 ms for YIN
  static let spectrum = 400  // 25 ms for level and MFCC, centred in the window
  static let edge = (window - spectrum) / 2
  static let hop = 160  // 10 ms
  static let capacity = 16_000  // one second of mono PCM
  static let latency = 0.25  // older unread samples are dropped, never analysed late
}

func unitAudio(_ x: Float) -> Float { x.isNaN ? 0 : min(1, max(0, x)) }

/// Bounded mono 16 kHz ring. The capture thread only calls push (memcpy); the worker pulls.
struct AudioSampleRing {
  private var storage: [Float]
  private var stamps: [(index: Int, time: Double)] = []
  private(set) var written = 0, read = 0
  private(set) var dropped = false
  let capacity: Int

  init(capacity: Int = AudioAnalysis.capacity) {
    self.capacity = max(AudioAnalysis.window, capacity)
    storage = Array(repeating: 0, count: self.capacity)
  }
  var available: Int { written - read }

  mutating func reset() {
    read = written
    stamps.removeAll()
    dropped = false
  }
  /// `time` is the uptime of the first sample. Overrunning the capacity drops the oldest samples.
  mutating func push(_ input: UnsafePointer<Float>, count: Int, time: Double) {
    guard count > 0, time.isFinite else { return }
    if count > capacity - available { discard(count - (capacity - available)) }
    let start = written % capacity
    let first = min(count, capacity - start)
    storage.withUnsafeMutableBufferPointer { dest in
      let base = dest.baseAddress!
      base.advanced(by: start).update(from: input, count: first)
      if count > first { base.update(from: input + first, count: count - first) }
    }
    stamps.append((written, time))
    written += count
    if stamps.count > 256 { stamps.removeFirst(stamps.count - 256) }
  }
  private mutating func discard(_ n: Int) {
    guard n > 0 else { return }
    read = min(written, read + n)
    dropped = true
    prune()
  }
  private mutating func prune() {
    while stamps.count > 1, stamps[1].index <= read { stamps.removeFirst() }
  }
  /// Uptime of an absolute sample index, interpolated between block starts.
  func time(of index: Int) -> Double? {
    guard let last = stamps.last else { return nil }
    let rate = AudioAnalysis.rate
    if index >= last.index { return last.time + Double(index - last.index) / rate }
    var i = stamps.count - 1
    while i > 0, stamps[i].index > index { i -= 1 }
    let s = stamps[i]
    if index < s.index || i + 1 >= stamps.count { return s.time + Double(index - s.index) / rate }
    let t = stamps[i + 1]
    guard t.index > s.index else { return s.time }
    return s.time + Double(index - s.index) * (t.time - s.time) / Double(t.index - s.index)
  }
  /// Copies the next window out and advances one hop. Returns the window centre and whether
  /// samples were lost since the previous pull. Stale samples are dropped first.
  mutating func pull(into out: UnsafeMutableBufferPointer<Float>, now: Double) -> (center: Double, gap: Bool)? {
    // Late data is never analysed: drop everything older than the latency, keeping at most
    // the newest window when the worker fell behind.
    if let newest = time(of: written - 1), now - newest > AudioAnalysis.latency {
      discard(available)
    } else if available > AudioAnalysis.window {
      let stale = time(of: read).map { now - $0 > AudioAnalysis.latency } ?? true
      if stale || available > capacity / 2 { discard(available - AudioAnalysis.window) }
    }
    let gap = dropped
    guard available >= AudioAnalysis.window else { return nil }
    dropped = false
    let start = read % capacity
    let first = min(AudioAnalysis.window, capacity - start)
    storage.withUnsafeBufferPointer { source in
      let destination = out.baseAddress!
      destination.update(from: source.baseAddress! + start, count: first)
      if first < AudioAnalysis.window {
        (destination + first).update(from: source.baseAddress!, count: AudioAnalysis.window - first)
      }
    }
    let half = AudioAnalysis.window / 2
    let center = time(of: read + half) ?? now - Double(half) / AudioAnalysis.rate
    read += AudioAnalysis.hop
    prune()
    return (center, gap)
  }
}

/// One 10 ms analysis step. Statistics only: no sample leaves this type.
struct VoiceFrame: Equatable {
  let db: Float
  let pitch: Float?
  let coefficients: [Float]
  let clipped: Bool
  var valid: Bool {
    db.isFinite && coefficients.count == 12 && coefficients.allSatisfy(\.isFinite)
      && (pitch?.isFinite ?? true)
  }
}

struct VoiceStatistics: Codable, Equatable {
  let mean, variance: [Float]
  let db, deviation: Float
  let pitch: Float?

  init?(_ frames: [VoiceFrame]) {
    guard !frames.isEmpty, frames.allSatisfy(\.valid) else { return nil }
    let n = Float(frames.count)
    let level = frames.reduce(Float.zero) { $0 + $1.db } / n
    let spread = sqrt(frames.reduce(Float.zero) { $0 + pow($1.db - level, 2) } / n)
    let pitches = frames.compactMap(\.pitch).sorted()
    let centers = (0..<12).map { i in frames.reduce(Float.zero) { $0 + $1.coefficients[i] } / n }
    let scatter = centers.indices.map { i in
      frames.reduce(Float.zero) { $0 + pow($1.coefficients[i] - centers[i], 2) } / n
    }
    db = level
    deviation = spread
    pitch = pitches.isEmpty ? nil : pitches[pitches.count / 2]
    mean = centers
    variance = scatter
  }
  /// Mean squared deviation per MFCC, in units of the class spread.
  func distance(_ c: [Float]) -> Float {
    guard mean.count == 12, variance.count == 12, c.count == 12 else { return .infinity }
    return c.indices.reduce(Float.zero) { $0 + pow(c[$1] - mean[$1], 2) / max(0.25, variance[$1]) } / 12
  }
}

enum CalibrationIssue: Error, Equatable {
  case count(Int), short(Int), clipped(Int), invalid(Int), loudSilence, unevenSilence(Int)
  case quiet(Int), unsteady(Int), unvoiced(Int), mixed(Int)

  /// Japanese explanation for the learning screen.
  var message: String {
    func place(_ i: Int) -> String {
      let name = VoiceProfile.labels[min(5, max(0, i / 3))]
      return "「\(name)」\(i % 3 + 1)回目"
    }
    switch self {
    case .count: return "学習が完了しませんでした。もう一度学習してください"
    case let .short(i): return place(i) + "が短すぎます。もう一度学習してください"
    case let .clipped(i): return place(i) + "で音が割れています。マイクから離れて学習してください"
    case let .invalid(i): return place(i) + "を解析できませんでした。もう一度学習してください"
    case .loudSilence: return "背景の音が大きすぎて無音を学習できません。静かな場所で学習してください"
    case let .unevenSilence(i): return place(i) + "に音が入っています。静かにして学習してください"
    case let .quiet(i): return place(i) + "の声が小さすぎます。マイクに近づいて学習してください"
    case let .unsteady(i): return place(i) + "の声の強さが安定していません。一定の強さで発音してください"
    case let .unvoiced(i): return place(i) + "で声を検出できません。はっきり声を出して発音してください"
    case let .mixed(i): return place(i) + "が他の母音と区別できません。はっきり発音して学習してください"
    }
  }
}

/// Per-mic vowel model: silence, A, I, U, E, O. Built only from quality-checked takes.
struct VoiceProfile: Codable, Equatable {
  static let labels = ["無音", "A", "I", "U", "E", "O"]
  static let takes = 18, repetitions = 3, minimum = 30
  let classes: [VoiceStatistics]

  /// Initial values, unverified on recorded speech: a correct class scores about 1 or less.
  private static let accept: Float = 2, reject: Float = 6, spread: Float = 1
  var valid: Bool { classes.count == 6 }
  /// Mean level of the five vowels: the speaker's reference for audio.level.
  var reference: Float { classes.dropFirst().reduce(Float.zero) { $0 + $1.db } / 5 }
  /// Median of the vowels' F0 medians: the reference for audio.intonation.
  var fundamental: Float? {
    let all = classes.dropFirst().compactMap(\.pitch).sorted()
    return all.isEmpty ? nil : all[all.count / 2]
  }
  var silenceLevel: Float { classes[0].db }

  static func build(_ takes: [[VoiceFrame]]) -> Result<VoiceProfile, CalibrationIssue> {
    guard takes.count == Self.takes else { return .failure(.count(takes.count)) }
    return validateGroups(takes).map { VoiceProfile(classes: $0) }
  }

  // Validate each completed group immediately, using the same rules as the final profile.
  static func validateGroups(_ takes: [[VoiceFrame]]) -> Result<[VoiceStatistics], CalibrationIssue> {
    guard !takes.isEmpty, takes.count <= Self.takes, takes.count % 3 == 0 else {
      return .failure(.count(takes.count))
    }
    var stats: [VoiceStatistics] = []
    for i in 0..<(takes.count / 3) {
      let group = (0..<3).map { takes[i * 3 + $0] }
      var levels: [Float] = []
      for (j, take) in group.enumerated() {
        let index = i * 3 + j
        guard take.count >= minimum else { return .failure(.short(index)) }
        guard !take.contains(where: \.clipped) else { return .failure(.clipped(index)) }
        guard let s = VoiceStatistics(take) else { return .failure(.invalid(index)) }
        if i == 0 {
          levels.append(s.db)
        } else {
          guard s.db > max(-55, stats[0].db + 12) else { return .failure(.quiet(index)) }
          guard s.deviation < 8 else { return .failure(.unsteady(index)) }
          guard take.compactMap(\.pitch).count >= take.count / 2 else {
            return .failure(.unvoiced(index))
          }
        }
      }
      if i == 0 {
        guard let quiet = levels.min() else { return .failure(.invalid(0)) }
        guard quiet < -35 else { return .failure(.loudSilence) }
        // A "silent" take that contains speech or a burst is not a noise floor.
        if let loud = levels.firstIndex(where: { $0 > quiet + 8 }) {
          return .failure(.unevenSilence(i * 3 + loud))
        }
      }
      guard let merged = VoiceStatistics(group.flatMap { $0 }) else {
        return .failure(.invalid(i * 3))
      }
      stats.append(merged)
    }
    // Every repetition must match its own class's other repetitions, and no other class.
    for i in 1..<stats.count {
      for j in 0..<3 {
        let index = i * 3 + j
        guard let sample = VoiceStatistics(takes[index]),
          let others = VoiceStatistics((0..<3).filter { $0 != j }.flatMap { takes[i * 3 + $0] })
        else { return .failure(.invalid(index)) }
        let own = others.distance(sample.mean)
        guard own < 6 else { return .failure(.mixed(index)) }
        for k in 1..<stats.count where k != i {
          guard stats[k].distance(sample.mean) > max(1, own * 1.3) else {
            return .failure(.mixed(index))
          }
        }
      }
    }
    return .success(stats)
  }

  /// Vowel posteriors scaled by confidence. They sum to the confidence; the rest is unknown.
  func classify(_ c: [Float]) -> (probabilities: [Float], confidence: Float) {
    guard valid else { return ([0, 0, 0, 0, 0], 0) }
    let distances = classes.dropFirst().map { $0.distance(c) }
    let ordered = distances.sorted()
    let best = ordered[0], second = ordered[1]
    guard best.isFinite, second.isFinite else { return ([0, 0, 0, 0, 0], 0) }
    let near = unitAudio((Self.reject - best) / (Self.reject - Self.accept))
    let apart = unitAudio((second / max(0.01, best) - 1) / 0.5)
    let confidence = near * apart
    let weights = distances.map { exp(-($0 - best) / Self.spread) }
    let total = weights.reduce(Float.zero, +)
    return (weights.map { total > 0 ? $0 / total * confidence : 0 }, confidence)
  }
}

struct AudioFeatureFrame: Equatable {
  var values: [String: Float]
  var confidence: Float
  static let missing = AudioFeatureFrame(values: [:], confidence: 0)
}

/// MFCC, volume VAD, YIN F0 and relative intonation. Not thread-safe; use from one queue.
final class AudioFeatureExtractor {
  private(set) var profile: VoiceProfile?
  private let transform: vDSP_DFT_Setup
  private let hann: [Float]
  private let filters: [(start: Int, weights: [Float])]
  private var emphasized = [Float](repeating: 0, count: AudioAnalysis.spectrum)
  private var power = [Float](repeating: 0, count: 257)
  private let basis: [[Float]]
  private var input = [Float](repeating: 0, count: 512)
  private var real = [Float](repeating: 0, count: 512)
  private var imag = [Float](repeating: 0, count: 512)
  private let zeros = [Float](repeating: 0, count: 512)
  private var difference = [Float](repeating: 0, count: 269)
  private var smooth = [Float](repeating: 0, count: AudioAnalysis.window - 8)
  private static let smoother: [Float] = [1, 8, 28, 56, 70, 56, 28, 8, 1]
  private var mel = [Float](repeating: 0, count: 24)
  private struct Block {
    var low = Float.infinity
    var high = -Float.infinity
  }
  private var reference: Float = -23
  private var fundamental: Float = 180
  /// Silence level at learning time (or an assumption): the start and lower bound of tracking.
  private var prior: Float = -56
  private var floor: Float = -56
  private var blocks = [Block](repeating: Block(), count: 60)
  private var current = Block()
  private var block = 0, tick = 0, sinceLoud = 255
  private var recent: [Float?] = [nil, nil, nil]

  init?() {
    guard let transform = vDSP_DFT_zop_CreateSetup(nil, 512, .FORWARD) else { return nil }
    self.transform = transform
    hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: AudioAnalysis.spectrum, isHalfWindow: false)
    let edges = (0...25).map {
      Int((700 * (pow(1 + 8000.0 / 700, Double($0) / 25) - 1) * 512 / 16000).rounded())
    }
    filters = (0..<24).map { i in
      let a = edges[i], b = edges[i + 1], c = edges[i + 2]
      guard b > a, c > b else { return (0, []) }
      let rise = (a..<b).map { Float($0 - a) / Float(b - a) }
      let fall = (b..<c).map { Float(c - $0) / Float(c - b) }
      return (a, rise + fall)
    }
    basis = (1...12).map { k in (0..<24).map { cos(Float.pi * Float(k) * (Float($0) + 0.5) / 24) / sqrt(12) } }
  }
  deinit { vDSP_DFT_DestroySetup(transform) }

  /// Applies saved statistics. Without a profile only level, VAD, F0 and intonation are reported
  /// and their references adapt slowly; with one they are fixed to the calibrated baseline.
  func setProfile(_ profile: VoiceProfile?) {
    self.profile = profile?.valid == true ? profile : nil
    reference = self.profile?.reference ?? -23
    fundamental = self.profile?.fundamental ?? 180
    prior = self.profile?.silenceLevel ?? -56
    floor = prior
    blocks = Array(repeating: Block(), count: blocks.count)
    current = Block()
    block = 0
    reset()
  }
  /// Forgets temporal state after a gap or restart. The profile and noise estimate are kept.
  func reset() {
    tick = 0
    sinceLoud = 255
    current = Block()
    recent = [nil, nil, nil]
  }

  /// Measures one 640-sample window. Nil when the samples are not finite.
  func measure(_ x: UnsafePointer<Float>) -> VoiceFrame? {
    let y = x + AudioAnalysis.edge
    var energy: Float = 0, peak: Float = 0
    vDSP_svesq(y, 1, &energy, UInt(AudioAnalysis.spectrum))
    vDSP_maxmgv(x, 1, &peak, UInt(AudioAnalysis.window))
    guard energy.isFinite, peak.isFinite, peak < .greatestFiniteMagnitude else { return nil }
    let db = 20 * log10(max(1e-5, sqrt(energy / Float(AudioAnalysis.spectrum))))
    var emphasis: Float = -0.97
    vDSP_vsma(y - 1, 1, &emphasis, y, 1, &emphasized, 1, UInt(AudioAnalysis.spectrum))
    vDSP_vmul(emphasized, 1, hann, 1, &input, 1, UInt(AudioAnalysis.spectrum))
    vDSP_DFT_Execute(transform, input, zeros, &real, &imag)
    vDSP_vmma(real, 1, real, 1, imag, 1, imag, 1, &power, 1, UInt(power.count))
    power.withUnsafeBufferPointer { p in
      for (i, filter) in filters.enumerated() {
        var sum: Float = 0
        if !filter.weights.isEmpty {
          vDSP_dotpr(
            p.baseAddress! + filter.start, 1, filter.weights, 1, &sum, UInt(filter.weights.count))
        }
        mel[i] = sum
      }
    }
    for i in mel.indices { mel[i] = log(max(mel[i], 1e-10)) }
    let mfcc = basis.map { vDSP.dot($0, mel) }
    guard mfcc.allSatisfy(\.isFinite) else { return nil }
    return VoiceFrame(
      db: db, pitch: db > -70 ? yin(x) : nil, coefficients: mfcc,
      clipped: peak > 0.995)
  }

  /// YIN with an absolute threshold of 0.15 and parabolic refinement, 60...480 Hz. The
  /// window is low-passed first so that impulsive sources do not defeat the integer lags.
  private func yin(_ x: UnsafePointer<Float>) -> Float? {
    let limit = 268
    let span = UInt(AudioAnalysis.window - 8 - limit)
    // The kernel is symmetric, so correlation and convolution agree.
    smooth.withUnsafeMutableBufferPointer { s in
      let out = s.baseAddress!
      vDSP_conv(x, 1, Self.smoother, 1, out, 1, UInt(s.count), UInt(Self.smoother.count))
      var scale: Float = 1 / 256
      vDSP_vsmul(out, 1, &scale, out, 1, UInt(s.count))
    }
    return smooth.withUnsafeBufferPointer { samples in
      let source = samples.baseAddress!
      return difference.withUnsafeMutableBufferPointer { d in
        var cumulative: Float = 0, best = 0
        for lag in 1...limit {
          var value: Float = 0
          vDSP_distancesq(source, 1, source + lag, 1, &value, span)
          cumulative += value
          let normalized = cumulative > 0 ? value * Float(lag) / cumulative : 1
          d[lag] = normalized
          // Stop once the right neighbour of the first valley is available.
          if best > 0 {
            guard normalized < d[best] else { break }
            best = lag
          } else if lag > 32, normalized < 0.15 {
            best = lag
          }
        }
        guard best > 0 else { return nil }
        guard best > 1, best < limit else { return Float(AudioAnalysis.rate) / Float(best) }
        let a = d[best - 1], b = d[best], c = d[best + 1]
        let curve = a - 2 * b + c
        let shift = curve > 0 ? 0.5 * (a - c) / curve : 0
        return Float(AudioAnalysis.rate) / (Float(best) + shift)
      }
    }
  }

  func features(_ f: VoiceFrame?) -> AudioFeatureFrame {
    guard let f, f.valid else { return .missing }
    tick += 1
    current.low = min(current.low, f.db)
    current.high = max(current.high, f.db)
    if tick % 5 == 0 {
      // Noise floor from the quietest 50 ms block of the last 3 s. It follows quieter or
      // moderately louder background at once. A steady level far above it is background
      // when it matches the learned silence, otherwise it may be sustained speech and
      // raises the floor slowly; a modulated level is speech and leaves it alone. It
      // starts from the learned silence and never falls more than 12 dB below it.
      blocks[block % blocks.count] = current
      block += 1
      current = Block()
      let lows = blocks.map(\.low).filter(\.isFinite)
      if let low = lows.min(), let high = blocks.map(\.high).max(), high.isFinite {
        // A voiced frame never pulls the floor up at once: that would swallow a soft start.
        if low + 2 <= floor || (low < floor + 15 && f.pitch == nil) {
          floor = low + 2
        } else if high - low < 8 {
          // With learned silence, the spectrum decides what is background. Without it,
          // only the first second of a capture is trusted to be background rather than speech.
          let background = (profile.map { $0.classes[0].distance(f.coefficients) < 4 }) ?? (block < 20)
          // Loud ticks counted before the level proved to be background must not hang over.
          if background, low + 2 > floor + 6 { sinceLoud = 255 }
          floor = background ? low + 2 : min(low + 2, floor + 0.05)
        }
      }
    }
    let floor = min(-30, max(prior - 12, floor))
    // A moderate unvoiced level (matching the learned silence, if any) is background even
    // before the minimum tracker follows it. Voiced frames are never suppressed here; a faint
    // unvoiced sound with the room's spectrum is the accepted loss.
    let room =
      f.pitch == nil && f.db < prior + (profile == nil ? 14 : 20)
      && profile.map { $0.classes[0].distance(f.coefficients) < 4 } ?? true
    let energy = room ? 0 : unitAudio((f.db - floor - 6) / 14)
    sinceLoud = energy > 0.5 ? 0 : sinceLoud + 1
    // Bridge closures inside an utterance: hold speech 200 ms, then fade over 100 ms.
    let hold = sinceLoud <= 20 ? 1 : unitAudio(1 - Float(sinceLoud - 20) / 10)
    let speech = max(energy, hold)
    let level = unitAudio((f.db - reference + 25) / 34)
    var values = [
      AudioChannel.level: level,
      AudioChannel.speech: speech,
      AudioChannel.open: level * speech,
      AudioChannel.closure: (1 - energy) * hold,
      AudioChannel.silence: 1 - speech,
    ]
    recent.removeFirst()
    recent.append(f.pitch.flatMap { f.db - floor > 3 ? $0 : nil })
    let pitches = recent.compactMap { $0 }.sorted()
    if pitches.count >= 2 {
      let hz = pitches[(pitches.count - 1) / 2]
      values[AudioChannel.pitch] = hz
      values[AudioChannel.intonation] = unitAudio(0.5 + log2(hz / fundamental))
      if profile == nil {
        fundamental += (hz - fundamental) * 0.005
        if speech > 0.8 { reference += (f.db - reference) * 0.005 }
      }
    }
    var identified: Float = 0
    if speech > 0.5, let profile {
      let c = profile.classify(f.coefficients)
      for (i, key) in AudioChannel.vowels.enumerated() { values[key] = c.probabilities[i] }
      identified = c.probabilities.reduce(Float.zero, +)
    }
    values[AudioChannel.unknown] = max(0, speech - identified)
    return AudioFeatureFrame(values: values, confidence: f.clipped ? 0.3 : 1)
  }
}
