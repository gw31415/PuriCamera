import Foundation
import simd

/// Accepts frames in order. Within one session an older epoch, time or sequence is stale.
struct FrameOrder {
  private var last: (session: UUID, epoch: UInt64, time: Int64, sequence: UInt64)?

  mutating func accept(_ input: InputFrame) -> Bool {
    if let l = last, l.session == input.sessionID {
      if input.epoch < l.epoch { return false }
      if input.epoch == l.epoch,
        input.captureTime < l.time || (input.captureTime == l.time && input.sequence <= l.sequence) {
        return false
      }
    }
    last = (input.sessionID, input.epoch, input.captureTime, input.sequence)
    return true
  }
}

/// Model-independent synthesis of one input frame (§3, §5). The engine is a value that
/// depends only on the frames it received, the settings and its own prior state. It reads
/// no clock, UI or GPU, so a recording replays to the same output on every device.
struct ExpressionEngine {
  /// Canonical snapshot handed to the model rules, keyed by channel ID.
  struct Output {
    var values = [String: Float]()
    var confidence = [String: Float]()
    var validity = [String: ExpressionValidity]()
    /// Channels driven by fresh face or audio input. Idle motions leave these alone.
    var tracked = Set<String>()
    var gestures = [String: Float]()
    var actions = [String: Float]()
    var faceWeight: Float = 0
    /// Why an input is absent or degraded, for the input status display.
    var reasons = Set<String>()
  }
  enum Timing {
    /// Face loss: hold 150 ms, decay by 500 ms, then move to audio and idle motion by 2 s.
    static let hold: Double = 0.15, decay: Double = 0.5, idle: Double = 2
    /// A re-detected face returns over about 200 ms.
    static let recover: Double = 0.2
    static let freshFace: Double = 0.05, maxFaceAge: Double = 0.3
    static func smooth(_ x: Float) -> Float {
      let u = unit(x)
      return u * u * (3 - 2 * u)
    }
    /// Weight of the last face pose after it has been lost for `seconds`.
    static func decay(_ seconds: Double) -> Float {
      let u = (seconds - hold) / (decay - hold)
      return u <= 0 ? 1 : u >= 1 ? 0 : 1 - smooth(Float(u))
    }
  }

  /// Common channels each style or event estimate strengthens.
  private static let effects: [(String, [String])] = [
    (InferenceChannel.smile, ["face.smile"]), (InferenceChannel.surprise, ["face.surprise"]),
    (InferenceChannel.confusion, ["face.confusion"]),
    (InferenceChannel.laugh, ["face.smile", "face.eyeLSmile", "face.eyeRSmile"]),
  ]

  /// Neutral pose of the fourteen standard channels: eyes open, everything else at rest.
  static let neutral: [String: Float] = Dictionary(uniqueKeysWithValues: Channel.all.map { ($0.id, $0.eye ? 1 : 0) })

  private struct Generation: Equatable {
    var session: UUID, epoch: UInt64
  }
  private(set) var output = Output()
  private var generation: Generation?
  private var order = FrameOrder()
  private var stamp: Int64?
  private var voice: (epoch: UInt64, source: String?)?
  private var faceStamp: Int64?
  private var hadFace = false
  private var face: [String: Float]?
  private var held: [String: Float]?
  private var lostAt: Int64?
  private var lossOptions: TrackingOptions?
  private var exiting = false
  private var drinking = false
  private func lossWeight(_ t: Int64) -> Float {
    guard let lostAt else { return 0 }
    if exiting && lossOptions?.holdOcclusion == true { return 1 }
    let age = Double(t - lostAt) / 1e6
    guard let options = lossOptions else { return Timing.decay(age) }
    return 1 - options.release(at: age, drinking: drinking)
  }
  private var resume: (from: [String: Float], at: Int64, contribution: Float)?
  private var approach = [String: Float]()
  private var head = Array(repeating: OneEuro(minCutoff: 2, beta: 0.03), count: 3)
  private var gaze = Array(repeating: OneEuro(minCutoff: 2.5, beta: 0.6), count: 2)
  private var body: SIMD3<Float>?
  private var saccade = SIMD2<Float>.zero
  private var speech: (high: Bool, since: Int64)?
  private var nod: Float = 0
  private var audioOpen = Approach()
  private var gestures = [String: GestureState]()

  /// Forgets every input. The next frame starts as if the engine were new.
  mutating func reset() { self = ExpressionEngine() }

  /// Evaluates one frame. Returns false without touching any state when the frame is old
  /// or repeated within its generation, so the newest values keep priority.
  @discardableResult
  mutating func evaluate(_ input: InputFrame, _ settings: ExpressionSettings,
                         _ adjustments: [String: Adjustment] = [:], rounding: Bool = false, tracking: TrackingOptions? = nil) -> Bool {
    let t = input.captureTime
    let next = Generation(session: input.sessionID, epoch: input.epoch)
    guard order.accept(input) else { return false }
    let gap = stamp.map { max(0, Double(t - $0) / 1e6) } ?? 0
    if generation != next { regenerate(t, gap: gap) }
    if let voice, voice != (input.audioEpoch, input.audioSource) { revoice(settings) }
    voice = (input.audioEpoch, input.audioSource)
    generation = next
    stamp = t
    if input.faceMissing && lostAt == nil && held != nil {
      lossOptions = tracking ?? TrackingOptions()
      drinking = input.mouthCover > 0.5
    }
    if input.faceMissing { exiting = input.visibility > 0 && input.visibility < 1 && tracking?.fadeExit != false }
    output = frame(input, gap: gap, dt: Float(min(1, gap)), settings, adjustments, rounding: rounding, smoothReturn: tracking?.smoothReturn != false)
    return true
  }

  /// The input source changed. Nothing measured by the previous source is held, no effect
  /// carries over and the filter derivative history starts again.
  private mutating func regenerate(_ t: Int64, gap: Double) {
    exiting = false
    lossOptions = nil
    // Fresh filters: neither a position nor a held gaze of the old source survives.
    let initial = ExpressionEngine()
    head = initial.head
    gaze = initial.gaze
    approach.removeAll()
    face = nil
    faceStamp = nil
    body = nil
    gestures.removeAll()
    speech = nil
    nod = 0
    audioOpen.reset()
    // With no earlier face there is nothing to cross-fade from, so the first one is immediate.
    // A loss already under way keeps its age, so a faded pose never comes back. The age is
    // carried as a duration because a new source may count time from another origin.
    let age = lostAt.flatMap { since in stamp.map { Double($0 - since) / 1e6 + gap } } ?? max(Timing.hold, gap)
    lostAt = held == nil ? nil : t - Int64(age * 1e6)
    resume = nil
    hadFace = false
  }

  /// The microphone changed. Only what was heard is discarded; face and physics carry on.
  private mutating func revoice(_ settings: ExpressionSettings) {
    speech = nil
    nod = 0
    audioOpen.reset()
    for g in settings.gestures
    where ["audio.", "inference.", "face.mouthOpen", "ParamMouthOpenY"].contains(where: { g.input.hasPrefix($0) }) {
      gestures[g.id] = nil
    }
  }

  private func lost(_ t: Int64) -> [String: Float] {
    let weight = lossWeight(t)
    guard let held else { return Self.neutral }
    var result = Self.neutral.merging(held.blended([:], 1 - weight)) { _, b in b }
    if let lostAt, lossOptions?.holdOcclusion == true {
      let age = Double(t - lostAt) / 1e6
      for key in ["ParamEyeLOpen", "ParamEyeROpen", "face.eyeLOpen", "face.eyeROpen",
        "face.blinkL", "face.blinkR", "face.winkLeft", "face.winkRight", "arkit.eyeBlinkLeft",
        "arkit.eyeBlinkRight", "face.mouthOpen", "ParamMouthOpenY", "arkit.jawOpen", "face.jawOpen", "arkit.tongueOut"] {
        if let v = result[key] { result[key] = TrackingOptions.transient(v, key: key, age: age) }
      }
    }
    return result
  }

  private static func neutral(_ id: String) -> Float { ExpressionChannel.dictionary[id]?.neutral ?? 0 }

  private mutating func frame(_ input: InputFrame, gap: Double, dt: Float, _ s: ExpressionSettings,
                              _ adjustments: [String: Adjustment], rounding: Bool, smoothReturn: Bool) -> Output {
    let t = input.captureTime
    var values = [String: Float](minimumCapacity: input.values.count)
    for (id, raw) in input.values {
      if let v = ExpressionChannel.validate(id, raw) { values[id] = v }
    }
    // 1. Front, gaze and neutral expression are corrected individually, before any curve.
    for (id, n) in s.neutral where values[id] != nil && n.isFinite {
      values[id]! -= n
      if let c = ExpressionChannel.dictionary[id], c.kind != .standard {
        values[id] = min(c.high, max(c.low, values[id]!))
      }
    }
    let age = input.faceTime.map { Double(t - $0) / 1e6 }
    let present = age.map { $0 <= Timing.maxFaceAge && ExpressionChannel.hasFace(values) } ?? false

    // 2. Face loss and recovery (§5). A re-detected face cross-fades in over about 200 ms,
    //    so neither a loss nor a return jumps. Frames skipped for longer than the hold
    //    count as a loss, which covers a route change or a stalled queue.
    var reseed = false
    if present {
      // Skipped frames age the last pose just as observed loss does.
      if lostAt == nil, hadFace, gap > Timing.hold { lostAt = t - Int64(gap * 1e6) }
      if lostAt != nil {
        let contribution = lossOptions == nil ? 0 : lossWeight(t)
        // ARKit may briefly report its rest coefficients when it reacquires a face.
        let settling = lossOptions?.holdOcclusion == true && t - (lostAt ?? t) > 200_000
        let lead = settling ? -90_000 : contribution > 0 ? min(33_333, input.duration) : 0
        resume = smoothReturn ? (lost(t), t - lead, contribution) : nil
        exiting = false
        lostAt = nil
        lossOptions = nil
        reseed = true
      }
    } else if lostAt == nil {
      lostAt = t - Int64((hadFace ? gap : Timing.hold) * 1e6)
      resume = nil
    }
    if present, reseed || input.faceTime != faceStamp {
      var measured = Self.synthesize(values, adjustments, gain: s.preset.gain, rounding: rounding, personalJaw: input.personalJaw)
      // Preserve the original blend shapes for custom mappings and older senders.
      if input.measuredGaze {
        if let x = values["ParamEyeBallX"] { measured["face.gazeX"] = min(1, max(-1, x)) }
        if let y = values["ParamEyeBallY"] { measured["face.gazeY"] = min(1, max(-1, y)) }
      }
      for (id, n) in s.neutral where measured[id] != nil && values[id] == nil && n.isFinite {
        measured[id] = min(1, max(-1, measured[id]! - n))
      }
      let since = faceStamp.map { Float(min(0.5, max(0, Double(input.faceTime! - $0) / 1e6))) } ?? 0
      face = filter(measured, dt: reseed ? 0 : since, reseed: reseed, adjustments)
      faceStamp = input.faceTime
    }
    var weight: Float
    var pose: [String: Float]
    if present {
      let current = face ?? [:]
      if let r = resume {
        let blend = Timing.smooth(Float(Double(t - r.at) / 1e6 / Timing.recover))
        pose = r.from.blended(current, blend)
        weight = r.contribution + (1 - r.contribution) * blend
        if blend >= 1 { resume = nil }
      } else {
        weight = 1
        pose = current
      }
      held = pose
      for (id, c) in input.confidence where pose[id] != nil {
        pose[id] = Self.neutral(id) + (pose[id]! - Self.neutral(id)) * unit(c)
      }
    } else {
      weight = lossWeight(t)
      pose = lost(t)
    }
    let lostFor = lostAt.map { Double(t - $0) / 1e6 } ?? 0
    let idleBlend = present ? 0 : held == nil ? 1 : Timing.smooth(Float((max(lostFor, Timing.decay) - Timing.decay) / (Timing.idle - Timing.decay)))

    // 6. Added motions. Each one weakens where the person is already moving.
    let intensity = unit(s.intensity) * s.preset.idle
    let period = s.period.isFinite ? max(0.5, Double(s.period)) : 3.7
    let phase = Double(t) / 1e6 / period * 2 * Double.pi
    let breath: Float = 0.5 + 0.5 * unit(s.breath) * intensity * Float(sin(phase))
    let gazeSpeed = gaze.map { abs($0.slope) }.max() ?? 0
    let headSpeed = head.map { abs($0.slope) }.max() ?? 0
    let moving = unit(max(gazeSpeed / 1.5, headSpeed / 60))
    let wander = intensity * unit(s.saccade) * (1 - moving) * (0.35 + 0.65 * idleBlend)
    let bucket = UInt64(max(0, t)) / 400_000
    let rest = noise(mix(bucket)) > -0.3
    let target = SIMD2<Float>(rest ? noise(mix(bucket * 2 + 1)) : 0, rest ? noise(mix(bucket * 2 + 2)) : 0) * wander
    saccade += (target - saccade) * (dt > 0 ? 1 - exp(-dt / 0.04) : 1)
    // Decays first, so the frame that ends an utterance starts the nod at its full length.
    nod *= dt > 0 ? exp(-dt / 0.25) : 1
    if let p = values["audio.speech"] {
      if p >= 0.6 {
        if speech?.high != true { speech = (true, t) }
      } else if p < 0.3 {
        if let h = speech, h.high, Double(t - h.since) >= 0.25e6 { nod = 1 }
        speech = (false, t)
      }
    } else {
      speech = nil
    }
    let nodding = intensity * idleBlend * sin(.pi * nod)
    let angles = SIMD3<Float>(pose["ParamAngleX"] ?? 0, pose["ParamAngleY"] ?? 0, pose["ParamAngleZ"] ?? 0)
    let tau = unit(s.bodyLag) * intensity
    let lag = dt <= 0 ? 0 : tau <= 0 ? 1 : 1 - exp(-dt / tau)
    let followed = body.map { $0 + (angles - $0) * lag } ?? angles
    body = followed
    pose["ParamAngleX"] = angles.x - 0.4 * nodding
    pose["ParamAngleY"] = angles.y - 1.2 * nodding
    pose["ParamEyeBallX"] = (pose["ParamEyeBallX"] ?? 0) + saccade.x
    pose["ParamEyeBallY"] = (pose["ParamEyeBallY"] ?? 0) + saccade.y * 0.6
    pose["face.gazeX"] = (pose["face.gazeX"] ?? 0) + saccade.x
    pose["face.gazeY"] = (pose["face.gazeY"] ?? 0) + saccade.y * 0.6
    for (i, id) in ["ParamBodyAngleX", "ParamBodyAngleY", "ParamBodyAngleZ"].enumerated() {
      let c = Channel.byID[id]!
      pose[id] = (adjustments[id] ?? c.initial).correct(followed[i], c)
    }

    // 3. Face and audio of the same time give one opening (§5).
    let audio = LipSync.audio(values, input.confidence, share: s.lipSync)
    if let a = audio?.open, dt > 0 {
      audioOpen.step(a, tau: 0.01, dt: dt)
    } else if audio == nil {
      audioOpen.reset()
    }
    var lip = audio
    lip?.open = audioOpen.value ?? audio?.open ?? 0
    // Estimates apply after smoothing, so no engine state outlives their expiry.
    var estimated = [String: Float]()
    if var refined = lip {
      let measuredClose = refined.close
      LipSync.refine(&refined, values, input.confidence)
      lip = refined
      if refined.close > measuredClose {
        pose["face.lipClose"] = max(pose["face.lipClose"] ?? 0, refined.close)
        estimated["face.lipClose"] = input.confidence[InferenceChannel.lipClose]
      }
    }
    // Lip shape: the face keeps all but the audio share while it is tracked.
    if audio != nil, (values["audio.speech"] ?? 0) >= 0.6 {
      for (source, id) in [(InferenceChannel.lipRound, "face.lipRound"), (InferenceChannel.lipWidth, "face.lipWidth")] {
        guard let p = LipSync.proposal(source, values, input.confidence) else { continue }
        let kept = pose[id] == nil ? 0 : weight * (1 - unit(s.lipSync))
        let old = pose[id] ?? 0
        pose[id] = old + (p.value - old) * p.confidence * (1 - kept)
        estimated[id] = p.confidence
      }
    }
    // Overlapping effects take the stronger one per part; a measured smile is never lowered.
    for (source, targets) in Self.effects {
      guard let p = LipSync.proposal(source, values, input.confidence) else { continue }
      for id in targets where p.value > (pose[id] ?? 0) {
        pose[id] = p.value
        estimated[id] = p.confidence
      }
    }
    let sigh = LipSync.proposal(InferenceChannel.sigh, values, input.confidence)?.value ?? 0
    let heard = pose["face.mouthOpen"] != nil || audio != nil
    let open = LipSync.opening(face: pose["face.mouthOpen"] ?? 0, faceWeight: pose["face.mouthOpen"] == nil ? 0 : (1 - unit(s.lipSync)) * weight,
                               faceClose: pose["face.lipClose"], audio: lip) * (1 - input.mouthCover)
    let mouth = Channel.byID["ParamMouthOpenY"]!
    pose["face.mouthOpen"] = open
    pose["ParamMouthOpenY"] = (adjustments["ParamMouthOpenY"] ?? mouth.initial).correct(open, mouth)

    // Gestures read the finished channels. Nothing starts while tracking is lost or
    // recovering, and only one gesture of a group runs at a time.
    var out = Output()
    out.faceWeight = weight
    var next = [String: GestureState](minimumCapacity: s.gestures.count)
    let allow = present && resume == nil
    for g in s.gestures {
      var state = gestures[g.id] ?? GestureState()
      let busy = !g.group.isEmpty && s.gestures.contains {
        $0.id != g.id && $0.group == g.group && (next[$0.id]?.phase ?? gestures[$0.id]?.phase) == .active
      }
      let facial = ExpressionChannel.dictionary[g.input]?.followsFace == true
      if !allow { state.cancelHold() }
      // Two can only run at once after the settings regroup them; the earlier one keeps the group.
      if !g.group.isEmpty, s.gestures.contains(where: { $0.id != g.id && $0.group == g.group && next[$0.id]?.phase == .active }) {
        state.yield(at: t)
      }
      // A stale face sample must not keep a facial gesture running after the loss.
      let seen = pose[g.input] ?? (facial && !present ? nil : values[g.input])
      state.step(g, input: seen, at: t, dt: dt, allow: allow && !busy)
      next[g.id] = state
      out.gestures[g.id] = state.fade
      if !g.action.isEmpty { out.actions[g.action, default: 0] = max(out.actions[g.action] ?? 0, state.fade) }
    }
    gestures = next
    for (name, action) in s.actions {
      // "manual.always" is the user's explicit, constant choice. Nothing sets it by default.
      let amount = name == "manual.always" ? 1 : pose[name] ?? (present || name.hasPrefix("audio.") || name.hasPrefix("inference.") ? values[name] : nil)
      if let v = amount, !action.isEmpty { out.actions[action] = max(out.actions[action] ?? 0, unit(v)) }
    }
    if present, weight >= 0.5, age! <= Timing.maxFaceAge / 2 {
      out.tracked = Set(pose.keys.filter { ExpressionChannel.dictionary[$0]?.followsFace == true })
    }
    if (lip?.weight ?? 0) > 0.05 { out.tracked.formUnion(["face.mouthOpen", "ParamMouthOpenY"]) }

    for (id, v) in pose {
      out.values[id] = v
      out.confidence[id] = present ? unit(input.confidence[id] ?? 1) : 0
      out.validity[id] = present ? .valid : held == nil ? .missing : weight <= 0 ? .expired : .interrupted
    }
    for (id, c) in estimated {
      out.confidence[id] = unit(c)
      out.validity[id] = .valid
    }
    for (id, v) in values {
      let kind = ExpressionChannel.dictionary[id]?.kind
      guard kind == .audio || kind == .inferred else { continue }
      out.values[id] = v
      out.confidence[id] = unit(input.confidence[id] ?? 1)
      out.validity[id] = .valid
    }
    // Without a jaw or a voice the mouth rests closed, which is not a measurement.
    if present, !heard {
      for id in ["face.mouthOpen", "ParamMouthOpenY"] {
        out.confidence[id] = 0
        out.validity[id] = .missing
      }
    }
    out.values["ParamBreath"] = max(breath, sigh)
    // While a sigh drives the breath, the idle motion hands the parameter over.
    if sigh > 0 { out.tracked.insert("ParamBreath") }
    out.values["idle.saccadeX"] = saccade.x
    out.values["idle.saccadeY"] = saccade.y
    out.values["idle.nod"] = nod
    if !present {
      out.reasons.insert(held == nil ? "顔を検出できません" : "顔の追跡が途切れています")
    } else if !values.keys.contains(where: { $0.hasPrefix("arkit.") }) {
      out.reasons.insert("14チャンネルの旧形式入力")
    }
    if audio == nil {
      out.reasons.insert("音声入力なし")
    } else if unit(input.confidence["audio.open"] ?? 1) < 0.5 {
      out.reasons.insert("音声特徴が更新されていません")
    }
    hadFace = present
    return out
  }

  /// 5. Filters the measured channels. Head and gaze use One Euro, so the v0.1 fixed
  /// smoothing is not applied to them a second time. Eyes and mouth use a short time constant.
  private mutating func filter(_ m: [String: Float], dt: Float, reseed: Bool,
                               _ adjustments: [String: Adjustment]) -> [String: Float] {
    var out = [String: Float](minimumCapacity: m.count)
    func corrected(_ id: String, _ x: Float) -> Float {
      let c = Channel.byID[id]!
      let r = ExpressionChannel.dictionary[id]!
      return min(r.high, max(r.low, (adjustments[id] ?? c.initial).correct(x, c)))
    }
    let turn = Approach.cutoffScale((adjustments["ParamAngleX"] ?? Channel.byID["ParamAngleX"]!.initial).response)
    for (i, id) in ["ParamAngleX", "ParamAngleY", "ParamAngleZ"].enumerated() {
      head[i].minCutoff = 2 * turn
      head[i].beta = 0.03 * turn
      if reseed { head[i].reset(to: m[id]) }
      guard let x = m[id] else { continue }
      out[id] = corrected(id, reseed ? x : head[i].filter(x, dt: dt))
    }
    for (i, id) in ["ParamEyeBallX", "ParamEyeBallY"].enumerated() {
      let glance = Approach.cutoffScale((adjustments[id] ?? Channel.byID[id]!.initial).response)
      gaze[i].minCutoff = 2.5 * glance
      gaze[i].beta = 0.6 * glance
      let name = "face.gaze" + id.suffix(1)
      if reseed { gaze[i].reset(to: m[name]) }
      // 2. Both eyes closed: the gaze seen just before is kept.
      guard let x = m[name].map({ gaze[i].filter($0, dt: dt) }) ?? gaze[i].value else { continue }
      out[name] = x
      out[id] = corrected(id, x)
    }
    for (id, x) in m where out[id] == nil {
      guard x.isFinite else { continue }
      let tau = Self.tau(id, adjustments)
      if reseed || tau <= 0 {
        approach[id] = x
        out[id] = x
      } else if let old = approach[id], dt > 0 {
        let y = old + (x - old) * (1 - exp(-dt / tau))
        approach[id] = y
        out[id] = y
      } else if approach[id] == nil || dt > 0 {
        approach[id] = x
        out[id] = x
      } else {
        out[id] = approach[id]!
      }
    }
    return out
  }

  private static func tau(_ id: String, _ adjustments: [String: Adjustment]) -> Float {
    if let c = Channel.byID[id] { return Approach.tau((adjustments[id] ?? c.initial).response) }
    switch ExpressionChannel.dictionary[id]?.group {
    case "目": return 0.015
    case "口", "口角", "唇", "顎", "舌": return 0.02
    case "眉", "頬", "鼻": return 0.03
    case "表情": return 0.08
    default: return 0.03
    }
  }

  /// Channels a preset scales around their neutral value.
  private static let expressive = [
    "face.mouthForm", "face.mouthCornerL", "face.mouthCornerR", "face.browLInner", "face.browLOuter",
    "face.browRInner", "face.browROuter", "face.eyeLSmile", "face.eyeRSmile", "face.eyeLWide", "face.eyeRWide",
    "face.cheek", "face.smile", "face.surprise", "face.confusion",
  ]

  /// 3 and 4. Turns measured coefficients into model-independent channels. A coefficient
  /// that is absent falls back to the v0.1 channel where one exists and is otherwise left
  /// out, so a missing value never reads as zero. Positive X is the person's own left.
  static func synthesize(_ v: [String: Float], _ adjustments: [String: Adjustment], gain: Float,
                         rounding: Bool, personalJaw: Bool = false) -> [String: Float] {
    let gain = gain.isFinite && gain > 0 ? gain : 1
    let sides: [(s: String, word: String, blink: String, squint: String, wide: String, open: String, out: String,
                 inside: String, up: String, down: String)] = [
      ("L", "Left", "eyeBlinkLeft", "eyeSquintLeft", "eyeWideLeft", "ParamEyeLOpen", "eyeLookOutLeft",
       "eyeLookInLeft", "eyeLookUpLeft", "eyeLookDownLeft"),
      ("R", "Right", "eyeBlinkRight", "eyeSquintRight", "eyeWideRight", "ParamEyeROpen", "eyeLookOutRight",
       "eyeLookInRight", "eyeLookUpRight", "eyeLookDownRight"),
    ]
    func a(_ name: String) -> Float? { v["arkit." + name] }
    func bound(_ id: String) -> ClosedRange<Float> {
      let c = ExpressionChannel.dictionary[id]!
      return c.low...c.high
    }
    func shaped(_ id: String, _ raw: Float) -> Float {
      let c = Channel.byID[id]!
      let x = (adjustments[id] ?? c.initial).correct(raw, c) * gain
      return min(bound(id).upperBound, max(bound(id).lowerBound, x))
    }
    func trimmed(_ x: Float) -> Float { min(1, max(-1, x)) }
    var m = [String: Float]()

    // 口角: each corner rises with its smile coefficient and drops with its frown coefficient.
    let smileL = a("mouthSmileLeft"), smileR = a("mouthSmileRight")
    let frownL = a("mouthFrownLeft"), frownR = a("mouthFrownRight")
    let legacyForm = v["ParamMouthForm"]
    let corners = smileL != nil && smileR != nil && frownL != nil && frownR != nil
    let up: Float = corners ? unit((smileL! + smileR!) / 2) : unit((legacyForm ?? 0) / 2)
    let down: Float = corners ? unit((frownL! + frownR!) / 2) : unit(-(legacyForm ?? 0) / 2)
    let round = a("mouthFunnel") != nil || a("mouthPucker") != nil ? max(a("mouthFunnel") ?? 0, a("mouthPucker") ?? 0) : nil
    if let round { m["face.lipRound"] = round }
    var shape = up - down
    if rounding, let round { shape = up - max(down, round) }
    let shaping = corners || legacyForm != nil
    if shaping { m["face.mouthForm"] = shape }
    if corners {
      m["face.mouthCornerL"] = smileL! - frownL!
      m["face.mouthCornerR"] = smileR! - frownR!
    } else if legacyForm != nil {
      m["face.mouthCornerL"] = shape
      m["face.mouthCornerR"] = shape
    }
    if shaping { m["ParamMouthForm"] = shaped("ParamMouthForm", shape * 2) }
    let jaw = a("jawOpen") ?? v["ParamMouthOpenY"]
    let close = a("mouthClose")
    if let jaw { m["face.jawOpen"] = unit(jaw) }
    if let close { m["face.lipClose"] = close }
    if let jaw { m["face.mouthOpen"] = LipSync.lipOpening(jaw: unit(jaw), close: close, input: v, personalJaw: personalJaw) }
    if let x = a("jawForward") { m["face.jawForward"] = x }
    let sideways = a("jawLeft").flatMap { x in a("jawRight").map { x - $0 } }
    if let sideways { m["face.jawShift"] = sideways }
    if let l = a("mouthLeft"), let r = a("mouthRight") {
      m["face.mouthShift"] = trimmed(l - r + 0.5 * (sideways ?? 0))
    }
    if let x = a("tongueOut") { m["face.tongueOut"] = x }
    if let x = a("mouthStretchLeft"), let y = a("mouthStretchRight") {
      m["face.lipWidth"] = trimmed((x + y) / 2 - (m["face.lipRound"] ?? 0))
    }

    // 眉頭・眉尻: the inner brow follows the shared inner raise, the outer one its own.
    let inner = a("browInnerUp"), downLeft = a("browDownLeft"), downRight = a("browDownRight")
    let outerL = a("browOuterUpLeft"), outerR = a("browOuterUpRight")
    let legacyL = v["ParamBrowLY"], legacyR = v["ParamBrowRY"]
    func brow(_ inner: Float?, _ down: Float?, _ legacy: Float?) -> Float? {
      if let inner, let down { return inner - down }
      return legacy
    }
    let left = brow(inner, downLeft, legacyL), right = brow(inner, downRight, legacyR)
    if let left {
      m["face.browLInner"] = trimmed(left)
      m["ParamBrowLY"] = shaped("ParamBrowLY", left)
    }
    if let right {
      m["face.browRInner"] = trimmed(right)
      m["ParamBrowRY"] = shaped("ParamBrowRY", right)
    }
    if let outerL, let downLeft { m["face.browLOuter"] = trimmed(outerL - downLeft) }
    if let outerR, let downRight { m["face.browROuter"] = trimmed(outerR - downRight) }

    // 目: a squint narrows the opening slightly and makes the smiling eye.
    var open: [String: Float] = [:]
    var blink: [String: Float] = [:]
    for e in sides {
      let b = a(e.blink), squint = a(e.squint)
      let o = b.map { (1 - $0) * (1 - 0.35 * (squint ?? 0)) } ?? v[e.open] ?? 1
      open[e.s] = unit(o)
      m["face.eye\(e.s)Open"] = unit(o)
      m[e.open] = shaped(e.open, o)
      if let b {
        blink[e.s] = b
        m["face.blink\(e.s)"] = b
      }
      if let squint {
        m["face.eye\(e.s)Squint"] = squint
        m["face.eye\(e.s)Smile"] = unit(squint * (0.6 + 0.4 * up))
      }
      if let w = a(e.wide) { m["face.eye\(e.s)Wide"] = w }
    }
    for e in sides {
      let other = e.s == "L" ? "R" : "L"
      if let b = blink[e.s] {
        m["face.wink\(e.word)"] = b * (1 - (blink[other] ?? 0))
      } else if v[e.open] != nil, let o = open[e.s], let p = open[other] {
        m["face.wink\(e.word)"] = (1 - o) * p
      }
    }
    // 視線: the closed side counts less. The left eye looks out toward the person's left.
    var gx: Float = 0, gy: Float = 0, total: Float = 0
    for e in sides {
      guard let o = a(e.out), let i = a(e.inside), let u = a(e.up), let d = a(e.down) else { continue }
      let w = (open[e.s] ?? 1) * (open[e.s] ?? 1)
      gx += (e.s == "L" ? o - i : i - o) * w
      gy += (u - d) * w
      total += w
    }
    if total > 0.02 {
      m["face.gazeX"] = gx / total
      m["face.gazeY"] = gy / total
    } else if v["ParamEyeBallX"] != nil || v["ParamEyeBallY"] != nil,
              (open["L"] ?? 0) * (open["L"] ?? 0) + (open["R"] ?? 0) * (open["R"] ?? 0) > 0.02 {
      if let x = v["ParamEyeBallX"] { m["face.gazeX"] = trimmed(x) }
      if let y = v["ParamEyeBallY"] { m["face.gazeY"] = trimmed(y) }
    }

    // 頬・鼻
    if let x = a("cheekSquintLeft"), let y = a("cheekSquintRight") { m["face.cheek"] = max(x, y) }
    if let x = a("cheekPuff") { m["face.cheekPuff"] = x }
    if let x = a("noseSneerLeft"), let y = a("noseSneerRight") { m["face.noseSneer"] = max(x, y) }

    // 頭・体の追従 is completed by the caller; position is kept in metres here.
    for id in ["ParamAngleX", "ParamAngleY", "ParamAngleZ"] {
      if let x = v[id] { m[id] = x }
    }
    for (axis, id) in [("X", "head.x"), ("Y", "head.y"), ("Z", "head.z")] {
      if let x = v[id] { m["face.shift" + axis] = trimmed(x / 0.25) }
    }

    // 4. Expressions are continuous values. A smile needs raised corners, so a blink or
    //    a cheek raise alone never produces one; surprise needs raised brows.
    let cheek = m["face.cheek"] ?? 0
    let narrowed = max(a("eyeSquintLeft") ?? 0, a("eyeSquintRight") ?? 0)
    let wide = max(a("eyeWideLeft") ?? 0, a("eyeWideRight") ?? 0)
    let raised: Float = inner ?? max(legacyL ?? 0, legacyR ?? 0)
    let skewed = downLeft != nil && downRight != nil ? abs(downLeft! - downRight!) : abs((left ?? 0) - (right ?? 0))
    m["face.smile"] = Timing.smooth((up - 0.1) / 0.25) * min(1, 0.55 * up + 0.25 * cheek + 0.20 * narrowed)
    m["face.surprise"] = Timing.smooth((raised - 0.1) / 0.15) * min(1, 0.45 * unit(raised) + 0.35 * wide + 0.20 * unit(jaw ?? 0))
    let cue = unit(0.6 * down + 0.6 * (round ?? 0) + 0.4 * abs(m["face.mouthShift"] ?? 0))
    m["face.confusion"] = unit((skewed - 0.2) / 0.5) * (0.6 + 0.4 * cue)

    if gain != 1 {
      for id in expressive {
        guard let x = m[id] else { continue }
        let n = ExpressionChannel.dictionary[id]!.neutral
        m[id] = min(1, max(-1, n + (x - n) * gain))
      }
    }
    return m
  }
}
