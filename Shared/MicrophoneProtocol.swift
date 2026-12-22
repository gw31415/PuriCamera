import Foundation

/// Wire payloads and pure logic shared by both ends (§5, §6). Times are uptime microseconds of
/// the sender's own clock. Nothing here carries PCM or learned voice statistics.
enum MicrophoneSource: String, Codable, CaseIterable { case iphone, mac }
enum MicrophoneMode: String, CaseIterable { case off, auto, iphone, mac }

enum MicrophoneTiming {
  static let lease: Int64 = 3_000_000
  /// Added before the other end treats a silent loan as over.
  static let margin: Int64 = 200_000
  static let renew: Int64 = 1_000_000
  static let piggyback: Int64 = 250_000
  static let expiry: Int64 = 120_000
  /// A returning preferred input must stay available this long before it takes over.
  static let stable: Int64 = 2_000_000
  static let maxTime: Int64 = 1 << 52
  static let maxPayload = 16_384
  static let history = 12
}

struct MicrophoneGrant: Codable {
  var session: UUID
  var epoch: UInt64
  /// A recent time read from the Mac's clock. The loan ends at most one lease after it, so a
  /// grant delayed in transit cannot outlive what the iPhone waits for.
  var anchor: Int64
  var t1: Int64
  /// Schema version of the voice shape the iPhone's user opted into. Absent: send none.
  var voiceShape: Int? = nil
}
/// iPhone → Mac: clock probe (`audioPing`), revocation (`audioRevoke`).
struct MicrophoneRequest: Codable {
  var session: UUID
  var epoch: UInt64 = 0
  var t1: Int64 = 0
}
/// Mac → iPhone, sent on events only.
struct MicrophoneRemoteStatus: Codable {
  var session: UUID
  var available: Bool
  var reason: String
  /// No grant at or below this epoch will be accepted any more.
  var revoked: UInt64
  var hello = false
  var t1: Int64?
  var t2: Int64?
  var t3: Int64
}
/// iPhone → Mac, for display.
struct MicrophonePhoneState: Codable {
  var session: UUID
  var message: String
  var source: MicrophoneSource?
}
/// Mac → iPhone "audioTrial".
struct MicrophoneTrial: Codable {
  var session: UUID
  var on: Bool
}
struct MicrophoneSample: Codable, Equatable {
  var time: Int64
  var values: [String: Float]
  var confidence: Float

  static let shapeKeys = VoiceShape.outputs.map(InferenceChannel.remote)

  var valid: Bool {
    time >= 0 && time < MicrophoneTiming.maxTime && confidence >= 0 && confidence <= 1
      && !values.isEmpty && values.count <= AudioChannel.all.count + Self.shapeKeys.count
      && values.allSatisfy { key, value in
        let width = key == InferenceChannel.remote(InferenceChannel.lipWidth)
        return (AudioChannel.all.contains(key) || Self.shapeKeys.contains(key))
          && value >= (width ? -1 : 0) && value <= (key == AudioChannel.pitch ? 2000 : 1)
      }
  }
}
/// Carries a short history, so keeping only the newest packet loses no interpolation points.
struct MicrophoneFeatures: Codable {
  var session: UUID
  var epoch: UInt64
  var samples: [MicrophoneSample]
  var t1: Int64
  var t2: Int64
  var t3: Int64
}

/// Four-timestamp estimate (RFC 5905 §8). The offset is remote minus local, taken from the
/// shortest round trip among the recent ones.
struct MicrophoneClock {
  private var samples: [(at: Int64, delay: Int64, offset: Int64)] = []

  var offset: Int64? { samples.min { $0.delay < $1.delay }?.offset }

  mutating func add(t1: Int64, t2: Int64, t3: Int64, t4: Int64) {
    let range = 0..<MicrophoneTiming.maxTime
    guard [t1, t2, t3, t4].allSatisfy(range.contains), t4 >= t1, t3 >= t2 else { return }
    let delay = (t4 - t1) - (t3 - t2)
    guard delay >= 0, delay <= 1_000_000 else { return }
    samples.removeAll { t4 - $0.at > 30_000_000 }
    samples.append((t4, delay, ((t2 - t1) + (t3 - t4)) / 2))
    if samples.count > 8 { samples.removeFirst() }
  }
  mutating func reset() { samples.removeAll() }
}

/// Bounded, time-ordered features in the iPhone's clock.
struct MicrophoneTimeline {
  private(set) var samples: [MicrophoneSample] = []

  mutating func add(_ sample: MicrophoneSample) {
    guard sample.valid else { return }
    var i = samples.count
    while i > 0, samples[i - 1].time >= sample.time { i -= 1 }
    if i < samples.count, samples[i].time == sample.time { return }
    samples.insert(sample, at: i)
    if samples.count > 64 { samples.removeFirst(samples.count - 64) }
  }
  mutating func reset() { samples.removeAll() }

  /// When the audio behind `value(at:)` was heard: `time` when interpolated, otherwise the
  /// time of the closest sample.
  func origin(at time: Int64) -> Int64? {
    if let a = samples.last(where: { $0.time <= time }),
      let b = samples.first(where: { $0.time >= time }), b.time - a.time <= MicrophoneTiming.expiry
    {
      return time
    }
    return samples.min { abs($0.time - time) < abs($1.time - time) }?.time
  }

  /// Interpolates between the neighbours of `time`; otherwise decays the closest one to 0
  /// confidence at the expiry.
  func value(at time: Int64) -> MicrophoneSample? {
    let after = samples.first { $0.time >= time }
    let before = samples.last { $0.time <= time }
    if let a = before, let b = after, b.time - a.time <= MicrophoneTiming.expiry {
      let u = b.time == a.time ? 0 : Float(time - a.time) / Float(b.time - a.time)
      var out = u < 0.5 ? a : b
      out.time = time
      out.confidence = a.confidence + (b.confidence - a.confidence) * u
      for (key, x) in a.values {
        if let y = b.values[key] { out.values[key] = x + (y - x) * u }
      }
      return out
    }
    guard
      var near = [before, after].compactMap({ $0 }).min(by: {
        abs($0.time - time) < abs($1.time - time)
      }), abs(near.time - time) < MicrophoneTiming.expiry
    else { return nil }
    near.confidence *= 1 - Float(abs(near.time - time)) / Float(MicrophoneTiming.expiry)
    near.time = time
    return near
  }
}

struct MicrophonePreferences: Equatable {
  var mode = MicrophoneMode.off
  var priority = MicrophoneSource.iphone
  var fallback = false
  /// Added to feature times; positive moves audio later.
  var trim = 0
  static let trimRange = -200...200

  var candidates: [MicrophoneSource] {
    switch mode {
    case .off: return []
    case .auto: return priority == .iphone ? [.iphone, .mac] : [.mac, .iphone]
    case .iphone: return fallback ? [.iphone, .mac] : [.iphone]
    case .mac: return fallback ? [.mac, .iphone] : [.mac]
    }
  }

  init() {}
  init(_ defaults: UserDefaults) {
    mode = defaults.string(forKey: "microphone.mode").flatMap(MicrophoneMode.init) ?? .off
    priority =
      defaults.string(forKey: "microphone.priority").flatMap(MicrophoneSource.init) ?? .iphone
    fallback = defaults.bool(forKey: "microphone.fallback")
    trim = Self.clamp(defaults.integer(forKey: "microphone.trim"))
  }
  static func clamp(_ x: Int) -> Int { min(trimRange.upperBound, max(trimRange.lowerBound, x)) }
  func save(_ defaults: UserDefaults) {
    defaults.set(mode.rawValue, forKey: "microphone.mode")
    defaults.set(priority.rawValue, forKey: "microphone.priority")
    defaults.set(fallback, forKey: "microphone.fallback")
    defaults.set(trim, forKey: "microphone.trim")
  }

  /// The first available candidate. A better one does not displace a working input until it
  /// has been available for a while; `retry` is when to look again.
  func choose(
    since: [MicrophoneSource: Int64], current: MicrophoneSource?, now: Int64
  ) -> (source: MicrophoneSource?, retry: Int64?) {
    guard let best = candidates.first(where: { since[$0] != nil }) else { return (nil, nil) }
    if let current, current != best, candidates.contains(current), since[current] != nil,
      let from = since[best], now - from < MicrophoneTiming.stable
    {
      return (current, from + MicrophoneTiming.stable)
    }
    return (best, nil)
  }
}
