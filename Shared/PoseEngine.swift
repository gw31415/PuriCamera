import Foundation

struct Channel: Identifiable {
  let id, name, group: String
  let gain: Float
  init(_ id: String, _ name: String, _ group: String, _ gain: Float = 1) {
    self.id = "Param" + id
    self.name = name
    self.group = group
    self.gain = gain
  }
  static let all: [Channel] = [
    .init("EyeLOpen", "左目", "目の開き"), .init("EyeROpen", "右目", "目の開き"),
    .init("EyeBallX", "左右", "視線"), .init("EyeBallY", "上下", "視線"),
    .init("MouthOpenY", "口の開き", "口", 1.5), .init("MouthForm", "口角", "口"),
    .init("BrowLY", "左眉", "眉"), .init("BrowRY", "右眉", "眉"),
    .init("AngleX", "左右", "顔の向き"), .init("AngleY", "上下", "顔の向き"), .init("AngleZ", "傾き", "顔の向き"),
    .init("BodyAngleX", "左右", "体の追従", 0.28), .init("BodyAngleY", "上下", "体の追従", 0.25),
    .init("BodyAngleZ", "傾き", "体の追従", 0.25),
  ]
  var eye: Bool { id == "ParamEyeLOpen" || id == "ParamEyeROpen" }
  var positive: Bool { eye || id == "ParamMouthOpenY" }
  var angular: Bool { id.contains("Angle") }
  var initial: Adjustment { Adjustment(gain: gain, response: id.contains("Eye") ? 0.9 : 0.56) }
}
extension Channel {
  static let byID: [String: Channel] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}
struct Adjustment: Codable, Equatable {
  var gain: Float = 1, offset: Float = 0, response: Float = 1, lo: Float = 0, hi: Float = 1,
    dead: Float = 0
  var invert = false, both = false, fixed = false
  var value: Float = 0
  var source = ""
  func correct(_ input: Float, _ c: Channel) -> Float {
    let scale: Float = c.angular ? 30 : 1
    let x = input / scale
    var u =
      c.positive
      ? max(0, min(1, (x - lo) / max(0.001, hi - lo)))
      : (x < 0 ? -1 : 1) * max(0, abs(x) - dead) / max(0.001, 1 - dead)
    if invert { u = c.positive ? 1 - u : -u }
    return (u * gain + offset) * scale
  }
}
struct TrackingOptions: Codable, Equatable {
  var smoothCenter = true
  var holdOcclusion = true
  var mouthProtection: Bool?
  var protectMouth: Bool {
    get { mouthProtection ?? true }
    set { mouthProtection = newValue }
  }
  var relax = true
  var fadeExit = true
  var smoothReturn = true

  func release(at age: Double, drinking: Bool) -> Float {
    let hold = holdOcclusion ? (drinking ? 7.0 : 4.0) : 0
    guard age >= hold else { return 0 }
    guard relax else { return 1 }
    return ExpressionEngine.Timing.smooth(Float((age - hold) / (holdOcclusion ? 2.4 : 0.68)))
  }

  // A blink or a syllable ending behind an object must not freeze for seconds.
  static func transient(_ value: Float, key: String, age: Double) -> Float {
    switch key {
    case "ParamEyeLOpen", "ParamEyeROpen", "face.eyeLOpen", "face.eyeROpen":
      return value + max(0, 0.78 - value) * ExpressionEngine.Timing.smooth(Float((age - 0.12) / 0.22))
    case "face.blinkL", "face.blinkR", "face.winkLeft", "face.winkRight", "arkit.eyeBlinkLeft", "arkit.eyeBlinkRight":
      return value * (1 - ExpressionEngine.Timing.smooth(Float((age - 0.12) / 0.22)))
    default:
      return value * (1 - ExpressionEngine.Timing.smooth(Float((age - 0.10) / 0.24)))
    }
  }
}

struct Profile: Codable, Equatable {
  var tracking: TrackingOptions?
  var model = ""
  var face = [String: Adjustment]()
  var params = [String: [String: Adjustment]]()
  var revision = UUID()
  /// nil, or the `legacy` preset, evaluates exactly as v0.1.0 while no microphone is on.
  var v2: ExpressionSettings? = .init()
  mutating func set(_ id: String, _ adjustment: Adjustment?, faceInput: Bool) {
    if faceInput {
      face[id] = adjustment
      if id == "ParamEyeLOpen" || id == "ParamEyeROpen" {
        let other = id == "ParamEyeLOpen" ? "ParamEyeROpen" : "ParamEyeLOpen"
        if adjustment?.both == true { face[other] = adjustment } else { face[other]?.both = false }
      }
    } else {
      params[model, default: [:]][id] = adjustment
    }
  }
}
final class PoseEngine {
  let avatar: Avatar, physics: Dynamics, player: ModelActionPlayer
  var previous = [String: Float](), filtered = [String: Float]()
  private let session = UUID()
  private var engine = ExpressionEngine()
  private var cached: (profile: Profile, model: ExpressionModel)?
  private var glide = [String: (from: Float, at: Int64)]()
  private var wasFixed = Set<String>()
  private var lastValues = [String: Float]()
  private var last: [Float]?
  private var order = FrameOrder()
  private var faceAxes = Set<String>()
  private var legacyLoss: (time: Int64, pose: [String: Float], drinking: Bool)?
  private var legacyReturn: (time: Int64, pose: [String: Float])?
  private var legacyFace: (session: UUID, epoch: UInt64, time: Int64)?
  private var voice: (epoch: UInt64, source: String?)?
  /// Snapshot of the last evaluated frame, for the input status display.
  private(set) var status = ExpressionEngine.Output()
  /// Model parameters the idle animation must leave alone.
  private(set) var tracked = Set<String>()

  init(_ file: ModelFile) throws {
    avatar = try Avatar(file)
    physics = try Dynamics(file)
    player = ModelActionPlayer(file: file)
  }
  /// v0.1 entry point. Time comes from the monotonic clock, and a dictionary without face
  /// channels means the face is absent, as an empty one did in v0.1.
  func values(_ raw: [String: Float], _ profile: Profile) -> [Float] {
    let t = Int64(now() * 1_000_000)
    let face = ExpressionChannel.hasFace(raw)
    let input = InputFrame(
      sessionID: session, epoch: 0, sequence: UInt64(max(0, t)), captureTime: t, duration: 0,
      faceTime: face ? t : nil, values: raw, confidence: [:])
    return values(input, profile)
  }
  /// One frame of the common input contract. Every evaluation time is taken from the frame.
  func values(_ input: InputFrame, _ profile: Profile) -> [Float] {
    guard let settings = profile.v2, settings.preset != .legacy else {
      guard order.accept(input) else { return last ?? avatar.base }
      let result = legacy(input, profile)
      last = result
      return result
    }
    legacyFace = nil
    legacyLoss = nil
    legacyReturn = nil
    guard engine.evaluate(input, settings, profile.face, rounding: settings.rounding[profile.model] == true, tracking: profile.tracking) else {
      return last ?? avatar.base
    }
    status = engine.output
    if cached?.profile != profile { cached = (profile, ExpressionModel(avatar, profile)) }
    let model = cached!.model
    let mapped = model.map(engine.output, at: input.captureTime, glide: &glide, wasFixed: wasFixed, previous: lastValues)
    var values = mapped.values
    tracked = mapped.tracked.union(physics.outputs)
    if input.faceTime != nil && engine.output.faceWeight == 1 { faceAxes = mapped.tracked }
    if input.faceTime == nil && engine.output.faceWeight == 1 { tracked.formUnion(faceAxes) }
    let blending = engine.output.faceWeight < 1 && !faceAxes.isEmpty
    if blending {
      tracked.subtract(faceAxes)
      tracked.formUnion(physics.outputs)
      if engine.output.tracked.contains("ParamMouthOpenY") { tracked.insert("ParamMouthOpenY") }
    }
    // Expressions and idle motions come before physics, and skip the tracked parameters.
    player.apply(&values, at: Double(input.captureTime) / 1e6, tracked: tracked, actions: engine.output.actions,
      fading: blending ? faceAxes : [], influence: engine.output.faceWeight)
    for (id, v) in values where !v.isFinite { values[id] = nil }
    // A fixed value reaches the physics input and, after physics, the parameter itself.
    let fixed = model.fixedValues.filter { $0.value.isFinite }
    for (id, v) in fixed { values[id] = v }
    physics.apply(&values, avatar, fixed: fixed)
    for (id, v) in fixed { values[id] = v }
    wasFixed = Set(fixed.keys)
    lastValues = values
    let result = avatar.pose(values)
    last = result
    return result
  }
  /// v0.1.0 evaluation, unchanged apart from the frame's own clock. With a microphone on,
  /// only the opening is assisted by audio (§5); everything else stays as it was.
  private func legacy(_ input: InputFrame, _ profile: Profile) -> [Float] {
    // Without a face only the voice remains; it must not be discarded with the face channels.
    var raw = input.values.filter {
      $0.value.isFinite && (input.faceTime != nil || $0.key.hasPrefix("audio.") || $0.key.hasPrefix("inference."))
    }
    // Bridge short TrueDepth dropouts in the renderer only, like the expression
    // engine. Never turn the held pose into a camera observation or hold audio.
    let options = profile.tracking ?? TrackingOptions()
    if legacyFace?.session != input.sessionID || legacyFace?.epoch != input.epoch {
      legacyFace = nil
      legacyLoss = nil
      legacyReturn = nil
    }
    if let stamp = input.faceTime {
      if let loss = legacyLoss, options.smoothReturn {
        let delay = input.captureTime - loss.time > 200_000 ? 90_000 : -min(input.duration, 33_333)
        legacyReturn = (input.captureTime + delay, previous)
      }
      legacyLoss = nil
      legacyFace = raw["arkit.jawOpen"] == nil ? nil : (input.sessionID, input.epoch, stamp)
    } else if let last = legacyFace, input.faceMissing, legacyLoss == nil {
      legacyLoss = (last.time, previous, input.mouthCover > 0.5)
      legacyReturn = nil
    }
    let bridge = input.faceTime == nil && !input.faceMissing && legacyFace.map {
      input.captureTime >= $0.time && input.captureTime - $0.time <= 150_000
    } == true
    var transition: (pose: [String: Float], weight: Float)?
    if let loss = legacyLoss {
      let age = Double(input.captureTime - loss.time) / 1e6
      let fading = input.visibility > 0 && input.visibility < 1 && options.fadeExit && options.holdOcclusion
      let progress = fading ? 0 : options.release(at: age, drinking: loss.drinking)
      transition = (loss.pose, progress)
    } else if let start = legacyReturn {
      let progress = ExpressionEngine.Timing.smooth(Float(input.captureTime - start.time) / 200_000)
      transition = (start.pose, progress)
      if progress >= 1 { legacyReturn = nil }
    }
    // A changed microphone must not inherit the previous one's smoothed opening.
    if let voice, voice != (input.audioEpoch, input.audioSource) {
      previous["ParamMouthOpenY"] = nil
      filtered["ParamMouthOpenY"] = nil
    }
    voice = (input.audioEpoch, input.audioSource)
    if let jaw = raw["ParamMouthOpenY"] {
      raw["ParamMouthOpenY"] = LipSync.lipOpening(jaw: jaw, close: raw["arkit.mouthClose"], input: raw, personalJaw: input.personalJaw)
    }
    let share = profile.v2?.lipSync ?? 0.25
    if var audio = LipSync.audio(raw, input.confidence, share: share) {
      LipSync.refine(&audio, raw, input.confidence)
      raw["ParamMouthOpenY"] = LipSync.opening(
        face: raw["ParamMouthOpenY"] ?? 0, faceWeight: input.faceTime == nil ? 0 : 1 - unit(share), faceClose: nil,
        audio: audio)
    }
    var values = [String: Float]()
    for c in Channel.all {
      if bridge, let prior = previous[c.id], c.id != "ParamMouthOpenY" || raw["audio.open"] == nil {
        values[c.id] = prior
        continue
      }
      let a = profile.face[c.id] ?? c.initial
      let target = a.correct(raw[c.id] ?? (c.eye ? 1 : 0), c)
      let old = previous[c.id] ?? target
      if let transition, let prior = transition.pose[c.id], c.id != "ParamMouthOpenY" || raw["audio.open"] == nil {
        var from = prior
        if let loss = legacyLoss, options.holdOcclusion, c.eye || c.id == "ParamMouthOpenY" {
          from = TrackingOptions.transient(prior, key: c.id, age: Double(input.captureTime - loss.time) / 1e6)
        }
        values[c.id] = from + (target - from) * transition.weight
      } else {
        values[c.id] = old + (target - old) * a.response
      }
    }
    if input.mouthCover > 0, let jaw = values["ParamMouthOpenY"] {
      values["ParamMouthOpenY"] = jaw * (1 - input.mouthCover)
    }
    previous = values
    values["ParamBreath"] = 0.5 + 0.5 * sin(Float(Double(input.captureTime) / 1e6) * 1.7)
    physics.apply(&values, avatar)
    let base = values
    if let map = profile.params[profile.model] {
      for (id, a) in map {
        guard let j = avatar.ids[id] else { continue }
        let mid = avatar.base[j]
        let source = base[a.source.isEmpty ? id : a.source] ?? mid
        let x = mid + (source - mid) * a.gain * (a.invert ? -1 : 1) + a.offset
        let target = min(a.hi, max(a.lo, x))
        let old = filtered[id] ?? target
        values[id] = a.fixed ? a.value : old + (target - old) * a.response
      }
    }
    filtered = values
    return avatar.pose(values)
  }
}
