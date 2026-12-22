import Foundation

/// Optional on-device estimates (§10.1-4). The raw value is the negotiated capability ID.
enum InferenceFeature: String, CaseIterable, Codable {
  case voiceShape = "inference.voiceShape"
  case style = "inference.style"
  case events = "inference.events"
}

/// Output channels, all 0...1 except `lipWidth` (-1...1). Kept apart from the measured and
/// rule-synthesized channels so the baseline stays intact.
enum InferenceChannel {
  static let mouthOpen = "inference.mouthOpen"
  static let lipRound = "inference.lipRound"
  static let lipWidth = "inference.lipWidth"
  static let lipClose = "inference.lipClose"
  static let smile = "inference.smile"
  static let surprise = "inference.surprise"
  static let confusion = "inference.confusion"
  static let laugh = "inference.laugh"
  static let sigh = "inference.sigh"

  /// Frame-local keys set by Microphone.enrich; never part of the negotiated channel table.
  /// Age in seconds of the audio behind the frame's audio values.
  static let audioAge = "mic.age"
  /// Voice shape already estimated on the Mac, under its own names so that nothing consumes it
  /// without passing the iPhone's opt-in and strength.
  static func remote(_ id: String) -> String { "mic." + id }
}

struct InferenceInfo {
  var feature: InferenceFeature
  var version: Int
  var outputs: [String]
  /// Analysis window and lookahead in microseconds.
  var window: Int64, lookahead: Int64
  /// Seconds from request to completion above which the feature pauses.
  var budget: Double
  /// Channels read. Any `arkit.` entry makes the face time bound the output target.
  var inputs: [String] = []
  /// Audio sources ("iphone", "mac") the feature can serve. Nil serves any, including none.
  var devices: Set<String>? = nil
}

/// Times are the input frame's monotonic microseconds.
struct InferenceRequest {
  var input: InputFrame
  var generation: UInt64
  var start, end, target: Int64
  var device: String?
}

struct InferenceEvent: Equatable {
  enum Kind: String { case laughter, sigh }
  enum Phase { case start, ongoing, end }
  var id: String
  var kind: Kind
  var phase: Phase
  var time, expiry: Int64
  var confidence: Float
}

struct InferenceResult {
  var feature: InferenceFeature
  var version: Int
  var generation: UInt64
  var device: String?
  var start, end, target, expiry: Int64
  var values: [String: Float] = [:]
  var confidence: [String: Float] = [:]
  var events: [InferenceEvent] = []

  /// An answer to `request` that the built-in providers fill in.
  init(_ request: InferenceRequest, _ info: InferenceInfo) {
    feature = info.feature
    version = info.version
    generation = request.generation
    device = request.device
    start = request.start
    end = request.end
    target = request.target
    expiry = request.target + 100_000
  }
}

/// Every method is called on one serial queue and must return without blocking; completions are
/// delivered on that queue exactly once. `reset` and `release` may arrive while work is
/// outstanding: no history may survive them, and the coordinator discards the late answer.
protocol InferenceProvider: AnyObject {
  var info: InferenceInfo { get }
  /// Loads what `infer` needs. Nil is ready; text is the reason shown, with no automatic retry.
  func prepare(completion: @escaping (String?) -> Void)
  /// Frees what `prepare` loaded. A later `prepare` starts over.
  func release()
  /// Forgets temporal history, keeping what was loaded.
  func reset()
  func infer(_ request: InferenceRequest, completion: @escaping (InferenceResult) -> Void)
}

extension InferenceProvider {
  func prepare(completion: @escaping (String?) -> Void) { completion(nil) }
  func release() {}
}

private func finite(_ input: InputFrame, _ id: String) -> Float? {
  guard let v = input.values[id], v.isFinite, (0...1).contains(v) else { return nil }
  return v
}

private func trusted(_ input: InputFrame, _ id: String) -> Float? {
  guard let c = input.confidence[id], c >= 0.5, c <= 1 else { return nil }
  return finite(input, id)
}

/// Mouth shape from the vowel probabilities of the user's own calibration. Runs on the device
/// that has the microphone. Without a confident vowel it proposes nothing, which leaves the
/// baseline lip sync unchanged.
enum VoiceShape {
  static let version = 1
  static let outputs = [
    InferenceChannel.mouthOpen, InferenceChannel.lipRound, InferenceChannel.lipWidth,
    InferenceChannel.lipClose,
  ]
  static let vowels = ["audio.A", "audio.I", "audio.U", "audio.E", "audio.O"]
  static let inputs = vowels + ["audio.speech", "audio.open", "audio.closure"]
  /// (opening, rounding, width) of A, I, U, E, O.
  private static let shapes: [SIMD3<Float>] = [
    [1, 0, 0], [0.3, 0, 0.8], [0.25, 1, -0.6], [0.55, 0, 0.5], [0.6, 0.7, -0.3],
  ]

  /// `values` holds only audio channels of sufficient quality. Empty when unsure.
  static func estimate(_ values: [String: Float]) -> [String: Float] {
    func unit(_ id: String) -> Float? {
      values[id].flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
    }
    let probabilities = vowels.compactMap(unit)
    guard probabilities.count == 5, let speech = unit("audio.speech"), speech >= 0.6 else {
      return [:]
    }
    // A low-energy interval inside an utterance closes the lips whatever the vowel was.
    if let closure = unit("audio.closure"), closure >= 0.6 {
      return [InferenceChannel.lipClose: closure, InferenceChannel.mouthOpen: 0]
    }
    let total = probabilities.reduce(0, +)
    guard probabilities.max()! >= 0.65, total <= 1.01, let level = unit("audio.open") else {
      return [:]
    }
    let shape = zip(probabilities, shapes).reduce(SIMD3<Float>()) { $0 + $1.1 * $1.0 } / total
    return [
      InferenceChannel.mouthOpen: min(1, shape.x * level), InferenceChannel.lipRound: shape.y,
      InferenceChannel.lipWidth: shape.z,
    ]
  }
}

/// iPhone side of voice shape: estimates for its own microphone, and for the Mac's takes only
/// what the Mac estimated.
final class VoiceShapeProvider: InferenceProvider {
  let info = InferenceInfo(
    feature: .voiceShape, version: VoiceShape.version, outputs: VoiceShape.outputs,
    window: 40_000, lookahead: 0, budget: 0.008, inputs: VoiceShape.inputs,
    devices: ["iphone", "mac"])

  func reset() {}

  func infer(_ request: InferenceRequest, completion: @escaping (InferenceResult) -> Void) {
    var result = InferenceResult(request, info)
    defer { completion(result) }
    let input = request.input
    guard let speech = trusted(input, "audio.speech"), speech >= 0.6 else { return }
    var values: [String: Float] = [:]
    let estimate: [String: Float]
    let quality: [Float]
    if input.audioSource == "mac" {
      for id in VoiceShape.outputs {
        let key = InferenceChannel.remote(id)
        if let c = input.confidence[key], c >= 0.5, c <= 1 { values[id] = input.values[key] }
      }
      estimate = values
      quality = values.keys.compactMap { input.confidence[InferenceChannel.remote($0)] }
    } else {
      for id in VoiceShape.inputs { values[id] = trusted(input, id) }
      estimate = VoiceShape.estimate(values)
      quality = VoiceShape.vowels.compactMap { input.confidence[$0] }
    }
    guard let lowest = quality.min() else { return }
    for (id, value) in estimate {
      result.values[id] = value
      result.confidence[id] = lowest * speech
    }
  }
}

/// Expression strength proposals that need both a face cue and a change of intonation.
/// Either one alone proposes nothing, so a silent smile is left to the rules.
final class StyleProvider: InferenceProvider {
  let info = InferenceInfo(
    feature: .style, version: 1,
    outputs: [InferenceChannel.smile, InferenceChannel.surprise, InferenceChannel.confusion],
    window: 40_000, lookahead: 0, budget: 0.008,
    inputs: [
      "audio.speech", "audio.intonation", "arkit.mouthSmileLeft", "arkit.mouthSmileRight",
      "arkit.browInnerUp", "arkit.eyeWideLeft", "arkit.eyeWideRight", "arkit.browOuterUpLeft",
      "arkit.browOuterUpRight",
    ], devices: ["iphone", "mac"])

  func reset() {}

  func infer(_ request: InferenceRequest, completion: @escaping (InferenceResult) -> Void) {
    var result = InferenceResult(request, info)
    defer { completion(result) }
    let input = request.input
    guard let face = input.faceTime, abs(input.captureTime - face) <= 150_000,
      let speech = trusted(input, "audio.speech"), speech >= 0.6,
      let intonation = trusted(input, "audio.intonation")
    else { return }
    let rise = intonation - 0.5
    guard abs(rise) >= 0.15 else { return }
    func a(_ name: String) -> Float? { finite(input, "arkit." + name) }
    func propose(_ id: String, _ cue: Float) {
      result.values[id] = min(1, cue * (1 + abs(rise)))
      result.confidence[id] = speech * min(1, abs(rise) * 3)
    }
    if let l = a("mouthSmileLeft"), let r = a("mouthSmileRight"), min(l, r) >= 0.3, rise > 0 {
      propose(InferenceChannel.smile, (l + r) / 2)
    }
    if let inner = a("browInnerUp"), let l = a("eyeWideLeft"), let r = a("eyeWideRight"),
      inner >= 0.35, (l + r) / 2 >= 0.25, rise > 0
    {
      propose(InferenceChannel.surprise, (inner + (l + r) / 2) / 2)
    }
    if let l = a("browOuterUpLeft"), let r = a("browOuterUpRight"), abs(l - r) >= 0.3, rise > 0 {
      propose(InferenceChannel.confusion, abs(l - r))
    }
  }
}
