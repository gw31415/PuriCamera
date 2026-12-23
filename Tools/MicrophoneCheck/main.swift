import Foundation
@testable import PuriCamera

final class SimulatedCapture: MicrophoneCapturing {
  var onStopped: (() -> Void)?
  var onFeatures: ((Int64, [String: Float], Float) -> Void)?
  var onAvailability: ((Bool, String) -> Void)?
  var consent = false, demand = false
  var running: Bool { consent && demand }
  func setDemand(_ active: Bool) {
    let stopping = running && !active
    demand = active
    if stopping { onStopped?() }
  }
  func refresh(retry: Bool = false) { onAvailability?(consent, consent ? "SecretHeadset" : "off") }
}

private let suite = "mic-tests-" + UUID().uuidString

func frameAt(_ time: Int64) -> InputFrame {
  InputFrame(sessionID: UUID(), epoch: 0, sequence: 0, captureTime: time, duration: 33_333,
    faceTime: nil, values: [:], confidence: [:])
}

var checks = 0
func check(_ ok: Bool, _ name: String, line: UInt = #line) {
  checks += 1
  if !ok {
    print("FAIL \(line): \(name)")
    exit(1)
  }
}

/// Two coordinators with unrelated clocks joined by a delayed, ordered, cuttable link.
final class World {
  var t: Int64 = 10_000_000
  let skew: Int64 = 500_000_000
  var delay: Int64 = 5_000
  var lost = false
  private var queue: [(at: Int64, order: Int, run: () -> Void)] = []
  private var order = 0
  let phoneMic = SimulatedCapture(), macMic = SimulatedCapture()
  var phone: Microphone!, mac: Microphone!
  var overlap = false
  var sent: [String] = []
  var voiceShape = false
  var macValues: [String: Float] = ["audio.open": 0.75]
  var wire = ""

  init(macConsent: Bool = true) {
    phoneMic.consent = true
    macMic.consent = macConsent
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    phone = Microphone(
      phone: true, capture: phoneMic, defaults: defaults, time: { [unowned self] in t },
      schedule: { [unowned self] d, f in after(d, f) },
      voiceShape: { [unowned self] in voiceShape })
    mac = Microphone(
      phone: false, capture: macMic, defaults: defaults, time: { [unowned self] in t + skew },
      schedule: { [unowned self] d, f in after(d, f) })
    run(1)
  }
  func after(_ d: Int64, _ f: @escaping () -> Void) {
    order += 1
    queue.append((t + d, order, f))
  }
  func attachPhone(_ session: UUID) {
    phone.attach(session: session) { [unowned self] p in
      sent.append(p.kind)
      wire += String(decoding: p.image ?? Data(), as: UTF8.self)
      if !lost { after(delay) { [unowned self] in mac.receive(p) } }
    }
  }
  func connect(_ session: UUID = UUID()) {
    attachPhone(session)
    mac.attach(session: session) { [unowned self] p in
      wire += String(decoding: p.image ?? Data(), as: UTF8.self)
      if !lost { after(delay) { [unowned self] in phone.receive(p) } }
    }
    run(100_000)
  }
  /// Advances time, producing a feature every 10 ms on each running microphone.
  func run(_ duration: Int64) {
    let end = t + duration
    while true {
      let tick = (t / 10_000 + 1) * 10_000
      let next = queue.indices.min {
        (queue[$0].at, queue[$0].order) < (queue[$1].at, queue[$1].order)
      }
      if let next, queue[next].at <= min(tick, end) {
        let item = queue.remove(at: next)
        t = max(t, item.at)
        item.run()
      } else if tick <= end {
        t = tick
        if phoneMic.running { phoneMic.onFeatures?(t, ["audio.open": 0.25], 1) }
        if macMic.running { macMic.onFeatures?(t + skew, macValues, 1) }
      } else {
        t = end
        return
      }
      if phoneMic.running && macMic.running { overlap = true }
    }
  }
  func choose(_ mode: MicrophoneMode, fallback: Bool = false, priority: MicrophoneSource = .iphone) {
    var p = phone.status.preferences
    p.mode = mode
    p.fallback = fallback
    p.priority = priority
    phone.setPreferences(p)
  }
  func frame(age: Int64 = 20_000) -> InputFrame {
    var input = frameAt(t - age)
    phone.enrich(&input)
    return input
  }
  func availability(_ mic: SimulatedCapture, _ on: Bool) {
    mic.consent = on
    mic.refresh()
    run(50_000)
  }
}

// Clock: offset from the shortest round trip, bogus samples ignored.
var clock = MicrophoneClock()
clock.add(t1: 1000, t2: 501_010, t3: 501_020, t4: 1030)
check(clock.offset == 500_000, "symmetric offset")
clock.add(t1: 2000, t2: 502_900, t3: 502_900, t4: 3000)
check(clock.offset == 500_000, "slower sample does not win")
clock.add(t1: 5, t2: 10, t3: 9, t4: 6)
clock.add(t1: Int64.min, t2: 0, t3: Int64.max, t4: 0)
check(clock.offset == 500_000, "invalid samples")

// Timeline: interpolation, expiry, bounds, validation.
var line = MicrophoneTimeline()
line.add(.init(time: 1_000_000, values: ["audio.open": 0], confidence: 1))
line.add(.init(time: 1_100_000, values: ["audio.open": 1], confidence: 1))
check(abs(line.value(at: 1_025_000)!.values["audio.open"]! - 0.25) < 0.001, "interpolate")
check(abs(line.value(at: 1_160_000)!.confidence - 0.5) < 0.001, "decay")
check(line.value(at: 1_221_000) == nil && line.value(at: 879_000) == nil, "expiry")
for bad in [
  MicrophoneSample(time: 5, values: ["audio.open": .nan], confidence: 1),
  .init(time: 5, values: ["other": 0], confidence: 1),
  .init(time: 5, values: ["audio.open": 2], confidence: 1),
  .init(time: -1, values: ["audio.open": 0], confidence: 1),
  .init(time: 5, values: [:], confidence: 1),
] { line.add(bad) }
check(line.samples.count == 2, "reject invalid")
for i in 0..<200 { line.add(.init(time: Int64(i), values: ["audio.open": 0], confidence: 1)) }
check(line.samples.count == 64, "bounded")

// Selection rules.
var prefs = MicrophonePreferences()
check(prefs.candidates.isEmpty && !prefs.fallback, "off by default")
prefs.mode = .mac
check(prefs.candidates == [.mac], "manual is fixed")
prefs.mode = .auto
prefs.priority = .mac
check(prefs.candidates == [.mac, .iphone], "priority")
check(
  prefs.choose(since: [.iphone: 0, .mac: 9_000_000], current: .iphone, now: 10_000_000).source
    == .iphone, "unstable return waits")

// Default: nothing records, even with demand and both consents.
do {
  let w = World()
  w.connect()
  w.phone.setDemand(true)
  w.phone.setTrial(true)
  w.run(3_000_000)
  check(!w.phoneMic.running && !w.macMic.running, "off")
}

// Standalone iPhone: demand only.
do {
  let w = World()
  w.phone.attach(session: nil, send: nil)
  w.choose(.iphone)
  check(!w.phoneMic.demand, "selection alone does not record")
  w.phone.setDemand(true)
  w.run(200_000)
  let f = w.frame()
  check(f.audioSource == "iphone" && f.values["audio.open"] == 0.25, "local features")
  w.phone.setDemand(false)
  let g = w.frame()
  check(!w.phoneMic.demand && g.audioSource == nil && g.values.isEmpty, "stops with demand")
  check(g.audioEpoch > f.audioEpoch, "new generation")
}

// No remote permission: without the Mac's own opt-in it never records, and no retry traffic.
do {
  let w = World(macConsent: false)
  w.connect()
  w.choose(.mac)
  w.phone.setDemand(true)
  w.run(100_000)
  w.sent.removeAll()
  w.run(10_000_000)
  check(!w.macMic.running && !w.phoneMic.running, "no remote permission")
  check(w.sent.isEmpty, "no polling")
  check(w.phone.status.message.hasPrefix("顔のみ"), "reason shown")
}

// Mac loan: aligned features, renewal, loss expiry, disconnect.
do {
  let w = World()
  w.connect()
  w.choose(.mac)
  w.phone.setDemand(true)
  w.run(10_000_000)
  check(w.macMic.running && !w.phoneMic.demand, "renewed on dedicated updates")
  let f = w.frame(age: 30_000)
  check(
    f.audioSource == "mac" && f.values["audio.open"] == 0.75 && f.confidence["audio.open"] == 1,
    "clock aligned")
  check(w.mac.status.source == .mac, "Mac shows state")
  w.lost = true
  w.run(3_300_000)
  check(!w.macMic.running, "expires without renewals")
  check(w.frame().values.isEmpty, "stale features expire")
  w.lost = false
  w.run(3_000_000)
  check(w.macMic.running, "resumes on the still-selected loan")
  w.mac.attach(session: nil, send: nil)
  check(!w.macMic.running, "disconnect stops at once")
}

// Ordinary packets renew; a delayed or old grant cannot restart.
do {
  let w = World()
  w.connect()
  w.choose(.mac)
  w.phone.setDemand(true)
  w.run(300_000)
  var packet = Packet(kind: "sample")
  w.phone.piggyback(&packet)
  check(packet.audioLease != nil, "piggyback")
  w.choose(.off)
  w.run(100_000)
  w.mac.observe(packet)
  check(!w.macMic.running, "revoked epoch rejected")
  w.choose(.mac)
  w.run(600_000)
  var late = Packet(kind: "sample")
  w.phone.piggyback(&late)
  check(late.audioLease != nil, "second piggyback")
  w.lost = true
  w.run(4_000_000)
  w.mac.observe(late)
  check(!w.macMic.running, "delayed grant already expired")
}

// Switching Mac to iPhone waits for the stop confirmation, or the whole lease if it is lost.
do {
  let w = World()
  w.delay = 100_000
  w.connect()
  w.run(500_000)
  w.choose(.mac)
  w.phone.setDemand(true)
  w.run(1_000_000)
  check(w.macMic.running, "loan over a slow link")
  w.choose(.iphone)
  check(!w.phoneMic.demand, "waits for confirmation")
  w.run(150_000)
  check(!w.phoneMic.demand, "still in flight")
  w.run(100_000)
  check(w.phoneMic.running && !w.macMic.running, "confirmed")
  w.choose(.mac)
  w.run(1_000_000)
  w.lost = true
  w.choose(.iphone)
  w.run(1_500_000)
  check(!w.phoneMic.demand, "unconfirmed: wait")
  w.run(1_800_000)
  check(w.phoneMic.running && !w.overlap, "safe expiry, never two")
}

// A disconnect during a loan keeps the fence; reconnect works with a new session.
do {
  let w = World()
  w.connect()
  w.choose(.auto, priority: .mac)
  w.phone.setDemand(true)
  w.run(1_000_000)
  check(w.macMic.running, "priority")
  w.phone.attach(session: nil, send: nil)
  check(!w.phoneMic.demand, "fence survives disconnect")
  w.run(3_300_000)
  check(w.phoneMic.running, "standalone fallback")
  w.mac.attach(session: nil, send: nil)
  w.connect()
  check(w.phoneMic.running && !w.macMic.running, "returning input waits to be stable")
  w.run(2_500_000)
  check(w.macMic.running && !w.phoneMic.running && !w.overlap, "stable return")
}

// Mac interruption ends the loan; fallback only when allowed.
do {
  let w = World()
  w.connect()
  w.choose(.mac, fallback: true)
  w.phone.setDemand(true)
  w.run(1_000_000)
  w.availability(w.macMic, false)
  w.run(100_000)
  check(!w.macMic.demand && w.phoneMic.running, "fallback")
  w.availability(w.macMic, true)
  w.run(1_000_000)
  check(w.phoneMic.running, "not yet")
  w.run(1_500_000)
  check(w.macMic.running && !w.phoneMic.running && !w.overlap, "back once")
  w.choose(.mac)
  w.run(100_000)
  w.availability(w.macMic, false)
  w.run(5_000_000)
  check(!w.macMic.demand && !w.phoneMic.demand, "fixed input does not fall back")
}

// Trials: a Mac request lends only the Mac microphone; leaving ends it.
do {
  let w = World()
  w.connect()
  w.choose(.iphone)
  w.mac.setTrial(true)
  w.run(1_000_000)
  check(!w.phoneMic.demand && !w.macMic.demand, "remote never starts the iPhone")
  w.choose(.mac)
  w.run(1_000_000)
  check(w.macMic.running, "coordinated trial")
  w.mac.setTrial(false)
  w.run(100_000)
  check(!w.macMic.demand, "trial ended")
}

// Foreign session, other epoch, malformed and oversized data; trim applied once.
do {
  let w = World()
  let session = UUID()
  w.connect(session)
  w.choose(.mac)
  w.phone.setDemand(true)
  w.run(1_000_000)
  let bad = MicrophoneSample(time: w.t + w.skew, values: ["audio.A": 1], confidence: 1)
  let epoch = w.frame().audioEpoch
  for (s, e) in [(UUID(), epoch), (session, epoch - 1)] {
    let m = MicrophoneFeatures(session: s, epoch: e, samples: [bad], t1: 0, t2: 0, t3: 0)
    w.phone.receive(Packet(kind: "audioFeatures", image: try! JSONEncoder().encode(m)))
  }
  w.phone.receive(Packet(kind: "audioFeatures", image: Data(count: 100_000)))
  w.mac.receive(Packet(kind: "audioGrant", image: Data("{}".utf8)))
  check(w.frame(age: 0).values["audio.A"] == nil, "old generation rejected")
  w.phone.setDemand(false)
  w.run(100_000)
  w.choose(.iphone)
  w.phone.setDemand(true)
  w.run(100_000)
  var p = w.phone.status.preferences
  p.trim = 999
  w.phone.setPreferences(p)
  check(w.phone.status.preferences.trim == 200, "trim bounded")
  let start = w.t
  w.phoneMic.onFeatures?(start + 10_000, ["audio.E": 1], 1)
  var input = frameAt(start + 210_000)
  w.phone.enrich(&input)
  check(input.values["audio.E"] == 1 && input.confidence["audio.E"] == 1, "trim once")
}

// Advancing sync cannot read past live audio or freeze it after a dropout.
for withFace in [true, false] {
  let w = World()
  w.choose(.iphone)
  w.phone.setDemand(true)
  w.run(100_000)
  var p = w.phone.status.preferences
  p.trim = -200
  w.phone.setPreferences(p)
  let last = w.t
  w.phoneMic.onFeatures?(last, ["audio.E": 1], 1)
  let lag: Int64 = withFace ? 30_000 : 0
  func input(_ elapsed: Int64) -> InputFrame {
    var frame = frameAt(last + elapsed)
    if withFace { frame.faceTime = frame.captureTime - lag }
    w.phone.enrich(&frame)
    return frame
  }
  let live = input(0)
  check(live.values["audio.E"] == 1 && live.confidence["audio.E"] == 1, "advance to latest")
  check(live.values[InferenceChannel.audioAge] == 0, "advance keeps live audio fresh")
  let gap = input(lag + 60_000)
  check(gap.confidence["audio.E"] == 0.5, "advance preserves decay")
  check(gap.values[InferenceChannel.audioAge] == Float(lag + 60_000) / 1e6, "gap age")
  let expired = input(lag + MicrophoneTiming.expiry)
  check(expired.values["audio.E"] == nil && expired.values[InferenceChannel.audioAge] == nil,
    "advance cannot revive expired audio")
}

// A 100 ms callback following 30 ms of overlap leaves the old three-hop
// worker on stale audio. Fresh audio must actually drive a mouth channel.
do {
  let w = World()
  w.choose(.iphone)
  w.phone.setDemand(true)
  w.run(100_000)
  let engine = Inference(defaults: nil, constrained: { false })
  engine.options.voiceShape = .init(enabled: true, strength: 0.6)
  let vowel: [String: Float] = ["audio.speech": 1, "audio.A": 1, "audio.I": 0, "audio.U": 0,
    "audio.E": 0, "audio.O": 0, "audio.open": 0.8, "audio.closure": 0]
  var ring = AudioSampleRing()
  let batch = [Float](repeating: 0, count: 2080)
  let t = Double(w.t + 200_000) / 1e6
  batch.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: $0.count, time: t - 0.13) }
  var window = [Float](repeating: 0, count: AudioAnalysis.window)
  for hop in 1...10 {
    let stamp = window.withUnsafeMutableBufferPointer { ring.pull(into: $0, now: t) }!
    w.phoneMic.onFeatures?(microseconds(stamp.center), vowel, 1)
    if hop == 3 || hop == 10 {
      var f = frameAt(w.t + 200_000)
      w.phone.enrich(&f)
      Microphone.inferLive(&f, using: engine)
      check((f.values[InferenceChannel.mouthOpen] != nil) == (hop == 10), "batch freshness at hop \(hop)")
    }
  }
}

// Input names are shown locally and never cross the link, from either end.
for mode in [MicrophoneMode.iphone, .mac] {
  let w = World()
  w.connect()
  w.choose(mode)
  w.phone.setDemand(true)
  w.run(1_000_000)
  w.phone.setDemand(false)
  w.run(100_000)
  check(w.phone.status.localReason == "SecretHeadset", "name kept locally")
  check(!w.wire.isEmpty && !w.wire.contains("SecretHeadset"), "no device name on the wire")
}

// Voice shape is estimated on the Mac only while the iPhone's grant asks for it.
do {
  let w = World()
  w.macValues = [
    "audio.open": 0.8, "audio.speech": 1, "audio.closure": 0, "audio.A": 0.9, "audio.I": 0.02,
    "audio.U": 0.02, "audio.E": 0.02, "audio.O": 0.02,
  ]
  let key = InferenceChannel.remote(InferenceChannel.mouthOpen)
  w.connect()
  w.choose(.mac)
  w.phone.setDemand(true)
  w.run(1_000_000)
  check(w.frame().values[key] == nil && !w.wire.contains(key), "nothing unsolicited")
  w.voiceShape = true
  w.run(1_500_000)
  check((w.frame().values[key] ?? 0) > 0.7, "estimate from the Mac")
  let draft = Inference(defaults: nil, constrained: { false })
  let live = Inference(defaults: nil, constrained: { false })
  draft.options.voiceShape.enabled = true
  var stream = w.frame()
  var preview = stream
  draft.process(&preview)
  Microphone.inferLive(&stream, using: live)
  check((preview.values[InferenceChannel.mouthOpen] ?? 0) > 0.7, "draft uses Mac estimate")
  check(stream.values[InferenceChannel.mouthOpen] == nil && stream.values[key] == nil
    && stream.confidence[key] == nil, "draft-only estimate stays off stream")
  live.options.voiceShape.enabled = true
  stream = w.frame()
  Microphone.inferLive(&stream, using: live)
  check((stream.values[InferenceChannel.mouthOpen] ?? 0) > 0.7, "live opt-in still works")
  w.voiceShape = false
  w.run(1_500_000)
  w.wire = ""
  w.run(500_000)
  check(w.frame().values[key] == nil && !w.wire.contains(key), "stops after opt-out")
  w.lost = true
  w.run(30_000)
  let age = w.frame(age: 0).values[InferenceChannel.audioAge] ?? -1
  w.run(50_000)
  let later = w.frame(age: 0).values[InferenceChannel.audioAge] ?? -1
  check(age >= 0 && later > age + 0.04, "stale audio reports its age")
}

// A failed route candidate: the Mac stays on A, the iPhone may have committed B before
// returning to A. The Mac ignores whatever arrives over B.
for trial in [false, true] {
  for switched in [false, true] {
    let w = World()
    let a = UUID()
    w.connect(a)
    w.choose(.mac)
    if trial { w.mac.setTrial(true) } else { w.phone.setDemand(true) }
    w.run(1_000_000)
    check(w.macMic.running, "loan before the candidate")
    let epoch = w.frame().audioEpoch
    if switched {
      w.attachPhone(UUID())
      w.run(500_000)
      w.attachPhone(a)
      w.run(100_000)
      check(!w.phone.status.remoteAvailable, "forgotten until announced")
    }
    w.mac.reannounce()
    w.run(1_000_000)
    check(w.phone.status.remoteAvailable && w.macMic.running, "available without user action")
    check(w.frame().values["audio.open"] == 0.75, "features again")
    check((w.frame().audioEpoch > epoch) == switched, "new loan only after a switch")
    w.sent.removeAll()
    w.run(5_000_000)
    check(!w.sent.contains("audioState") && !w.sent.contains("audioPing"), "no loop")
    check(w.macMic.running && !w.overlap, "stays on")
    if trial {
      w.mac.setTrial(false)
      w.run(100_000)
      check(!w.macMic.demand, "restored trial still ends")
    }
  }
}
// Idle on A: the return is announced but nothing starts recording.
do {
  let w = World()
  let a = UUID()
  w.connect(a)
  w.choose(.mac)
  w.attachPhone(UUID())
  w.attachPhone(a)
  w.mac.reannounce()
  w.run(1_000_000)
  check(w.phone.status.remoteAvailable && !w.macMic.demand, "idle stays off")
  w.phone.setDemand(true)
  w.run(1_000_000)
  check(w.macMic.running, "available for later demand")
}

// A hardware restart does not necessarily change availability or the device name.
for mode in [MicrophoneMode.iphone, .mac] {
  let w = World()
  w.connect()
  w.choose(mode)
  w.phone.setDemand(true)
  w.run(100_000)
  let mic = mode == .mac ? w.macMic : w.phoneMic
  let before = w.frame()
  check(before.values["audio.open"] != nil, "initial route has samples")
  mic.onFeatures?(w.t, [:], 0)
  check(w.frame().audioEpoch == before.audioEpoch, "empty analysis is not a stop")
  w.macValues = ["audio.E": 1]
  mic.onStopped?()
  if mode == .mac { w.run(w.delay + 1) }
  let gap = w.frame()
  check(gap.audioEpoch > before.audioEpoch && gap.values["audio.open"] == nil,
    "restart invalidates the previous device")
  w.run(100_000)
  check(mic.running && !w.overlap, "new route resumes exclusively")
  if mode == .mac {
    check(w.frame().values["audio.E"] == 1 && w.frame().values["audio.open"] == nil,
      "fresh lease carries only new samples")
  }
  w.phone.setDemand(false)
  w.run(1_000_000)
  check(!mic.running && w.frame().audioSource == nil, "stop does not request another lease")
}

UserDefaults().removePersistentDomain(forName: suite)
print("MicrophoneCheck: \(checks) checks passed")
