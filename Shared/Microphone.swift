import Foundation

/// The part of AudioCapture the coordinator drives. Capture itself enforces the local opt-in and
/// the system permission; demand alone never records.
protocol MicrophoneCapturing: AnyObject {
  var onStopped: (() -> Void)? { get set }
  var onFeatures: ((Int64, [String: Float], Float) -> Void)? { get set }
  var onAvailability: ((Bool, String) -> Void)? { get set }
  func setDemand(_ active: Bool)
  func refresh(retry: Bool)
}
extension AudioCapture: MicrophoneCapturing {}

struct MicrophoneStatus: Equatable {
  var preferences = MicrophonePreferences()
  var connected = false
  var localAvailable = false
  var localReason = "この端末のマイクを確認していません"
  var remoteAvailable = false
  var remoteReason = "未接続"
  var source: MicrophoneSource?
  var message = "マイクはオフです"
  var trial = false
}

/// Selects at most one microphone across the two devices. The iPhone decides; the Mac records
/// only while it holds an unexpired grant bound to the session and epoch.
/// Every method runs on `work`.
final class Microphone {
  #if os(iOS)
    static let shared = Microphone(
      phone: true, capture: AudioCapture.shared,
      voiceShape: { Inference.shared.wantsVoiceShape || Studio.shared.previewWantsVoiceShape })
  #else
    static let shared = Microphone(phone: false, capture: AudioCapture.shared)
  #endif
  typealias Schedule = (_ delay: Int64, _ block: @escaping () -> Void) -> Void

  let phone: Bool
  var onStatus: ((MicrophoneStatus) -> Void)? { didSet { onStatus?(status) } }
  private(set) var status = MicrophoneStatus()
  private let capture: MicrophoneCapturing
  private let time: () -> Int64
  private let schedule: Schedule
  private let wantsVoiceShape: () -> Bool
  private let defaults: UserDefaults
  private var session: UUID?
  private var send: ((Packet) -> Void)?

  // iPhone
  private var demand = false, trial = false, remoteTrial = false
  private var since: [MicrophoneSource: Int64] = [:]
  private var current: MicrophoneSource?
  private var epoch: UInt64 = 0
  private var timeline = MicrophoneTimeline()
  private var clock = MicrophoneClock()
  private var anchor: (remote: Int64, at: Int64)?
  private var issued: Int64 = 0
  private var granting = false, receiving = false
  /// A loan the Mac has not confirmed as over. Survives disconnects.
  private var loan: (epoch: UInt64, until: Int64)?
  private var renewal = 0, wake = 0
  private var reported: (String, MicrophoneSource?)?

  // Mac
  private var grant: (epoch: UInt64, expires: Int64, t1: Int64, shape: Bool)?
  private var revoked: UInt64 = 0
  private var probe: (t1: Int64, t2: Int64)?
  private var recent: [MicrophoneSample] = []
  private var expiry = 0

  init(
    phone: Bool, capture: MicrophoneCapturing, defaults: UserDefaults = .standard,
    time: @escaping () -> Int64 = { Int64(now() * 1e6) },
    schedule: @escaping Schedule = { delay, block in
      work.asyncAfter(deadline: .now() + .microseconds(Int(delay)), execute: block)
    },
    voiceShape: @escaping () -> Bool = { Inference.shared.wantsVoiceShape }
  ) {
    wantsVoiceShape = voiceShape
    self.phone = phone
    self.capture = capture
    self.defaults = defaults
    self.time = time
    self.schedule = schedule
    if phone { status.preferences = MicrophonePreferences(defaults) }
    capture.onStopped = { [weak self] in self?.captureStopped() }
    capture.onFeatures = { [weak self] time, values, confidence in
      self?.captured(MicrophoneSample(time: time, values: values, confidence: confidence))
    }
    // Deferred: capture reports from inside setDemand.
    capture.onAvailability = { [weak self] available, reason in
      self?.schedule(0) { self?.localChanged(available, reason) }
    }
    capture.refresh(retry: false)
  }

  private static let usable = "使用できます"

  // MARK: Integration API

  func attach(session next: UUID?, send output: ((Packet) -> Void)?) {
    let linked = next != nil && output != nil
    if linked, next == session {
      send = output
      return
    }
    session = linked ? next : nil
    send = linked ? output : nil
    status.connected = linked
    status.remoteAvailable = false
    status.remoteReason = "未接続"
    reported = nil
    if phone {
      if current == .mac { select(nil) }
      since[.mac] = nil
      remoteTrial = false
      clock.reset()
      anchor = nil
      reconcile()
    } else {
      stopLoan()
      revoked = 0
      probe = nil
      status.message = linked ? "iPhoneの選択を待っています" : "iPhoneに接続すると使えます"
      sendStatus(hello: true)
      if status.trial { sendTrial() }
      publish()
    }
  }
  /// Mac: after the route is committed again under the same session. The iPhone may have been
  /// on another session meanwhile and forgotten this end. A running loan is left as it is.
  func reannounce() {
    guard !phone else { return }
    sendStatus(hello: true)
    if status.trial { sendTrial() }
  }
  /// Demand of the consumers on the iPhone. The Mac records on the iPhone's grant only.
  func setDemand(_ active: Bool) {
    guard phone, demand != active else { return }
    demand = active
    reconcile()
  }
  /// Explicit preview/learning demand from this device's settings page.
  func setTrial(_ on: Bool) {
    guard status.trial != on else { return }
    status.trial = on
    if phone {
      trial = on
      reconcile()
    } else {
      sendTrial()
      publish()
    }
  }
  func setPreferences(_ next: MicrophonePreferences) {
    guard phone else { return }
    var next = next
    next.trim = MicrophonePreferences.clamp(next.trim)
    let reselect = next.candidates != status.preferences.candidates
    status.preferences = next
    next.save(defaults)
    // An explicit choice applies at once, without the stability wait.
    if reselect, let current, next.candidates.first != current { select(nil) }
    reconcile()
  }
  /// Explicit retry. One re-evaluation of this device's input; nothing is retried on a timer.
  func refresh(retry: Bool = true) {
    capture.refresh(retry: retry)
    if phone { reconcile() } else { sendStatus() }
  }

  func receive(_ p: Packet) {
    guard let session, p.kind.hasPrefix("audio") else { return }
    if phone {
      switch p.kind {
      case "audioStatus":
        if let m: MicrophoneRemoteStatus = decode(p.image), m.session == session { remote(m) }
      case "audioFeatures":
        if let m: MicrophoneFeatures = decode(p.image), m.session == session { features(m) }
      case "audioTrial":
        if let m: MicrophoneTrial = decode(p.image), m.session == session {
          remoteTrial = m.on
          reconcile()
        }
      default: break
      }
    } else {
      switch p.kind {
      case "audioPing":
        if let m: MicrophoneRequest = decode(p.image), m.session == session {
          probe = (m.t1, time())
          sendStatus(echo: true)
        }
      case "audioGrant":
        if let m: MicrophoneGrant = decode(p.image) { accept(m) }
      case "audioRevoke":
        if let m: MicrophoneRequest = decode(p.image), m.session == session {
          revoked = max(revoked, m.epoch)
          if let grant, grant.epoch <= revoked { stopLoan() }
          sendStatus()
          publish()
        }
      case "audioState":
        if let m: MicrophonePhoneState = decode(p.image), m.session == session {
          status.message = m.message
          status.source = m.source
          publish()
        }
      default: break
      }
    }
  }
  /// iPhone: renews the loan on an ordinary frame or sample.
  func piggyback(_ packet: inout Packet) {
    guard phone, current == .mac, time() - issued >= MicrophoneTiming.piggyback,
      let lease = makeGrant()
    else { return }
    packet.audioLease = encode(lease)
  }
  /// Mac: reads a renewal from an ordinary packet.
  func observe(_ packet: Packet) {
    guard !phone, let m: MicrophoneGrant = decode(packet.audioLease) else { return }
    accept(m)
  }
  func enrich(_ input: inout InputFrame) {
    for key in AudioChannel.all + MicrophoneSample.shapeKeys + [InferenceChannel.audioAge] {
      input.values[key] = nil
      input.confidence[key] = nil
    }
    input.audioEpoch = epoch
    input.audioSource = current?.rawValue
    guard current != nil else { return }
    var at = input.captureTime
    if let face = input.faceTime, abs(face - at) <= MicrophoneTiming.expiry { at = face }
    // The manual correction is applied here and nowhere else.
    guard let latest = timeline.samples.last else { return }
    // Advance only through audio already available after the face timestamp.
    // When audio lags, keep the original target so confidence still decays to expiry.
    let advance = max(0, min(input.captureTime, latest.time) - at)
    let trim = max(-advance, Int64(status.preferences.trim) * 1000)
    guard let sample = timeline.value(at: at - trim), let origin = timeline.origin(at: at - trim)
    else { return }
    // A delayed sample becomes due later. Advancing to newer audio does not age it.
    input.values[InferenceChannel.audioAge] =
      Float(max(0, input.captureTime - origin - max(0, trim))) / 1e6
    for (key, value) in sample.values {
      input.values[key] = value
      input.confidence[key] = sample.confidence
    }
  }

  /// An existing Mac loan can serve both consumers. A preview-only estimate must never
  /// enter the live providers or leave the phone, even while a previous grant expires.
  static func inferLive(_ input: inout InputFrame, using inference: Inference) {
    if input.audioSource == "mac", !inference.wantsVoiceShape {
      for key in MicrophoneSample.shapeKeys {
        input.values[key] = nil
        input.confidence[key] = nil
      }
    }
    inference.process(&input)
  }

  // MARK: Capture events

  private func captureStopped() {
    // Normal deselection already cleared current/grant. A device restart, however,
    // must invalidate the same source even if its availability and name are unchanged.
    if phone {
      guard current == .iphone else { return }
      timeline.reset()
      epoch += 1
    } else if let grant {
      revoked = max(revoked, grant.epoch)
      // stopLoan clears the grant before dropping demand. Capture is already stopped.
      stopLoan()
      schedule(0) { [weak self] in self?.sendStatus() }
    }
  }
  private func localChanged(_ available: Bool, _ reason: String) {
    status.localAvailable = available
    status.localReason = reason
    if phone {
      since[.iphone] = available ? since[.iphone] ?? time() : nil
      reconcile()
    } else {
      // An interrupted or disabled microphone ends the loan; it is not resumed by itself.
      if !available, let grant {
        revoked = max(revoked, grant.epoch)
        stopLoan()
      }
      sendStatus()
      publish()
    }
  }
  private func captured(_ sample: MicrophoneSample) {
    guard sample.valid else { return }
    if phone {
      guard current == .iphone else { return }
      timeline.add(sample)
      return
    }
    guard let grant, let session else { return }
    guard time() < grant.expires else {
      expire()
      return
    }
    var sample = sample
    // Estimated here, on the device with the microphone, only while the grant asks for it.
    if grant.shape, sample.confidence >= 0.5 {
      for (id, value) in VoiceShape.estimate(sample.values) {
        sample.values[InferenceChannel.remote(id)] = value
      }
    }
    recent.append(sample)
    if recent.count > MicrophoneTiming.history { recent.removeFirst() }
    guard let probe else { return }
    emit(
      "audioFeatures",
      MicrophoneFeatures(
        session: session, epoch: grant.epoch, samples: recent, t1: probe.t1, t2: probe.t2,
        t3: time()))
  }

  // MARK: iPhone arbitration

  private func reconcile() {
    let at = time()
    let choice = status.preferences.choose(since: since, current: current, now: at)
    // A request from the Mac may lend the Mac's microphone, never start the iPhone's.
    let wanted = demand || trial || (remoteTrial && choice.source == .mac)
    let target = wanted ? choice.source : nil
    if current != target { select(nil) }
    var waiting = false
    if let target, current == nil {
      if target == .iphone, let loan, at < loan.until {
        waiting = true
        later(loan.until - at)
      } else {
        select(target)
      }
    }
    if let retry = choice.retry { later(retry - at) }
    status.source = current
    status.message = describe(wanted: wanted, waiting: waiting)
    let shared = describe(wanted: wanted, waiting: waiting, wire: true)
    if let session, reported?.0 != shared || reported?.1 != current {
      reported = (shared, current)
      emit("audioState", MicrophonePhoneState(session: session, message: shared, source: current))
    }
    publish()
  }
  private func later(_ delay: Int64) {
    wake += 1
    let token = wake
    schedule(max(1, delay)) { [weak self] in
      guard let self, self.wake == token else { return }
      self.reconcile()
    }
  }
  /// The previous input is stopped (or its revocation sent) before the next one starts.
  private func select(_ next: MicrophoneSource?) {
    guard current != next else { return }
    let previous = current
    current = next
    renewal += 1
    granting = false
    receiving = false
    timeline.reset()
    if previous == .iphone { capture.setDemand(false) }
    if previous == .mac, let session {
      emit("audioRevoke", MicrophoneRequest(session: session, epoch: epoch))
    }
    epoch += 1
    if next == .iphone { capture.setDemand(true) }
    if next == .mac {
      ping()
      renew(renewal)
    }
  }
  private func ping() {
    guard let session else { return }
    granting = true
    emit("audioPing", MicrophoneRequest(session: session, epoch: epoch, t1: time()))
  }
  private func makeGrant() -> MicrophoneGrant? {
    let at = time()
    guard current == .mac, let session, let anchor, at - anchor.at <= MicrophoneTiming.renew else {
      return nil
    }
    issued = at
    loan = (epoch, at + MicrophoneTiming.lease + MicrophoneTiming.margin)
    return MicrophoneGrant(
      session: session, epoch: epoch, anchor: anchor.remote, t1: at,
      voiceShape: wantsVoiceShape() ? VoiceShape.version : nil)
  }
  /// Runs only while the Mac is selected; sends nothing when ordinary traffic already renews.
  private func renew(_ token: Int) {
    schedule(MicrophoneTiming.renew) { [weak self] in
      guard let self, self.renewal == token, self.current == .mac else { return }
      if self.time() - self.issued >= MicrophoneTiming.renew / 2 {
        if let lease = self.makeGrant() { self.emit("audioGrant", lease) } else { self.ping() }
      }
      self.renew(token)
    }
  }
  private func remote(_ m: MicrophoneRemoteStatus) {
    let at = time()
    guard m.t3 >= 0, m.t3 < MicrophoneTiming.maxTime else { return }
    anchor = (m.t3, at)
    if let t1 = m.t1, let t2 = m.t2 { clock.add(t1: t1, t2: t2, t3: m.t3, t4: at) }
    status.remoteAvailable = m.available
    status.remoteReason = String(m.reason.prefix(200))
    since[.mac] = m.available ? since[.mac] ?? at : nil
    if let loan, m.revoked >= loan.epoch { self.loan = nil }
    // The Mac ended this generation itself; a later loan needs a new one.
    if current == .mac, m.revoked >= epoch { select(nil) }
    if current == .mac, m.available, granting, m.t1 != nil, let lease = makeGrant() {
      granting = false
      emit("audioGrant", lease)
    }
    if m.hello { reported = nil }
    reconcile()
  }
  private func features(_ m: MicrophoneFeatures) {
    guard current == .mac, m.epoch == epoch, m.samples.count <= MicrophoneTiming.history,
      m.t3 >= 0, m.t3 < MicrophoneTiming.maxTime
    else { return }
    let at = time()
    anchor = (m.t3, at)
    clock.add(t1: m.t1, t2: m.t2, t3: m.t3, t4: at)
    guard let offset = clock.offset else { return }
    let shape = wantsVoiceShape()
    for var sample in m.samples where sample.valid {
      sample.time -= offset
      // Estimates nobody asked for are not kept.
      if !shape { Self.strip(&sample) }
      timeline.add(sample)
    }
    if !receiving {
      receiving = true
      reconcile()
    }
  }
  /// `wire` leaves out this device's input name, which stays local.
  private func describe(wanted: Bool, waiting: Bool, wire: Bool = false) -> String {
    let p = status.preferences
    if p.mode == .off { return "マイクはオフです" }
    if waiting { return "Macのマイクが停止するのを待っています" }
    switch current {
    case .iphone: return wire ? "iPhoneのマイクを使用中" : "iPhoneのマイクを使用中（\(status.localReason)）"
    case .mac:
      return receiving ? "Macのマイクを使用中" : "Macのマイクを準備しています"
    case nil: break
    }
    if p.candidates.contains(where: { since[$0] != nil }) {
      return wanted ? "マイクを切り替えています" : "待機中（プレビューや配信を始めるとマイクがオンになります）"
    }
    let why = p.candidates.map {
      $0 == .iphone
        ? "iPhone: \(wire && status.localAvailable ? Self.usable : status.localReason)"
        : "Mac: \(status.remoteReason)"
    }
    return "顔のみ。" + why.joined(separator: "／")
  }

  // MARK: Mac loan

  private func accept(_ m: MicrophoneGrant) {
    guard let session, m.session == session, m.epoch > revoked, m.epoch >= (grant?.epoch ?? 0),
      m.anchor >= 0, m.anchor < MicrophoneTiming.maxTime
    else { return }
    let at = time()
    probe = (m.t1, at)
    let expires = min(at, m.anchor) + MicrophoneTiming.lease
    guard status.localAvailable, expires > at else {
      sendStatus(echo: true)
      return
    }
    if grant?.epoch != m.epoch { recent.removeAll() }
    let starting = grant == nil
    // A reordered older grant does not change what was asked for.
    let held = grant?.epoch == m.epoch ? grant : nil
    let newer = m.t1 >= (held?.t1 ?? .min)
    grant = (
      m.epoch, max(expires, held?.expires ?? 0), max(m.t1, held?.t1 ?? m.t1),
      newer ? m.voiceShape == VoiceShape.version : held!.shape)
    if grant?.shape == false { for i in recent.indices { Self.strip(&recent[i]) } }
    expiry += 1
    let token = expiry
    schedule(grant!.expires - at) { [weak self] in
      guard let self, self.expiry == token else { return }
      self.expire()
    }
    if starting { capture.setDemand(true) }
  }
  private static func strip(_ sample: inout MicrophoneSample) {
    for key in MicrophoneSample.shapeKeys { sample.values[key] = nil }
  }
  private func expire() {
    guard grant != nil else { return }
    stopLoan()
    status.message = "iPhoneからの使用許可が切れたため、マイクを停止しました"
    status.source = nil
    sendStatus()
    publish()
  }
  private func stopLoan() {
    grant = nil
    recent.removeAll()
    expiry += 1
    capture.setDemand(false)
  }
  private func sendStatus(hello: Bool = false, echo: Bool = false) {
    guard !phone, let session else { return }
    emit(
      "audioStatus",
      MicrophoneRemoteStatus(
        session: session, available: status.localAvailable,
        // An available input's reason names the device; unavailability reasons are fixed texts.
        reason: status.localAvailable ? Self.usable : status.localReason,
        revoked: revoked, hello: hello, t1: echo ? probe?.t1 : nil, t2: echo ? probe?.t2 : nil,
        t3: time()))
  }
  private func sendTrial() {
    guard let session else { return }
    emit("audioTrial", MicrophoneTrial(session: session, on: status.trial))
  }

  // MARK: Coding

  private func publish() { onStatus?(status) }
  private func encode<T: Encodable>(_ value: T) -> Data? { try? JSONEncoder().encode(value) }
  private func decode<T: Decodable>(_ data: Data?) -> T? {
    guard let data, data.count <= MicrophoneTiming.maxPayload else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
  }
  private func emit<T: Encodable>(_ kind: String, _ value: T) {
    guard let send, let session, let bytes = encode(value) else { return }
    send(Packet(kind: kind, id: session, image: bytes))
  }
}
