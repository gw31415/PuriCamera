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

/// Saved statistics only, kept per input device on this device. Nothing here is sent or synced.
final class VoiceProfileStore {
  static let key = "audio.profiles.v1"
  private let defaults: UserDefaults?
  private var memory: [String: VoiceProfile] = [:]

  /// Pass nil to keep the store in memory (checks and previews).
  init(defaults: UserDefaults? = .standard) { self.defaults = defaults }
  private var all: [String: VoiceProfile] {
    if defaults == nil { return memory }
    guard let data = defaults?.data(forKey: Self.key),
      let saved = try? JSONDecoder().decode([String: VoiceProfile].self, from: data)
    else { return [:] }
    return saved
  }
  func profile(for input: String) -> VoiceProfile? {
    guard !input.isEmpty else { return nil }
    return all[input].flatMap { $0.valid ? $0 : nil }
  }
  func save(_ profile: VoiceProfile, for input: String) {
    guard profile.valid, !input.isEmpty else { return }
    var next = defaults == nil ? memory : all
    next[input] = profile
    write(next)
  }
  /// Removes one mic's statistics and keeps the others.
  func remove(for input: String) {
    var next = all
    guard next.removeValue(forKey: input) != nil else { return }
    write(next)
  }
  private func write(_ next: [String: VoiceProfile]) {
    if defaults == nil {
      memory = next
    } else if let data = try? JSONEncoder().encode(next) {
      defaults?.set(data, forKey: Self.key)
    }
  }
  /// Removes the statistics for every mic, with no recovery copy.
  func reset() {
    if defaults == nil { memory = [:] } else { defaults?.removeObject(forKey: Self.key) }
  }
}
