import CryptoKit
import Foundation

/// Learning state for one mic. A take is a list of VoiceFrame, so only statistics exist in
/// memory and nothing here can reproduce sound.
final class VoiceCalibration {
  static let recorded = 60  // 0.6 s per take
  static let trim = 8  // drop 80 ms of onset and offset
  private(set) var takes: [[VoiceFrame]] = []
  private var frames: [VoiceFrame] = []
  private var open = false

  private var retry: Int?
  private var threshold: Float = -55
  private var pause = 0
  private(set) var needsPause = false
  private(set) var hint = ""
  var index: Int { retry ?? takes.count }
  var label: String { VoiceProfile.labels[min(index / 3, 5)] }
  var repetition: Int { min(index, VoiceProfile.takes - 1) % 3 + 1 }
  var recording: Bool { open }
  var progress: Float { Float(frames.count) / Float(Self.recorded) }
  var complete: Bool { index == VoiceProfile.takes }

  // One sustained sound must never supply two repetitions.
  func observePause(_ frame: VoiceFrame?) {
    guard needsPause else { return }
    if let frame, frame.valid, !frame.clipped, frame.db <= threshold || frame.pitch == nil {
      pause += 1
      if pause >= 15 { needsPause = false }
    } else { pause = 0 }
  }

  func interruptTake() {
    frames.removeAll(keepingCapacity: true)
    pause = 0
  }

  func beginTake() {
    frames.removeAll(keepingCapacity: true)
    open = true
  }
  /// Appends one valid frame. Returns true when the take is complete.
  @discardableResult func ingest(_ f: VoiceFrame) -> Bool {
    guard open, index < VoiceProfile.takes else { return false }
    guard f.valid, !f.clipped else {
      interruptTake()
      hint = f.clipped ? "音が割れています。少しマイクから離れてください" : ""
      return false
    }
    let silence = index < 3
    if silence {
      guard f.db < -35 else {
        interruptTake()
        hint = "周囲が静かになるのを待っています"
        return false
      }
    } else {
      // Start only on voiced input. Tolerate brief pitch dropouts inside a vowel.
      guard f.db > threshold, f.pitch != nil || !frames.isEmpty else {
        if frames.count >= VoiceProfile.minimum + 2 * Self.trim {
          return acceptSegment(silence: false)
        }
        if frames.count >= 10 { hint = "もう少し長く声を伸ばしてください" }
        else if f.pitch != nil && f.db <= threshold { hint = "もう少し大きな声で発音してください" }
        interruptTake()
        return false
      }
    }
    frames.append(f)
    if frames.count >= 10 { hint = "" }
    guard frames.count >= Self.recorded else { return false }
    return acceptSegment(silence: silence)
  }

  private func acceptSegment(silence: Bool) -> Bool {
    let segment = Array(frames.dropFirst(Self.trim).dropLast(Self.trim))
    interruptTake()
    guard let stats = VoiceStatistics(segment) else { return false }
    if !silence && (stats.deviation >= 8 || segment.compactMap(\.pitch).count < segment.count / 2) {
      hint = "一定の声で、はっきり発音してください"
      return false
    }
    if let retry { takes[retry] = segment } else { takes.append(segment) }
    retry = nil
    open = false
    needsPause = !silence
    if takes.count % 3 == 0 {
      switch VoiceProfile.validateGroups(takes) {
      case .success(let groups):
        threshold = max(-55, groups[0].db + 12)
      case .failure(let issue):
        // Keep all other slots, including later takes in the same group.
        switch issue {
        case .short(let i), .clipped(let i), .invalid(let i), .unevenSilence(let i),
             .quiet(let i), .unsteady(let i), .unvoiced(let i), .mixed(let i):
          retry = i
        case .loudSilence, .count: retry = takes.count - 1
        }
        hint = silence ? "音が入った回だけ録り直します" : "母音を区別できなかった回だけ録り直します"
      }
    }
    return true
  }
  /// Discards every unfinished take.
  func cancel() {
    retry = nil
    threshold = -55
    needsPause = false
    pause = 0
    hint = ""
    takes = []
    frames.removeAll(keepingCapacity: true)
    open = false
  }
  func finish() -> Result<VoiceProfile, CalibrationIssue> {
    open = false
    return VoiceProfile.build(takes)
  }
}

/// A learned result awaiting the user's decision. Statistics only, never persisted by itself.
struct VoiceCandidate {
  let id = UUID()
  /// Profile key of the mic the takes were recorded on.
  let input: String
  let profile: VoiceProfile
  /// The statistics in use when learning finished, if any.
  let before: VoiceProfile?

  /// Vowel probabilities (A, I, U, E, O) of one live frame under both profiles.
  func compare(_ coefficients: [Float]) -> (before: [Float]?, after: [Float]) {
    (before?.classify(coefficients).probabilities, profile.classify(coefficients).probabilities)
  }
  /// Saves only when the decision refers to this candidate and its mic is still the input.
  func accept(_ decision: UUID, input current: String, into store: VoiceProfileStore) -> Bool {
    decision == id && current == input && store.save(profile, for: input)
  }
}

/// Saved statistics only, kept per input device on this device. Nothing here is sent or synced.
/// One previous generation per input is kept so that the last change can be undone.
final class VoiceProfileStore {
  // Called on the capture queue. Store both generations in the same atomic replacement.
  private enum Undo: Codable {
    case unlearned
    case learned(VoiceProfile)
  }
  private struct Entry: Codable {
    var current: VoiceProfile
    var undo: Undo?

    var valid: Bool {
      if case .learned(let prior) = undo, !prior.valid { return false }
      return current.valid
    }
  }
  private typealias Profiles = [String: Entry]
  private let storage: AdaptationStorage

  init(storage: AdaptationStorage = .local("voice-profiles-v1.json")) {
    self.storage = storage
  }

  // The file name scopes the feature schema. Never put raw device UIDs in paths or JSON.
  private func key(_ input: String) -> String? {
    guard !input.isEmpty else { return nil }
    return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
  }

  private func read() -> Profiles? {
    guard let data = storage.load() else { return [:] }
    guard let profiles = try? JSONDecoder().decode(Profiles.self, from: data),
      profiles.values.allSatisfy(\.valid)
    else { return nil }
    return profiles
  }

  private func write(_ profiles: Profiles) -> Bool {
    guard let data = try? JSONEncoder().encode(profiles) else { return false }
    return storage.save(data)
  }

  func identifier(_ input: String) -> String? { key(input) }
  func snapshot() -> [String: Data] {
    (read() ?? [:]).compactMapValues { try? JSONEncoder().encode($0) }
  }
  func merge(_ updates: [String: Data], removing: Set<String>) -> Bool {
    guard var profiles = read() else { return false }
    for (id, data) in updates {
      guard let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.valid else { return false }
      profiles[id] = entry
    }
    for id in removing { profiles[id] = nil }
    return write(profiles)
  }

  func profile(for input: String) -> VoiceProfile? {
    guard let id = key(input) else { return nil }
    return read()?[id]?.current
  }

  @discardableResult func save(_ profile: VoiceProfile, for input: String) -> Bool {
    guard profile.valid, let id = key(input), var next = read() else { return false }
    let undo = next[id].map { Undo.learned($0.current) } ?? .unlearned
    next[id] = Entry(current: profile, undo: undo)
    return write(next)
  }

  func canRestore(for input: String) -> Bool {
    guard let id = key(input) else { return false }
    return read()?[id]?.undo != nil
  }

  @discardableResult func restore(for input: String) -> Bool {
    guard let id = key(input), var next = read(), let undo = next[id]?.undo else { return false }
    switch undo {
    case .unlearned: next[id] = nil
    case .learned(let prior): next[id] = Entry(current: prior)
    }
    return write(next)
  }

  @discardableResult func remove(for input: String) -> Bool {
    guard let id = key(input), var next = read() else { return false }
    return next.removeValue(forKey: id) == nil || write(next)
  }

  /// Explicitly clearing all inputs also permits recovery from a damaged file.
  @discardableResult func reset() -> Bool { write([:]) }
}
