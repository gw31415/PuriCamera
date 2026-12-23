import Foundation

/// Speed-adaptive low-pass (Casiez & Escande). The cutoff rises with the estimated speed,
/// so a moving face is followed closely and a still one is smoothed. Coefficients come from
/// the measured time step, which keeps the response independent of the frame rate.
struct OneEuro {
  var minCutoff: Float, beta: Float
  var dCutoff: Float = 1
  private(set) var value: Float?
  /// Estimated speed of the input, in channel units per second.
  private(set) var slope: Float = 0

  private static func alpha(_ cutoff: Float, _ dt: Float) -> Float {
    1 / (1 + 1 / (max(0.001, cutoff) * 2 * Float.pi * dt))
  }

  /// Previous input. The speed is measured between inputs: measured from the filtered
  /// position it would include the lag and grow with the frame rate.
  private var raw: Float?

  mutating func filter(_ x: Float, dt: Float) -> Float {
    guard x.isFinite else { return value ?? x }
    guard let old = value else {
      value = x
      raw = x
      return x
    }
    guard dt > 0 else { return old }
    let slope = self.slope + Self.alpha(dCutoff, dt) * ((x - (raw ?? old)) / dt - self.slope)
    raw = x
    let y = old + Self.alpha(minCutoff + beta * abs(slope), dt) * (x - old)
    value = y
    self.slope = slope
    return y
  }

  /// Forgets the derivative history. A new sample also becomes the new position.
  mutating func reset(to x: Float? = nil) {
    if let x { value = x }
    raw = value
    slope = 0
  }
}

/// Exponential approach with a time constant, in seconds.
struct Approach {
  private(set) var value: Float?

  @discardableResult
  mutating func step(_ target: Float, tau: Float, dt: Float) -> Float {
    guard target.isFinite else { return value ?? target }
    guard let old = value else {
      value = target
      return target
    }
    guard dt > 0 else { return old }
    let y = tau <= 0 ? target : old + (target - old) * (1 - exp(-dt / tau))
    value = y
    return y
  }

  mutating func reset(to x: Float? = nil) { value = x }

  /// Time constant that equals a v0.1 response, the fraction closed per frame at 30 fps.
  static func tau(_ response: Float) -> Float {
    let r = min(0.999, max(0, response))
    return r <= 0.001 ? .infinity : -(1.0 / 30) / log(1 - r)
  }

  /// One Euro cutoff that equals a v0.1 response, relative to the default 0.56.
  static func cutoffScale(_ response: Float) -> Float {
    let r = Double(min(0.999, max(0.01, response)))
    let cutoff = -log(1 - r) * 30 / (2 * Double.pi)
    return Float(cutoff / 3.92)
  }
}

/// SplitMix64. Idle motions step through a fixed sequence, so every device that
/// evaluates the same time line produces the same motion.
func mix(_ x: UInt64) -> UInt64 {
  var z = x &+ 0x9E37_79B9_7F4A_7C15
  z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
  z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
  return z ^ (z >> 31)
}
/// Uniform value in -1...1 derived from a counter.
func noise(_ x: UInt64) -> Float { Float(Double(x >> 11) / 9007199254740992.0) * 2 - 1 }

/// State of one gesture (§4). `fade` is the amount handed to the model action.
struct GestureState {
  enum Phase: Equatable { case idle, holding, active, cooling }
  private(set) var phase = Phase.idle
  private var since: Int64 = 0
  private(set) var fade: Float = 0

  /// Drops a pending start, so time spent while tracking was lost never counts toward the hold.
  mutating func cancelHold() { if phase == .holding { phase = .idle } }

  /// Ends a running gesture that lost its group to another one.
  mutating func yield(at t: Int64) { if phase == .active { phase = .cooling; since = t } }

  mutating func step(_ g: ExpressionGesture, input: Float?, at t: Int64, dt: Float, allow: Bool) {
    switch phase {
    case .idle:
      if let x = input, allow, x >= g.start { phase = .holding; since = t }
    case .holding:
      if let x = input, x >= g.release {
        if allow, Double(t - since) >= Double(g.hold) * 1e6 { phase = .active }
      } else {
        phase = .idle
      }
    case .active:
      if input.map({ $0 < g.release }) ?? true { phase = .cooling; since = t }
    case .cooling:
      if Double(t - since) >= Double(g.cooldown) * 1e6 { phase = .idle }
    }
    fade = phase == .active ? min(1, fade + dt / max(0.001, g.fade)) : max(0, fade - dt / max(0.001, g.fade))
  }
}

/// Opening of the mouth from face and audio (§5). Weights carry confidence, freshness and,
/// for audio, the speech probability. Corners are never derived from audio, so a silent
/// smile is kept. A clear lip closure suppresses the audio part.
enum LipSync {
  /// Downward pitch can inflate the jaw signal even with the lips together.
  /// Use the measured pitch before model adjustments. Keep legacy frames without
  /// lip tracking unchanged, and relax the extra gate when speech is detected.
  static func lipOpening(jaw: Float, close: Float?, input: [String: Float] = [:], personalJaw: Bool = false) -> Float {
    guard let close, close.isFinite, (0...1).contains(close) else { return jaw }
    let gap = max(0, unit(jaw) - close)
    func smooth(_ x: Float) -> Float {
      let t = unit(x)
      return t * t * (3 - 2 * t)
    }
    let pitch = input["ParamAngleY"] ?? 0
    if personalJaw && pitch.isFinite {
      // The measured closed-mouth baseline already accounts for pitch. Fade out
      // the frontal noise gate by the shallowest supported calibration angle.
      let front = gap * smooth((gap - 0.035) / 0.065)
      return front + (gap - front) * smooth((-pitch - 4) / 6)
    }
    let down = pitch.isFinite ? smooth((-pitch - 4) / 18) : 0
    let speech = input[AudioChannel.speech] ?? 0
    let speaking = speech.isFinite ? smooth((speech - 0.3) / 0.5) : 0
    let correction = down * (1 - speaking)
    let floor = 0.035 + 0.155 * correction
    let width = 0.065 + 0.085 * correction
    return gap * smooth((gap - floor) / width)
  }

  struct Audio {
    var open: Float, weight: Float, close: Float
    /// Share of the opening assigned to audio before confidence and speech probability.
    var share: Float
  }

  static func audio(_ values: [String: Float], _ confidence: [String: Float], share: Float) -> Audio? {
    guard let open = ExpressionChannel.validate("audio.open", values["audio.open"] ?? .nan), share > 0 else {
      return nil
    }
    let speech = ExpressionChannel.validate("audio.speech", values["audio.speech"] ?? .nan) ?? 1
    let close = ExpressionChannel.validate("audio.closure", values["audio.closure"] ?? .nan) ?? 0
    return Audio(
      open: open, weight: unit(share) * unit(confidence["audio.open"] ?? 1) * speech, close: close,
      share: unit(share))
  }

  /// A usable optional estimate and its confidence. Anything absent or invalid is no estimate.
  static func proposal(_ id: String, _ values: [String: Float], _ confidence: [String: Float])
    -> (value: Float, confidence: Float)?
  {
    guard let v = ExpressionChannel.validate(id, values[id] ?? .nan), let c = confidence[id], c.isFinite, c > 0
    else { return nil }
    return (v, min(1, c))
  }

  /// Interpolates the measured audio opening toward the estimated one (§10.1), so the two
  /// are never added. An estimated closure takes the place of the opening. Without current
  /// speech nothing changes, which keeps silent expressions as they are.
  static func refine(_ audio: inout Audio, _ values: [String: Float], _ confidence: [String: Float]) {
    guard (ExpressionChannel.validate("audio.speech", values["audio.speech"] ?? .nan) ?? 0) >= 0.6 else { return }
    let close = proposal(InferenceChannel.lipClose, values, confidence).map { $0.value * $0.confidence } ?? 0
    if close > 0 {
      audio.close = max(audio.close, close)
    } else if audio.close < 0.6, let p = proposal(InferenceChannel.mouthOpen, values, confidence) {
      audio.open += (p.value - audio.open) * p.confidence
    }
  }

  /// The face's part of the opening is `faceWeight`, at most `1 - share`. Whatever part a
  /// missing face leaves unfilled counts as silence, so an unlikely or stale voice alone
  /// opens the mouth only in proportion to its own weight, without a step as the face fades.
  static func opening(face: Float, faceWeight: Float, faceClose: Float?, audio: Audio?) -> Float {
    guard let audio, audio.weight > 0 else { return face }
    let presence = audio.share < 1 ? unit(faceWeight / (1 - audio.share)) : 0
    let close = faceWeight > 0 ? faceClose ?? audio.close : audio.close
    let silent = (audio.share - audio.weight) * (1 - presence)
    return (faceWeight * face + audio.weight * audio.open * (1 - close)) / (faceWeight + audio.weight + silent)
  }
}
