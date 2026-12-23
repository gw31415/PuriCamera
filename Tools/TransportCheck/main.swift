import Foundation
import Network

@testable import PuriCamera

// Transport interoperability over TLS-PSK on 127.0.0.1 with real Link, Packet and Microphone.
// Synthetic data only: no capture device, preferences, keychain or app startup.

struct CheckFailure: Error { let text: String }
var checks = 0
func check(_ ok: Bool, _ name: String, line: UInt = #line) throws {
  checks += 1
  if !ok { throw CheckFailure(text: "line \(line): \(name)") }
}
var window = PeerWindow()
try check(window.update(hasPeers: true, at: 1) == 0.4, "allow LAN to arrive")
try check(window.update(hasPeers: true, at: 1.3) == nil, "do not extend the peer deadline")
try check(window.waits(at: 1.39, lanAvailable: false, lanFailed: false), "defer peer only")
try check(!window.waits(at: 1.39, lanAvailable: true, lanFailed: false), "LAN wins immediately")
try check(!window.waits(at: 1.39, lanAvailable: false, lanFailed: true), "failed LAN permits peer")
try check(!window.waits(at: 1.4, lanAvailable: false, lanFailed: false), "allow peer at deadline")
try check(window.update(hasPeers: false, at: 2) == nil && window.update(hasPeers: true, at: 3) == 0.4,
  "peer disappearance resets deadline")

/// Polls state owned by `work` from the main thread.
func wait(_ name: String, line: UInt = #line, _ condition: @escaping () -> Bool) throws {
  let deadline = Date().addingTimeInterval(10)
  while !work.sync(execute: condition) {
    if Date() > deadline { throw CheckFailure(text: "line \(line): timeout: \(name)") }
    Thread.sleep(forTimeInterval: 0.005)
  }
}

/// One listener on an ephemeral IPv4 loopback port with a throwaway key.
final class Loopback {
  private let code = Pair.generate()
  private var listener: NWListener?
  private var links: [Link] = []  // confined to work
  private var accepted: Link?
  private var ready = false

  private func parameters() -> NWParameters {
    let p = Pair.parameters(code, false)
    p.requiredInterfaceType = .loopback
    return p
  }
  func start() throws {
    let p = parameters()
    p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: p)
    self.listener = listener
    listener.stateUpdateHandler = { [unowned self] state in
      if case .ready = state { ready = true }
    }
    listener.newConnectionHandler = { [unowned self] c in
      let link = Link(c)
      links.append(link)
      accepted = link
    }
    listener.start(queue: work)
    try wait("listener ready") { self.ready }
  }
  /// A connected client and server pair.
  func pair() throws -> (client: Link, server: Link) {
    var open = 0
    var client: Link!
    work.sync {
      accepted = nil
      client = Link(NWConnection(host: "127.0.0.1", port: listener!.port!, using: parameters()))
      links.append(client)
      client.opened = { open += 1 }
      client.start()
    }
    try wait("connection accepted") { self.accepted != nil }
    var server: Link!
    work.sync {
      server = accepted
      server.opened = { open += 1 }
      server.start()
    }
    try wait("both ends ready") { open == 2 }
    return (client, server)
  }
  func stop() {
    work.sync {
      links.forEach { $0.close() }
      links.removeAll()
      listener?.cancel()
      listener = nil
    }
  }
}

final class SimulatedCapture: MicrophoneCapturing {
  var onStopped: (() -> Void)?
  var onFeatures: ((Int64, [String: Float], Float) -> Void)?
  var onAvailability: ((Bool, String) -> Void)?
  var demand = false
  func setDemand(_ active: Bool) { demand = active }
  func refresh(retry: Bool = false) { onAvailability?(true, "synthetic") }
}
/// Keeps preferences in memory so that nothing is written to disk.
final class MemoryDefaults: UserDefaults {
  private var store: [String: Any] = [:]
  override func object(forKey key: String) -> Any? { store[key] }
  override func string(forKey key: String) -> String? { store[key] as? String }
  override func bool(forKey key: String) -> Bool { store[key] as? Bool ?? false }
  override func integer(forKey key: String) -> Int { store[key] as? Int ?? 0 }
  override func set(_ value: Any?, forKey key: String) { store[key] = value }
  override func set(_ value: Bool, forKey key: String) { store[key] = value }
  override func set(_ value: Int, forKey key: String) { store[key] = value }
}

let table = ExpressionChannel.all.map(\.id)
/// Same rule as the Mac receiver: pitch is in Hz.
func validate(_ id: String, _ v: Float) -> Float? {
  id == "audio.pitch" ? ((0...2000).contains(v) ? v : nil) : ExpressionChannel.validate(id, v)
}
func input(_ sequence: UInt64, at time: Int64, values: [String: Float]) -> InputFrame {
  InputFrame(
    sessionID: UUID(), epoch: 0, sequence: sequence, captureTime: time, duration: 33_333,
    faceTime: time, values: values, confidence: values.mapValues { _ in 0.75 })
}
let faceValues = Dictionary(
  uniqueKeysWithValues: Channel.all.map { ($0.id, Float($0.eye ? 1 : 0.25)) })

/// Synchronous burst: each latest-only stream keeps the one in flight and the newest.
func checkQueues(_ net: Loopback) throws {
  let (client, server) = try net.pair()
  var got: [Packet] = []
  work.sync { server.packet = { got.append($0) } }
  let count: UInt64 = 200
  for round in 0..<2 {
    work.sync {
      got.removeAll()
      for i in 0..<count {
        client.send(Packet(kind: "sample", seq: i, values: [Float(i)]))
        client.send(Packet(kind: "audioFeatures", seq: i, image: Data([UInt8(i)])))
        client.send(Packet(kind: "recenter", seq: i))
      }
    }
    let last = count - 1
    try wait("burst \(round) delivered") {
      got.contains { $0.kind == "sample" && $0.seq == last }
        && got.contains { $0.kind == "audioFeatures" && $0.seq == last }
    }
    // A later control proves that nothing else was still queued ahead of it.
    // Its send completion also shows that the sender is idle before the next round.
    var flushed = false
    work.sync { client.send(Packet(kind: "resume")) { flushed = true } }
    try wait("burst \(round) flushed") { flushed && got.contains { $0.kind == "resume" } }
    let all = work.sync { got }
    try check(all.filter { $0.kind == "sample" }.map(\.seq) == [0, last], "sample bound")
    try check(all.filter { $0.kind == "audioFeatures" }.map(\.seq) == [0, last], "audio bound")
    try check(
      all.filter { $0.kind == "recenter" }.map(\.seq) == Array(0..<count),
      "controls complete and ordered")
    try check(all.last { $0.kind == "sample" }?.values == [Float(last)], "newest payload")
  }
  work.sync {
    client.close()
    server.close()
  }
}

/// The base fields of a v0.1 packet; optional additions must be absent, not null.
struct LegacyPacket: Codable {
  var kind: String
  var id: UUID
  var mode: Mode
  var hash: String
  var seq: UInt64
  var values: [Float]
  var heat: Int
}

func checkWire(_ net: Loopback) throws {
  let (client, server) = try net.pair()
  var got: [Packet] = []
  work.sync { server.packet = { got.append($0) } }

  var values = faceValues
  values["audio.open"] = 0.5
  values["audio.pitch"] = 220
  values["audio.closure"] = 0  // measured zero differs from missing
  let source = input(7, at: 5_000_000, values: values)
  let session = UUID(), revision = UUID()
  let wire = WireInput(source, session: session, model: "model", revision: revision, table: table)
  let legacy = Packet(kind: "sample", values: Channel.all.map { faceValues[$0.id]! })
  work.sync {
    client.send(Packet(kind: "ready", capabilities: Capabilities(channels: table)))
    client.send(Packet(kind: "sample", input: wire))
  }
  try wait("common sample") { got.count == 2 }
  let received = work.sync { got }
  try check(
    Capabilities(channels: table).negotiate(received[0].capabilities)?.channels == table.sorted(),
    "negotiated table")
  guard let back = received[1].input, let frame = back.frame(table: table, validate: validate)
  else { throw CheckFailure(text: "wire decode") }
  try check(back.session == session && back.revision == revision && back.model == "model", "tags")
  try check(frame.values == values, "values and validity bits")
  try check(frame.confidence == source.confidence, "confidence")
  try check(frame.values["audio.silence"] == nil, "missing stays missing")
  try check(
    frame.sessionID == source.sessionID && frame.sequence == 7 && frame.captureTime == 5_000_000
      && frame.faceTime == 5_000_000, "ordering fields and times")
  var short = back
  short.valid.removeLast()
  try check(short.frame(table: table, validate: validate) == nil, "short bitmap rejected")
  var order = InputOrder()
  try check(order.accept(back), "first accepted")
  try check(!order.accept(back), "duplicate rejected")
  var other = back
  other.sequence = 6
  try check(!order.accept(other), "old sequence rejected")
  other.sequence = 0
  other.epoch = 1
  try check(order.accept(other), "new epoch accepted")

  work.sync {
    got.removeAll()
    client.send(legacy)
  }
  try wait("legacy sample") { got.count == 1 }
  let old = work.sync { got[0] }
  try check(
    old.input == nil && old.capabilities == nil && old.audioLease == nil && old.values.count == 14,
    "legacy sample")
  let json = try JSONEncoder().encode(old)
  let keys = Set((try JSONSerialization.jsonObject(with: json) as? [String: Any] ?? [:]).keys)
  try check(keys == ["kind", "id", "mode", "hash", "seq", "values", "heat"], "legacy keys")
  let oldShape = try JSONDecoder().decode(LegacyPacket.self, from: json)
  let upgraded = try JSONDecoder().decode(Packet.self, from: JSONEncoder().encode(oldShape))
  try check(upgraded.values == legacy.values && upgraded.input == nil, "v0.1 to current")
  try check(Capabilities(channels: table).negotiate(upgraded.capabilities) == nil, "v0.1 peer")
  work.sync {
    client.close()
    server.close()
  }
}

/// Inject arrival order before TLS. Wait for each delivery so Link's latest-only queue
/// cannot introduce extra loss. Only capture timestamps simulate 30 fps.
func checkSampleRecovery(_ net: Loopback) throws {
  let (client, server) = try net.pair()
  defer { work.sync { client.close(); server.close() } }
  let source = UUID(), session = UUID(), revision = UUID()
  let channels = table.sorted()
  let frames = (0..<12).map { i -> InputFrame in
    var values = faceValues
    values["audio.open"] = Float(i) / 16
    var frame = input(UInt64(i % 6), at: 1_000_000 + Int64(i) * 1_000_000 / 30, values: values)
    frame.sessionID = source
    frame.epoch = UInt64(i / 6)
    return frame
  }
  var received: [Packet] = []
  work.sync { server.packet = { received.append($0) } }
  func replay(_ arrivals: [Int]) throws -> [Int64] {
    var order = InputOrder()
    var accepted: [Int64] = []
    for i in arrivals {
      let expected = frames[i]
      let wire = WireInput(expected, session: session, model: "model", revision: revision, table: channels)
      work.sync { client.send(Packet(kind: "sample", input: wire)) }
      try wait("sample delivery \(i)") { !received.isEmpty }
      let packet = work.sync { received.removeFirst() }
      guard packet.kind == "sample", let back = packet.input, back.session == session,
        back.model == "model", back.revision == revision,
        let decoded = back.frame(table: channels, validate: validate)
      else { throw CheckFailure(text: "sample transfer \(i)") }
      try check(
        decoded.sessionID == source && decoded.epoch == expected.epoch
          && decoded.sequence == expected.sequence && decoded.captureTime == expected.captureTime
          && decoded.values == expected.values, "restored sample \(i)")
      if order.accept(back) { accepted.append(decoded.captureTime) }
    }
    return accepted
  }
  let normal = try replay(Array(frames.indices))
  try check(normal == frames.map(\.captureTime), "normal delivery across sequence restart")
  // Lose 2, delay 1 behind 3, duplicate 3 and 8, deliver 5 after the restart at 6.
  let impaired = try replay([0, 3, 1, 3, 4, 6, 7, 5, 8, 8, 9, 10, 11])
  try check(
    impaired == [0, 3, 4, 6, 7, 8, 9, 10, 11].map { normal[$0] },
    "recover after loss, reordering, duplicates and late previous epoch")
}

/// Both microphones, both render modes and both route tags, over real connections.
/// The route tag is carried only; no USB or Wi-Fi interface is involved.
func checkMatrix(_ net: Loopback, mode: Mode, source: MicrophoneSource) throws {
  let name = "phone=\(mode.phone) usb=\(mode.usb) \(source)"
  let (phoneLink, macLink) = try net.pair()
  let skew: Int64 = 500_000_000
  var t: Int64 = 10_000_000  // confined to work
  let phoneCapture = SimulatedCapture(), macCapture = SimulatedCapture()
  let defaults = MemoryDefaults(suiteName: "transport-check-memory")!
  // Only immediate callbacks run; renewal timers never fire, so time is fully injected.
  let schedule: Microphone.Schedule = { delay, block in
    if delay == 0 { work.async(execute: block) }
  }
  var phone: Microphone!, mac: Microphone!
  var atPhone: [Packet] = [], atMac: [Packet] = []
  let session = UUID()
  work.sync {
    phone = Microphone(
      phone: true, capture: phoneCapture, defaults: defaults, time: { t },
      schedule: schedule, voiceShape: { false })
    mac = Microphone(
      phone: false, capture: macCapture, defaults: defaults, time: { t + skew },
      schedule: schedule, voiceShape: { false })
    phoneLink.packet = {
      atPhone.append($0)
      phone.receive($0)
    }
    macLink.packet = {
      atMac.append($0)
      mac.observe($0)
      mac.receive($0)
    }
  }
  // A second block, so that the initial availability callbacks have already run.
  work.sync {
    phone.attach(session: session) { phoneLink.send($0) }
    mac.attach(session: session) { macLink.send($0) }
    var preferences = phone.status.preferences
    preferences.mode = source == .iphone ? .iphone : .mac
    phone.setPreferences(preferences)
    phone.setDemand(true)
  }
  try wait("\(name): selected capture only") {
    source == .iphone
      ? phoneCapture.demand && !macCapture.demand : macCapture.demand && !phoneCapture.demand
  }

  let count = 8
  var lastTime: Int64 = 0
  work.sync {
    let capture = source == .iphone ? phoneCapture : macCapture
    let offset = source == .iphone ? 0 : skew
    lastTime = t
    for i in 0..<count {
      capture.onFeatures?(
        t - Int64(count - 1 - i) * 10_000 + offset,
        ["audio.open": Float(i + 1) / 10, "audio.speech": 1, "audio.closure": 0], 1)
    }
  }
  // Call on work only.
  func enriched(_ time: Int64) -> InputFrame {
    var frame = input(1, at: time, values: faceValues)
    frame.faceTime = nil
    phone.enrich(&frame)
    return frame
  }
  let newest = Float(count) / 10
  try wait("\(name): last audio sample survives coalescing") {
    abs((enriched(lastTime).values["audio.open"] ?? -1) - newest) < 0.001
  }
  try work.sync {
    for i in 0..<count {
      let value = enriched(lastTime - Int64(count - 1 - i) * 10_000).values["audio.open"] ?? -1
      try check(abs(value - Float(i + 1) / 10) < 0.001, "\(name): history \(i)")
    }
    let decayed = enriched(lastTime + 60_000).confidence["audio.open"] ?? -1
    try check(abs(decayed - 0.5) < 0.001, "\(name): decays")
    try check(enriched(lastTime + 120_001).values["audio.open"] == nil, "\(name): expires")
  }

  let revision = UUID()
  let image = mode.phone ? Data((0..<32_768).map { UInt8(truncatingIfNeeded: $0) }) : nil
  var sentLease = false
  work.sync {
    t += 300_000  // past the piggyback interval
    var frame = Packet(
      kind: "frame", mode: mode, seq: 1,
      values: mode.phone ? [] : Channel.all.map { faceValues[$0.id]! }, image: image)
    phone.piggyback(&frame)
    sentLease = frame.audioLease != nil
    phoneLink.send(frame)
    var sample = Packet(kind: "sample", mode: mode)
    sample.input = WireInput(
      enriched(lastTime), session: session, model: "model", revision: revision, table: table)
    phoneLink.send(sample)
  }
  try wait("\(name): frame and sample") {
    atMac.contains { $0.kind == "frame" } && atMac.contains { $0.kind == "sample" }
  }
  try work.sync {
    let frame = atMac.first { $0.kind == "frame" }!
    let sample = atMac.first { $0.kind == "sample" }!
    try check(frame.mode == mode && sample.mode == mode, "\(name): tags")
    try check(
      frame.image == image && frame.values.count == (mode.phone ? 0 : 14), "\(name): render shape")
    try check(sentLease == (source == .mac), "\(name): renewal only for a Mac loan")
    let decoded = sample.input?.frame(table: table, validate: validate)
    try check(sample.input?.revision == revision, "\(name): revision")
    try check(decoded?.audioSource == source.rawValue, "\(name): source")
    try check(abs((decoded?.values["audio.open"] ?? -1) - newest) < 0.001, "\(name): audio value")
    try check(decoded?.values["audio.closure"] == 0, "\(name): measured zero")

    // Audio crosses the wire as named statistics only.
    let features = atPhone.filter { $0.kind == "audioFeatures" }
    try check(source == .mac ? !features.isEmpty : features.isEmpty, "\(name): audio direction")
    for p in features {
      let body = try JSONSerialization.jsonObject(with: p.image ?? Data()) as? [String: Any] ?? [:]
      try check(
        Set(body.keys) == ["session", "epoch", "samples", "t1", "t2", "t3"], "\(name): payload keys")
      let samples = body["samples"] as? [[String: Any]] ?? []
      try check(
        !samples.isEmpty && samples.count <= MicrophoneTiming.history
          && samples.allSatisfy { Set($0.keys) == ["time", "values", "confidence"] },
        "\(name): no PCM")
    }
  }

  if source == .mac && !mode.phone {
    // The expired loan must stop the capture at its next feature.
    let stopped: Bool = work.sync {
      t += MicrophoneTiming.lease + 1
      macCapture.onFeatures?(t + skew, ["audio.open": 1], 1)
      return !macCapture.demand
    }
    try check(stopped, "\(name): lease expiry")
  }
  work.sync { phone.setDemand(false) }
  try wait("\(name): stops with demand") { !phoneCapture.demand && !macCapture.demand }
  try check(work.sync { enriched(lastTime).values["audio.open"] == nil }, "\(name): old generation")
  work.sync {
    phone.attach(session: nil, send: nil)
    mac.attach(session: nil, send: nil)
    phoneLink.close()
    macLink.close()
  }
}

let net = Loopback()
func checkRenderSelection() throws {
  let plugged = RenderHealth(lowPower: false)
  let battery = RenderHealth(battery: 65, lowPower: false)
  let low = RenderHealth(battery: 20, lowPower: false)
  let slow = RenderHealth(lowPower: false, renderMS: 34)
  let wifi = Mode(phone: true, usb: false)
  let usb = Mode(phone: true, usb: true)
  func switches(_ mode: Mode, _ mac: RenderHealth, _ phone: RenderHealth) -> Bool {
    var selector = RenderSelector()
    return (0...5).contains { selector.evaluate(at: Double($0), mode: mode, mac: mac, phone: phone) }
  }
  let acSaver = RenderHealth(lowPower: true)
  let batterySaver = RenderHealth(battery: 95, lowPower: true)
  let phoneSaver = RenderHealth(battery: 25, lowPower: true)
  for mode in [wifi, usb] {
    try check(switches(mode, acSaver, phoneSaver), "both savers, Mac on AC, phone at 25%")
    try check(!switches(Mode(phone: false, usb: mode.usb), acSaver, phoneSaver),
              "keep rendering on powered Mac with both savers active")
  }
  try check(switches(wifi, acSaver, battery), "AC saver returns wireless rendering to Mac")
  try check(!switches(Mode(), acSaver, battery), "AC saver alone does not offload")
  try check(!switches(Mode(usb: true), acSaver, plugged), "AC saver alone keeps USB renderer")
  try check(switches(Mode(), batterySaver, plugged), "respect saver on battery")
  try check(switches(Mode(), RenderHealth(lowPower: true, renderMS: 34), plugged),
            "AC saver still offloads slow GPU")
  for wired in [true, false] {
    for cpu in [true, false] {
      var pressure = RenderSelector()
      let local = Mode(phone: false, usb: wired)
      for second in 0...5 {
        try check(pressure.evaluate(at: Double(second), mode: local, mac: plugged, phone: plugged,
                                    cpuBusy: cpu, memoryBusy: !cpu) == (second == 5),
                  "Mac pressure overrides transport preference")
      }
      try check(!pressure.evaluate(at: 42, mode: local, mac: plugged, phone: plugged,
                                   phoneHot: true, cpuBusy: true), "protect hot phone")
      for second in 43...50 {
        try check(!pressure.evaluate(at: Double(second), mode: local, mac: plugged, phone: low,
                                     memoryBusy: true), "protect discharging phone")
      }
    }
  }
  var delivery = RenderSelector()
  let videoMode = Mode(phone: true, usb: true)
  for second in 0...9 {
    try check(delivery.evaluate(at: Double(second), mode: videoMode, mac: plugged, phone: plugged,
                                receivedFPS: second == 3 ? 30 : 15) == (second == 9),
              "only sustained poor delivery should move video to PC")
  }
  for second in 10...50 {
    try check(!delivery.evaluate(at: Double(second), mode: Mode(phone: false, usb: true),
                                 mac: plugged, phone: plugged, cpuBusy: true, receivedFPS: 30),
              "small tracking packets do not prove video has recovered")
  }
  var hot = RenderSelector()
  try check(hot.evaluate(at: 1, mode: Mode(), mac: plugged, phone: plugged, macHot: true),
            "hot Mac hands off immediately")
  hot.handoffFailed(at: 2)
  try check(!hot.evaluate(at: 3, mode: Mode(), mac: plugged, phone: plugged, macHot: true),
            "failed handoff backs off")
  try check(switches(wifi, plugged, plugged), "avoid wireless video")
  try check(!switches(usb, plugged, plugged), "keep USB renderer on tie")
  try check(switches(usb, plugged, battery), "USB can still discharge")
  try check(switches(Mode(phone: false, usb: true), battery, plugged), "prefer powered phone")
  try check(!switches(wifi, low, plugged), "protect low Mac battery")
  try check(switches(usb, battery, low), "protect low phone battery")
  try check(switches(usb, plugged, slow), "phone encoder misses budget")
  var selector = RenderSelector()
  for second in 0...5 {
    try check(selector.evaluate(at: Double(second), mode: Mode(), mac: slow, phone: plugged)
              == (second == 5), "sustained GPU load")
  }
  for second in 6...45 {
    try check(!selector.evaluate(at: Double(second), mode: wifi, mac: plugged, phone: plugged),
              "idle GPU does not imply recovery")
  }
  try check(selector.evaluate(at: 46, mode: wifi, mac: plugged, phone: plugged, phoneHot: true),
            "thermal override")
  try check(!selector.evaluate(at: 47, mode: wifi, mac: plugged, phone: plugged,
                               macHot: true, phoneHot: true), "avoid hot destination")
}

func checkDatagrams(_ net:Loopback) throws {
  let payload = Data((0..<32000).map { UInt8(truncatingIfNeeded:$0) })
  let chunks = Fragments.split(payload,lane:0,sequence:1)
  var assembly = Fragments()
  try check(assembly.accept(chunks[0],at:1) == nil, "partial")
  try check(assembly.accept(chunks[0],at:1) == nil, "duplicate")
  try check(assembly.accept(chunks[1],at:1.06) == nil, "expired")
  let newer = Fragments.split(payload,lane:0,sequence:2)
  try check(newer.reversed().compactMap { assembly.accept($0,at:2) } == [payload],"reverse order")
  try check(chunks.compactMap { assembly.accept($0,at:2) }.isEmpty,"old frame")
  let (client,server) = try net.pair()
  var got = [Packet]()
  work.sync {
    client.packet = { [weak client] p in
      if ["mediaPort","syncPort"].contains(p.kind) { client?.realtime.connect(p) }
      else { got.append(p) }
    }
    server.realtime.listen()
  }
  try wait("QUIC ready") { client.realtime.acknowledged && server.realtime.acknowledged }
  try wait("sync ready") { client.bulkReady && server.bulkReady }
  work.sync {
    server.send(Packet(kind:"modelData", image:payload))
    server.send(Packet(kind:"frame",seq:1,image:payload,videoVersion:2))
  }
  try wait("concurrent streams") { got.count == 2 }
  try check(work.sync { got.allSatisfy { $0.image == payload } },"QUIC payloads")
  work.sync {
    server.realtime.stop()
    server.send(Packet(kind:"frame",seq:2,image:payload,videoVersion:2))
  }
  try wait("TLS fallback") { got.last?.seq == 2 }
  work.sync { client.close(); server.close() }
}

var failed: String?
do {
  try checkRenderSelection()
  try net.start()
  try checkDatagrams(net)
  try checkQueues(net)
  try checkWire(net)
  try checkSampleRecovery(net)
  for phone in [false, true] {
    for usb in [false, true] {
      for source in MicrophoneSource.allCases {
        try checkMatrix(net, mode: Mode(phone: phone, usb: usb), source: source)
      }
    }
  }
} catch let e as CheckFailure {
  failed = e.text
} catch {
  failed = "\(error)"
}
net.stop()
if let failed {
  print("FAIL \(failed)")
  exit(1)
}
print("\(checks) transport checks passed")
