import Foundation
@testable import PuriCamera

final class SimulatedCapture: MicrophoneCapturing {
  var onFeatures: ((Int64, [String: Float], Float) -> Void)?
  var onAvailability: ((Bool, String) -> Void)?
  var consent = false, demand = false
  var running: Bool { consent && demand }
  func setDemand(_ active: Bool) { demand = active }
  func refresh() { onAvailability?(consent, consent ? "SecretHeadset" : "off") }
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
  var wire = ""

  init(macConsent: Bool = true) {
    phoneMic.consent = true
    macMic.consent = macConsent
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    phone = Microphone(
      phone: true, capture: phoneMic, defaults: defaults, time: { [unowned self] in t },
      schedule: { [unowned self] d, f in after(d, f) })
    mac = Microphone(
      phone: false, capture: macMic, defaults: defaults, time: { [unowned self] in t + skew },
      schedule: { [unowned self] d, f in after(d, f) })
    run(1)
  }
  func after(_ d: Int64, _ f: @escaping () -> Void) {
    order += 1
    queue.append((t + d, order, f))
  }
  func connect(_ session: UUID = UUID()) {
    phone.attach(session: session) { [unowned self] p in
      sent.append(p.kind)
      wire += String(decoding: p.image ?? Data(), as: UTF8.self)
      if !lost { after(delay) { [unowned self] in mac.receive(p) } }
    }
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
        if macMic.running { macMic.onFeatures?(t + skew, ["audio.open": 0.75], 1) }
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

UserDefaults().removePersistentDomain(forName: suite)
print("MicrophoneCheck: \(checks) checks passed")
