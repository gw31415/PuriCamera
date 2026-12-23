import Foundation

struct InferenceOptions: Codable, Equatable {
  struct Option: Codable, Equatable {
    var enabled = false
    var strength: Float = 0.6
  }
  var voiceShape = Option(), style = Option(), events = Option()
  subscript(_ feature: InferenceFeature) -> Option {
    get {
      switch feature {
      case .voiceShape: return voiceShape
      case .style: return style
      case .events: return events
      }
    }
    set {
      switch feature {
      case .voiceShape: voiceShape = newValue
      case .style: style = newValue
      case .events: events = newValue
      }
    }
  }
}

/// Runs the opted-in providers beside the v0.3 path. Confined to one serial queue (`work`
/// in the app). Nothing but the options is persisted.
final class Inference {
  static let shared = Inference()
  static let outputs: [String: Int] = [
    InferenceFeature.voiceShape.rawValue: 1, InferenceFeature.style.rawValue: 1,
  ]
  static let channels = [
    InferenceChannel.mouthOpen, InferenceChannel.lipRound, InferenceChannel.lipWidth,
    InferenceChannel.lipClose, InferenceChannel.smile, InferenceChannel.surprise,
    InferenceChannel.confusion, InferenceChannel.laugh, InferenceChannel.sigh,
  ]
  /// No detector has met the timing and held-out accuracy conditions of §10.4.
  static let eventsUnavailable =
    "笑い声・ため息の認識精度と反応の速さを確認できていないため、この版では利用できません。"
  static let key = "inference.options.v1"
  /// Total deadline from the target time to use (§6).
  static let deadline: Int64 = 120_000
  static let cooldown = 5.0
  /// Seconds after which an unanswered `prepare` counts as failed.
  static let prepareTimeout = 5.0

  private final class Slot {
    enum Load: Equatable {
      case unloaded, loading, ready
      case failed(String)
    }
    let provider: InferenceProvider
    var load = Load.unloaded
    /// Changes on release, so that answers for released work are ignored.
    var ticket: UInt64 = 0
    var running = false
    var stalled = false
    var began = 0.0
    var loadBegan = 0.0
    /// Generation of the running request.
    var sent: UInt64 = 0
    var pending: InputFrame?
    var latest: InferenceResult?
    var cooldownUntil = 0.0
    var note = "入力待ち"
    var lastApplied: Int64?
    init(_ provider: InferenceProvider) { self.provider = provider }
  }

  // A short visual confirmation only. Never extend the life of a pose or audio frame.
  var onFeedback: ((Set<InferenceFeature>) -> Void)? { didSet { onFeedback?(feedback) } }
  private(set) var feedback: Set<InferenceFeature> = []
  var onStatus: (([InferenceFeature: String]) -> Void)? { didSet { onStatus?(status) } }
  private(set) var status: [InferenceFeature: String] = [:]
  var options: InferenceOptions {
    didSet {
      guard options != oldValue else { return }
      defaults?.set(try? JSONEncoder().encode(options), forKey: Self.key)
      for (feature, slot) in slots where oldValue[feature].enabled && !options[feature].enabled {
        release(slot)
      }
      publish()
    }
  }

  private let defaults: UserDefaults?
  private let clock: () -> Double
  private let constrained: () -> Bool
  private var slots: [InferenceFeature: Slot] = [:]
  private var negotiated: [String: Int]?
  private var generation: UInt64 = 0
  private var history: (session: UUID, epoch: UInt64, audio: UInt64, source: String?, time: Int64)?
  private var active: [String: InferenceEvent] = [:]
  private var ended: [String] = []
  private var hot = false

  /// Pass nil defaults to keep options in memory (checks).
  init(
    providers: [InferenceProvider] = [VoiceShapeProvider(), StyleProvider()],
    defaults: UserDefaults? = .standard,
    clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
    constrained: @escaping () -> Bool = {
      let state = ProcessInfo.processInfo.thermalState
      return state == .serious || state == .critical
    }
  ) {
    self.defaults = defaults
    self.clock = clock
    self.constrained = constrained
    options =
      defaults?.data(forKey: Self.key).flatMap {
        try? JSONDecoder().decode(InferenceOptions.self, from: $0)
      } ?? InferenceOptions()
    for p in providers { slots[p.info.feature] = Slot(p) }
    publish()
  }

  /// nil permits standalone use; a peer only receives the schema versions it agreed to.
  func configure(negotiated: [String: Int]?) {
    guard negotiated != self.negotiated else { return }
    self.negotiated = negotiated
    reset()
  }

  /// Discards every window, result and event. Late completions are ignored.
  func reset() {
    generation &+= 1
    history = nil
    active = [:]
    ended = []
    slots.values.forEach(clear)
    publish()
  }

  private func clear(_ slot: Slot) {
    slot.pending = nil
    slot.latest = nil
    slot.note = "入力待ち"
    slot.lastApplied = nil
    if slot.provider.info.feature == .events { active = [:] }
    slot.provider.reset()
  }

  private func release(_ slot: Slot) {
    clear(slot)
    guard slot.load != .unloaded else { return }
    slot.ticket &+= 1
    slot.load = .unloaded
    slot.running = false
    slot.stalled = false
    slot.cooldownUntil = 0
    slot.provider.release()
  }

  private func prepare(_ slot: Slot) {
    slot.load = .loading
    slot.loadBegan = clock()
    let ticket = slot.ticket
    slot.provider.prepare { [weak self, weak slot] problem in
      guard let self, let slot, slot.ticket == ticket, slot.load == .loading else { return }
      slot.load = problem.map(Slot.Load.failed) ?? .ready
      self.publish()
    }
  }

  /// Whether the Mac should be asked to estimate voice shape for its microphone.
  var wantsVoiceShape: Bool {
    guard options.voiceShape.enabled, let slot = slots[.voiceShape] else { return false }
    return permitted(slot) && !constrained()
  }

  private func permitted(_ slot: Slot) -> Bool {
    let info = slot.provider.info
    return negotiated.map { $0[info.feature.rawValue] == info.version } ?? true
  }

  /// Adds `inference.` channels to the frame. With nothing enabled the frame is untouched.
  func process(_ input: inout InputFrame) {
    let enabled = InferenceFeature.allCases.filter { options[$0].enabled && slots[$0] != nil }
    guard !enabled.isEmpty else { return }
    // Times that cannot be compared start nothing and apply nothing.
    guard clock().isFinite, input.captureTime >= 0, input.faceTime ?? 0 >= 0 else {
      return reset()
    }
    if let h = history,
      h.session != input.sessionID || h.epoch != input.epoch || h.audio != input.audioEpoch
        || h.source != input.audioSource || input.captureTime < h.time
        || input.captureTime - h.time > 500_000
    {
      reset()
    }
    history = (input.sessionID, input.epoch, input.audioEpoch, input.audioSource, input.captureTime)
    let heat = constrained()
    if heat != hot {
      hot = heat
      if heat { reset() }
    }
    guard !hot else { return publish() }
    for feature in enabled {
      let slot = slots[feature]!
      let info = slot.provider.info
      guard permitted(slot), info.devices?.contains(input.audioSource ?? "") ?? true else {
        continue
      }
      // An unanswered request pauses the feature; no second one is started beside it.
      if slot.running, !slot.stalled, clock() - slot.began > info.budget {
        slot.stalled = true
        slot.cooldownUntil = clock() + Self.cooldown
        clear(slot)
      }
      // A request lost before a reset must not block the new generation: start the provider over.
      if slot.running, slot.stalled, slot.sent != generation {
        let until = slot.cooldownUntil
        release(slot)
        slot.cooldownUntil = until
      }
      if slot.load == .unloaded { prepare(slot) }
      if slot.load == .loading, clock() - slot.loadBegan > Self.prepareTimeout {
        slot.ticket &+= 1
        slot.load = .failed("準備が応答しません。機能を切り替えると再試行します")
        slot.provider.release()
      }
      guard slot.load == .ready, clock() >= slot.cooldownUntil else { continue }
      if !slot.running {
        launch(slot, input)
      } else if !slot.stalled {
        slot.pending = input
      }
      apply(slot, feature, to: &input)
    }
    publish()
  }

  /// The time the output describes: the oldest measurement it rests on, never the completion.
  private func target(_ input: InputFrame, _ info: InferenceInfo) -> Int64 {
    var time = input.captureTime
    if let age = input.values[InferenceChannel.audioAge], age.isFinite, age > 0 {
      time -= microseconds(Double(min(age, 1)))
    }
    if info.inputs.contains(where: { $0.hasPrefix("arkit.") }), let face = input.faceTime {
      time = min(time, face)
    }
    return time
  }

  private func launch(_ slot: Slot, _ input: InputFrame) {
    let info = slot.provider.info
    let target = target(input, info)
    let request = InferenceRequest(
      input: input, generation: generation, start: target - info.window, end: target,
      target: target, device: input.audioSource)
    let began = clock()
    let ticket = slot.ticket
    var done = false
    slot.running = true
    slot.began = began
    slot.sent = generation
    slot.provider.infer(request) { [weak self, weak slot] result in
      guard let self, let slot, !done, slot.ticket == ticket else { return }
      done = true
      slot.running = false
      slot.stalled = false
      // Lateness of a dropped generation says nothing about the current one.
      guard request.generation == self.generation else { return self.drain(slot) }
      let now = self.clock()
      if !(now - began >= 0 && now - began <= info.budget) {
        slot.cooldownUntil = now.isFinite ? now + Self.cooldown : 0
        self.clear(slot)
        return self.publish()
      }
      self.accept(result, for: request, slot)
      self.drain(slot)
    }
  }

  private func drain(_ slot: Slot) {
    guard let next = slot.pending else { return }
    slot.pending = nil
    if options[slot.provider.info.feature].enabled, permitted(slot), !hot,
      clock().isFinite, clock() >= slot.cooldownUntil
    {
      launch(slot, next)
    }
  }

  private func accept(_ r: InferenceResult, for request: InferenceRequest, _ slot: Slot) {
    let info = slot.provider.info
    guard options[info.feature].enabled, permitted(slot), r.feature == info.feature,
      r.version == info.version, r.generation == generation, r.device == request.device,
      r.start >= request.start, r.start <= r.end, r.end <= request.end,
      r.target >= r.start, r.target <= request.target + info.lookahead,
      r.expiry > r.target, r.expiry <= r.target + 500_000,
      r.target >= slot.latest?.target ?? .min
    else { return }
    slot.latest = r
    if info.feature == .events, let now = history?.time {
      // Late audio may still end an event, never start or extend one.
      let fresh = now < r.expiry && now - r.target <= Self.deadline
      for event in r.events where fresh || event.phase == .end { track(event, now) }
    }
  }

  private func track(_ e: InferenceEvent, _ now: Int64) {
    guard !e.id.isEmpty, !ended.contains(e.id) else { return }
    if e.phase == .end {
      active[e.id] = nil
      ended.append(e.id)
      if ended.count > 32 { ended.removeFirst() }
      return
    }
    guard e.confidence.isFinite, (0.6...1).contains(e.confidence), e.time >= 0, e.time <= now,
      e.expiry > now, e.expiry - now <= 3_000_000
    else { return }
    switch e.phase {
    case .start:
      guard active[e.id] == nil, active.count < 8, now - e.time <= Self.deadline else { return }
      active[e.id] = e
    case .ongoing:
      guard active[e.id]?.kind == e.kind else { return }
      active[e.id] = e
    case .end: break
    }
  }

  private func apply(_ slot: Slot, _ feature: InferenceFeature, to input: inout InputFrame) {
    let now = input.captureTime
    let strength = options[feature].strength
    let scale = strength.isFinite ? min(1, max(0, strength)) : 0
    func put(_ id: String, _ value: Float, _ confidence: Float) {
      // Opening is blended by confidence: strength weakens its say, not how far it opens.
      if id == InferenceChannel.mouthOpen {
        input.values[id] = value
        input.confidence[id] = confidence * scale
      } else if value * scale != 0 {
        input.values[id] = value * scale
        input.confidence[id] = confidence
      }
    }
    var wrote = false
    if let r = slot.latest, r.device == input.audioSource, now < r.expiry,
      now - r.target <= Self.deadline, scale > 0
    {
      for id in slot.provider.info.outputs where Self.channels.contains(id) {
        let low: Float = id == InferenceChannel.lipWidth ? -1 : 0
        guard let v = r.values[id], v.isFinite, (low...1).contains(v), let c = r.confidence[id],
          c.isFinite, c > 0, c <= 1
        else { continue }
        put(id, v, c)
        wrote = true
      }
    }
    if feature == .events, scale > 0 {
      active = active.filter { now < $0.value.expiry }
      for e in active.values {
        let id = e.kind == .laughter ? InferenceChannel.laugh : InferenceChannel.sigh
        put(id, max(e.confidence, (input.values[id] ?? 0) / scale), e.confidence)
        wrote = true
      }
    }
    if wrote { slot.lastApplied = now }
    if feature == .voiceShape {
      let mic = input.audioSource == "mac" ? "Mac" : "iPhone"
      let reason: String
      if scale == 0 { reason = "強さが0%です" }
      else if wrote { reason = "声に合わせて口を動かしています" }
      else if input.values[AudioChannel.speech] == nil { reason = "音声データを待っています" }
      else if (input.values[AudioChannel.speech] ?? 0) >= 0.6 &&
        !AudioChannel.vowels.allSatisfy({ input.values[$0] != nil }) {
        reason = "このマイクで母音を学習し、「学習結果を適用」を押してください"
      } else if let last = slot.lastApplied, now - last < 1_000_000 {
        // Only the label persists. Never replay an expired mouth shape.
        reason = "直前の声を口の動きに反映しました"
      } else if (input.values[AudioChannel.speech] ?? 0) < 0.6 {
        reason = "声を待っています"
      } else if (input.values[InferenceChannel.audioAge] ?? 0) >= 0.1 {
        reason = "音声が遅れて届いています"
      } else if (input.confidence[AudioChannel.speech] ?? 0) < 0.5 {
        reason = "音声の遅れや音割れで判定できません"
      } else {
        reason = "声を検出しましたが、母音を判別できません"
      }
      slot.note = mic + "のマイク・" + reason
    } else {
      slot.note = wrote ? "推定中" : "顔の動きと声の抑揚がそろうのを待っています"
    }
  }

  private func publish() {
    var next: [InferenceFeature: String] = [:]
    for feature in InferenceFeature.allCases {
      guard let slot = slots[feature] else {
        next[feature] = Self.eventsUnavailable
        continue
      }
      var note = slot.note
      if slot.load == .loading { note = "準備中" }
      if case .failed(let why) = slot.load { note = "利用不可: " + why }
      next[feature] =
        !options[feature].enabled ? "オフ"
        : !permitted(slot) ? "接続先が対応していないため停止中"
        : hot ? "発熱のため停止中"
        : clock() < slot.cooldownUntil || slot.stalled ? "処理の遅れのため一時停止中" : note
    }
    let recent = Set(slots.compactMap { feature, slot -> InferenceFeature? in
      guard options[feature].enabled, options[feature].strength > 0,
        let last = slot.lastApplied, let time = history?.time, time >= last,
        time - last < 4_000_000 else { return nil }
      return feature
    })
    if recent != feedback {
      feedback = recent
      onFeedback?(recent)
    }
    guard next != status else { return }
    status = next
    onStatus?(next)
  }
}
