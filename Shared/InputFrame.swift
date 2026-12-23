import Foundation

/// One snapshot of the common input contract (§3). Times are monotonic uptimes of the
/// iPhone in microseconds. A channel that was not measured is absent, never zero.
struct InputFrame {
  var sessionID: UUID
  var epoch: UInt64
  var sequence: UInt64
  var captureTime: Int64
  var duration: Int64
  var faceTime: Int64?
  var values: [String: Float]
  var confidence: [String: Float]
  var audioEpoch: UInt64 = 0
  var audioSource: String? = nil
  /// Per-frame provenance only. The personal calibration stays on the phone.
  var personalJaw = false
  var measuredGaze = false
  var visibility: Float = 1
  var faceMissing = false
  var mouthCover: Float = 0
}

func microseconds(_ seconds: Double) -> Int64 { Int64(seconds * 1e6) }

/// Optional on `prepare`, `ready`, `frame` and `ack`. A peer that sends none is v0.1.
struct Capabilities: Codable, Equatable {
  var input = 2, rules = 2, audio = 1, extras = 1
  /// Optional inference outputs and their schema versions (§10.2). Empty without providers.
  var outputs = [String: Int]()
  var channels = [String]()
}

extension Capabilities {
  var supportsRules: Bool { rules >= 2 }
  var supportsManifests: Bool { extras >= 1 }

  private enum CodingKeys: String, CodingKey {
    case input, rules, audio, extras, outputs, channels
  }
  /// A field the peer did not send is a feature it lacks, never this build's version.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    input = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
    rules = try c.decodeIfPresent(Int.self, forKey: .rules) ?? 0
    audio = try c.decodeIfPresent(Int.self, forKey: .audio) ?? 0
    extras = try c.decodeIfPresent(Int.self, forKey: .extras) ?? 0
    outputs = try c.decodeIfPresent([String: Int].self, forKey: .outputs) ?? [:]
    channels = try c.decodeIfPresent([String].self, forKey: .channels) ?? []
  }

  /// What both ends support, or nil for the v0.1 contract. Both ends compute the same
  /// channel table, so only validity bits and values cross the wire afterwards.
  func negotiate(_ peer: Capabilities?) -> Capabilities? {
    guard let peer, min(input, peer.input) >= 2 else { return nil }
    return Capabilities(
      input: min(input, peer.input), rules: max(0, min(rules, peer.rules)),
      audio: max(0, min(audio, peer.audio)), extras: max(0, min(extras, peer.extras)),
      outputs: outputs.reduce(into: [:]) { out, pair in
        if let other = peer.outputs[pair.key] { out[pair.key] = min(pair.value, other) }
      },
      channels: Set(channels).intersection(peer.channels).sorted())
  }
}

/// Compact form of an `InputFrame` for a negotiated preview sample. `session` is the
/// committed transport session, `source` the input history that survives route changes.
struct WireInput: Codable {
  var session, source: UUID
  var epoch, sequence: UInt64
  var capture, duration: Int64
  var face: Int64?
  var model: String
  var revision: UUID
  var valid: Data
  var values, confidence: [Float]
  var audioEpoch: UInt64
  var audioSource: String?
  var personalJaw: Bool?
  var measuredGaze: Bool?
  var visibility: Float?
  var faceMissing: Bool?
  var mouthCover: Float?

  /// Far beyond any uptime, and small enough that sums of times cannot overflow.
  private static let timeRange: ClosedRange<Int64> = 0...(1 << 53)

  init(_ input: InputFrame, session: UUID, model: String, revision: UUID, table: [String]) {
    self.session = session
    source = input.sessionID
    epoch = input.epoch
    sequence = input.sequence
    capture = input.captureTime
    duration = input.duration
    face = input.faceTime
    self.model = model
    self.revision = revision
    audioEpoch = input.audioEpoch
    audioSource = input.audioSource
    personalJaw = input.personalJaw ? true : nil
    visibility = input.visibility < 1 ? input.visibility : nil
    mouthCover = input.mouthCover > 0 ? input.mouthCover : nil
    faceMissing = input.faceMissing ? true : nil
    measuredGaze = input.measuredGaze ? true : nil
    var bits = [UInt8](repeating: 0, count: (table.count + 7) / 8)
    var values = [Float](), confidence = [Float]()
    for (i, id) in table.enumerated() {
      guard let v = input.values[id], v.isFinite else { continue }
      bits[i / 8] |= 1 << (i % 8)
      values.append(v)
      let c = input.confidence[id] ?? 1
      confidence.append(c.isFinite ? min(1, max(0, c)) : 0)
    }
    valid = Data(bits)
    self.values = values
    self.confidence = confidence
  }

  /// Nil when the columns do not fit the table. A bad value only invalidates its channel.
  func frame(table: [String], validate: (String, Float) -> Float?) -> InputFrame? {
    let bits = [UInt8](valid)
    guard bits.count == (table.count + 7) / 8, values.count == confidence.count,
      bits.reduce(0, { $0 + $1.nonzeroBitCount }) == values.count,
      table.count % 8 == 0 || (bits.last ?? 0) >> (table.count % 8) == 0,
      Self.timeRange.contains(capture), Self.timeRange.contains(duration),
      face.map(Self.timeRange.contains) ?? true
    else { return nil }
    var frame = InputFrame(
      sessionID: source, epoch: epoch, sequence: sequence, captureTime: capture, duration: duration,
      faceTime: face, values: [:], confidence: [:], audioEpoch: audioEpoch, audioSource: audioSource,
      personalJaw: personalJaw == true && face != nil, measuredGaze: measuredGaze == true && face != nil)
    frame.visibility = min(1, max(0, visibility ?? 1))
    frame.mouthCover = min(1, max(0, mouthCover ?? 0))
    frame.faceMissing = faceMissing == true && face == nil
    var column = 0
    for (i, id) in table.enumerated() where bits[i / 8] & (1 << (i % 8)) != 0 {
      if let v = validate(id, values[column]), (0...1).contains(confidence[column]) {
        frame.values[id] = v
        frame.confidence[id] = confidence[column]
      }
      column += 1
    }
    return frame
  }
}

/// Orders samples of one input history. A new source starts over.
struct InputOrder {
  private var last: (source: UUID, epoch: UInt64, sequence: UInt64)?
  mutating func accept(_ input: WireInput) -> Bool {
    if let last, last.source == input.source,
      (input.epoch, input.sequence) <= (last.epoch, last.sequence)
    {
      return false
    }
    last = (input.source, input.epoch, input.sequence)
    return true
  }
}
