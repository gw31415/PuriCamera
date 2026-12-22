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

  var index: Int { takes.count }
  var label: String { VoiceProfile.labels[min(index / 3, 5)] }
  var repetition: Int { min(index, VoiceProfile.takes - 1) % 3 + 1 }
  var recording: Bool { open }
  var progress: Float { Float(frames.count) / Float(Self.recorded) }
  var complete: Bool { takes.count == VoiceProfile.takes }

  func beginTake() {
    frames.removeAll(keepingCapacity: true)
    open = true
  }
  /// Appends one valid frame. Returns true when the take is complete.
  @discardableResult func ingest(_ f: VoiceFrame) -> Bool {
    guard open, index < VoiceProfile.takes, f.valid else { return false }
    frames.append(f)
    guard frames.count >= Self.recorded else { return false }
    takes.append(Array(frames[Self.trim ..< Self.recorded - Self.trim]))
    frames.removeAll(keepingCapacity: true)
    open = false
    return true
  }
  /// Discards every unfinished take.
  func cancel() {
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
