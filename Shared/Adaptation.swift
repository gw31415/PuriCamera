import Foundation

/// Manual, per-device face calibration (§10.1–4, personal adaptation). Only summary
/// statistics of explicit capture sessions are kept; nothing learns by itself.
struct AdaptationCalibration: Codable, Equatable {
  struct Curve: Codable, Equatable {
    var neutral: Float
    /// Value of the person's own full motion. Nil when no range example was accepted.
    var peak: Float?
    var gamma: Float = 1
    func map(_ x: Float) -> Float {
      let u = min(1, max(0, (x - neutral) / ((peak ?? 1) - neutral)))
      return gamma == 1 ? u : powf(u, gamma)
    }
  }
  struct ClosedMouth: Codable, Equatable {
    var pitch, jaw: Float
  }
  // Optional so profiles recorded before the downward sample remain readable.
  var downClosed: ClosedMouth?
  var curves: [String: Curve]
  /// Retained sample count of each labelled example, keyed by the step's name.
  var counts: [String: Int]

  var valid: Bool {
    if let downClosed {
      guard (-40 ... -10).contains(downClosed.pitch), (0...0.5).contains(downClosed.jaw),
        curves["jawOpen"] != nil else { return false }
    }
    return curves.allSatisfy { id, c in
      AdaptationStep.channels.contains(id) && c.neutral >= 0 && c.neutral <= AdaptationLimits.neutral
        && c.gamma >= 0.5 && c.gamma <= 2
        && (c.peak.map { $0 <= 1 && $0 - c.neutral >= AdaptationLimits.span - 0.001 } ?? true)
    }
  }

  /// Corrects the ARKit coefficients and moves the v0.1 channels derived from them by the
  /// same amount, so both evaluation paths see one coherent face. Head pose and gaze are
  /// never written. Invalid or absent coefficients stay as they are.
  @discardableResult func apply(_ values: inout [String: Float], strength: Float) -> Bool {
    guard strength.isFinite, strength > 0 else { return false }
    var personalJaw = false
    let strength = min(1, strength)
    var delta = [String: Float]()
    for (id, curve) in curves {
      let key = "arkit." + id
      guard let x = values[key], x.isFinite, x >= 0, x <= 1 else { continue }
      var adjusted = curve
      if id == "jawOpen", let downClosed, let pitch = values["ParamAngleY"], pitch.isFinite {
        // Interpolate the resting input, preserving the user's full-open endpoint.
        personalJaw = pitch < -4
        let fraction = min(1, max(0, (-pitch - 4) / (-downClosed.pitch - 4)))
        let blend = fraction * fraction * (3 - 2 * fraction)
        let ceiling = (curve.peak ?? 1) - AdaptationLimits.span
        let extra = max(0, min(ceiling, downClosed.jaw) - curve.neutral)
        adjusted.neutral += extra * blend
      }
      let y = x + (adjusted.map(x) - x) * strength
      values[key] = y
      delta[id] = y - x
    }
    func shift(_ id: String, _ amount: Float, _ range: ClosedRange<Float>) {
      guard amount != 0, let x = values[id], x.isFinite else { return }
      values[id] = min(range.upperBound, max(range.lowerBound, x + amount))
    }
    func d(_ id: String) -> Float { delta[id] ?? 0 }
    shift("ParamEyeLOpen", -d("eyeBlinkLeft"), 0...1)
    shift("ParamEyeROpen", -d("eyeBlinkRight"), 0...1)
    shift("ParamMouthOpenY", d("jawOpen"), 0...1)
    shift(
      "ParamMouthForm",
      d("mouthSmileLeft") + d("mouthSmileRight") - d("mouthFrownLeft") - d("mouthFrownRight"),
      -2...2)
    shift("ParamBrowLY", d("browInnerUp") - d("browDownLeft"), -1...1)
    shift("ParamBrowRY", d("browInnerUp") - d("browDownRight"), -1...1)
    return personalJaw
  }
}

enum AdaptationLimits {
  static let samples = 45, maxFaceAge: Int64 = 200_000
  static let settle: Int64 = 1_000_000, gap: Int64 = 300_000, timeout: Int64 = 8_000_000
  /// Highest resting value, smallest usable motion and largest wobble within one capture.
  static let neutral: Float = 0.5, span: Float = 0.2, spread: Float = 0.12, headSpread: Float = 8
  static let frontal: Float = 20
}

enum AdaptationStep: String, CaseIterable, Identifiable {
  case neutral, downClosed, blink, blinkHalf, jaw, jawHalf, smile, smileHalf, frown, pucker, browUp, browDown
  var id: String { rawValue }
  var label: String {
    switch self {
    case .neutral: "中立（正面で力を抜く）"
    case .downClosed: "下を向いて口を閉じる"
    case .blink: "両目を閉じる"
    case .blinkHalf: "両目を半分閉じる"
    case .jaw: "口を大きく開ける"
    case .jawHalf: "口を半分開ける"
    case .smile: "大きく笑う"
    case .smileHalf: "軽くほほえむ"
    case .frown: "口角を下げる"
    case .pucker: "唇をすぼめる"
    case .browUp: "眉を上げる"
    case .browDown: "眉を下げる"
    }
  }
  /// The full-range step whose response this half example calibrates.
  var full: AdaptationStep? {
    switch self {
    case .blinkHalf: .blink
    case .jawHalf: .jaw
    case .smileHalf: .smile
    default: nil
    }
  }
  var coefficients: [String] {
    switch full ?? self {
    case .neutral: Self.channels
    case .blink: ["eyeBlinkLeft", "eyeBlinkRight"]
    case .jaw, .downClosed: ["jawOpen"]
    case .smile: ["mouthSmileLeft", "mouthSmileRight"]
    case .frown: ["mouthFrownLeft", "mouthFrownRight"]
    case .pucker: ["mouthPucker", "mouthFunnel"]
    case .browUp: ["browInnerUp", "browOuterUpLeft", "browOuterUpRight"]
    case .browDown: ["browDownLeft", "browDownRight"]
    default: []
    }
  }
  static let channels = [
    "eyeBlinkLeft", "eyeBlinkRight", "jawOpen", "mouthSmileLeft", "mouthSmileRight",
    "mouthFrownLeft", "mouthFrownRight", "mouthPucker", "mouthFunnel", "browInnerUp",
    "browOuterUpLeft", "browOuterUpRight", "browDownLeft", "browDownRight",
  ]
}

/// Local persistence. The file is excluded from backups, so a calibration stays with the
/// device it was measured on.
struct AdaptationStorage {
  var load: () -> Data?
  var save: (Data) -> Bool

  static func local(_ name: String) -> AdaptationStorage {
    file(URL.applicationSupportDirectory.appendingPathComponent("PuriCamera", isDirectory: true)
      .appendingPathComponent(name))
  }

  static func file(_ url: URL) -> AdaptationStorage {
    AdaptationStorage(
      load: {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        // Only absence is nil. An unreadable file must fail JSON validation.
        catch { return Data() }
      },
      save: { data in
        // A fixed name, so that a copy left by a crash is replaced by the next save.
        var next = url.appendingPathExtension("tmp")
        let files = FileManager.default
        do {
          try files.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try? files.removeItem(at: next)
          // Exclude an empty file first; a calibration never exists unexcluded.
          try Data().write(to: next)
          var values = URLResourceValues()
          values.isExcludedFromBackup = true
          try next.setResourceValues(values)
          try data.write(to: next)
          // rename(2) replaces atomically and keeps the new file's exclusion.
          if rename(next.path, url.path) == 0 { return true }
        } catch {}
        try? files.removeItem(at: next)
        return false
      })
  }
}

/// All members belong to one serial queue (the session `work` queue in the app).
final class Adaptation {
  private struct Saved: Codable, Equatable {
    struct Slot: Codable, Equatable { var calibration: AdaptationCalibration? }
    var schema = 1
    var enabled = false
    var strength: Float = 1
    var current: AdaptationCalibration?
    var undo: Slot?
    var valid: Bool {
      schema == 1 && strength >= 0 && strength <= 1 && current?.valid != false
        && undo?.calibration?.valid != false
    }
  }
  struct Example: Equatable {
    var values: [String: Float]
    var count: Int
  }
  struct Metric: Identifiable, Equatable {
    var id: String
    var before, after: Float
  }
  struct State: Equatable {
    var enabled = false
    var strength: Float = 1
    var calibrated = false, canUndo = false
    var capturing: AdaptationStep?
    var progress: Float = 0
    var counts = [AdaptationStep: Int]()
    var hasCandidate = false
    var suggestDownClosed = false
    var metrics = [Metric]()
    var message = ""
  }
  private struct Capture {
    var step: AdaptationStep
    var start: Int64?, generation: Generation?, faceTime: Int64?, last: Int64?
    var samples = [[String: Float]]()
  }
  private struct Generation: Equatable {
    var session: UUID
    var epoch: UInt64
  }

  private let storage: AdaptationStorage
  private var saved: Saved
  private var capture: Capture?
  private var draft = [AdaptationStep: Example]()
  private var live = [String: Float]()
  private var message = ""
  private var published: Int64 = 0
  private var suspectedSince: Int64?
  private var lastSuspect: Int64?
  private var suggestDownClosed = false
  /// Called on the owning queue, on events and at most five times a second while live.
  var changed: (State) -> Void = { _ in }

  init(storage: AdaptationStorage) {
    self.storage = storage
    saved =
      storage.load().flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }.flatMap {
        $0.valid ? $0 : nil
      } ?? Saved()
  }

  var candidate: AdaptationCalibration? {
    let down = draft[.downClosed].flatMap { example -> AdaptationCalibration.ClosedMouth? in
      guard let pitch = example.values["ParamAngleY"], let jaw = example.values["jawOpen"] else { return nil }
      return .init(pitch: pitch, jaw: jaw)
    }
    guard let rest = draft[.neutral] else {
      guard let down, let sample = draft[.downClosed] else { return nil }
      var result = saved.current ?? AdaptationCalibration(curves: ["jawOpen": .init(neutral: 0)], counts: [:])
      result.downClosed = down
      result.counts[AdaptationStep.downClosed.rawValue] = sample.count
      return result
    }
    var curves = rest.values.filter { AdaptationStep.channels.contains($0.key) }.mapValues {
      AdaptationCalibration.Curve(neutral: $0)
    }
    for (step, example) in draft where step != .neutral && step != .downClosed && step.full == nil {
      for (id, peak) in example.values where curves[id] != nil {
        if peak - curves[id]!.neutral >= AdaptationLimits.span { curves[id]!.peak = peak }
      }
    }
    for (step, example) in draft where step.full != nil {
      for (id, half) in example.values {
        if let c = curves[id], let gamma = Self.gamma(half, c) { curves[id]!.gamma = gamma }
      }
    }
    return AdaptationCalibration(
      downClosed: down, curves: curves,
      counts: Dictionary(uniqueKeysWithValues: draft.map { ($0.key.rawValue, $0.value.count) }))
  }

  var state: State {
    var s = State(
      enabled: saved.enabled, strength: saved.strength, calibrated: saved.current != nil,
      canUndo: saved.undo != nil, capturing: capture?.step, message: message)
    s.suggestDownClosed = suggestDownClosed
    s.progress = Float(capture?.samples.count ?? 0) / Float(AdaptationLimits.samples)
    if let candidate {
      s.hasCandidate = true
      s.counts = draft.mapValues(\.count)
      var after = live
      candidate.apply(&after, strength: saved.strength)
      var before = live
      if saved.enabled { saved.current?.apply(&before, strength: saved.strength) }
      s.metrics = AdaptationStep.channels.compactMap { id in
        guard (draft[.neutral] != nil || id == "jawOpen"), candidate.curves[id] != nil, let raw = live["arkit." + id], (0...1).contains(raw),
          let a = before["arkit." + id], let b = after["arkit." + id]
        else { return nil }
        return Metric(id: id, before: a, after: b)
      }
    } else if let current = saved.current {
      s.counts = Dictionary(
        uniqueKeysWithValues: current.counts.compactMap { key, n in
          AdaptationStep(rawValue: key).map { ($0, n) }
        })
    }
    return s
  }

  /// Observes the raw frame for calibration, then corrects it in place. Disabled, zero
  /// strength, uncalibrated, faceless and stale frames pass through untouched.
  func process(_ input: inout InputFrame) {
    observe(input)
    correct(&input, enabled: saved.enabled, strength: saved.strength)
    suggestIfNeeded(input)
  }

  // A sustained opening is a reason to offer a check, never proof of a closed mouth.
  // Keep only the start time. Never learn from unlabelled frames.
  private func suggestIfNeeded(_ input: InputFrame) {
    guard !suggestDownClosed, capture == nil, draft.isEmpty,
      saved.current?.downClosed == nil, isFresh(input),
      let pitch = input.values["ParamAngleY"], (-40 ... -10).contains(pitch),
      let jaw = input.values["arkit.jawOpen"], (0...0.5).contains(jaw),
      let close = input.values["arkit.mouthClose"], (0...1).contains(close),
      (input.values[AudioChannel.speech] ?? 0) < 0.3,
      (0.035...0.45).contains(LipSync.lipOpening(jaw: jaw, close: close, input: input.values))
    else { suspectedSince = nil; return }
    let time = input.captureTime
    defer { lastSuspect = time }
    guard let start = suspectedSince, let lastSuspect, time >= lastSuspect,
      time - lastSuspect <= AdaptationLimits.gap else { suspectedSince = time; return }
    if time - start >= 1_000_000 {
      suggestDownClosed = true
      publish()
    }
  }

  private func isFresh(_ input: InputFrame) -> Bool {
    guard input.mouthCover == 0, let face = input.faceTime, face >= 0, input.captureTime >= face else { return false }
    return input.captureTime - face <= AdaptationLimits.maxFaceAge
  }

  /// Pure evaluation for a local draft. Never advances capture or publishes metrics.
  func correct(_ input: inout InputFrame, enabled: Bool, strength: Float) {
    // A draft preview can reuse a live frame after replacing its face with raw values.
    input.personalJaw = false
    guard enabled, isFresh(input), let calibration = saved.current else { return }
    input.personalJaw = calibration.apply(&input.values, strength: strength)
  }

  private func observe(_ input: InputFrame) {
    guard input.captureTime >= 0, input.faceTime ?? 0 >= 0 else {
      let hadLive = !live.isEmpty
      live = [:]
      if capture != nil { fail("時刻が不正なため中止しました") }
      else if hadLive { publish() }
      return
    }
    let fresh = isFresh(input)
    if capture != nil { collect(input, fresh: fresh) }
    if !draft.isEmpty {
      let lost = !fresh && !live.isEmpty
      live = fresh ? input.values : [:]
      if lost || input.captureTime - published >= 200_000 || input.captureTime < published {
        published = input.captureTime
        publish()
      }
    }
  }

  /// Camera interruption or loss of demand. Only the unfinished capture is dropped.
  func reset() {
    suspectedSince = nil
    live = [:]
    if capture != nil {
      capture = nil
      message = "カメラが中断したため、この収録を中止しました"
    }
    publish()
  }

  func begin(_ step: AdaptationStep) {
    guard step == .neutral || step == .downClosed || draft[.neutral] != nil else {
      message = "先に中立を収録してください"
      return publish()
    }
    if let full = step.full, draft[full] == nil {
      message = "先に「\(full.label)」を収録してください"
      return publish()
    }
    if step == .downClosed {
      draft[.downClosed] = nil
      suggestDownClosed = false
    }
    capture = Capture(step: step)
    suspectedSince = nil
    message = step == .downClosed ? "口を軽く閉じ、半開きになる角度まで下を向いてください" : "姿勢を保ってください"
    publish()
  }

  func abort() {
    capture = nil
    message = "収録を中止しました"
    publish()
  }

  /// Discards every unaccepted example.
  func cancel() {
    capture = nil
    draft = [:]
    live = [:]
    message = ""
    publish()
  }

  @discardableResult func accept() -> Bool {
    guard capture == nil, let candidate, candidate.valid else { return false }
    var next = saved
    next.undo = .init(calibration: saved.current)
    next.current = candidate
    next.enabled = true
    guard commit(next, "収録結果を適用しました") else { return false }
    draft = [:]
    live = [:]
    publish()
    return true
  }

  @discardableResult func undo() -> Bool {
    guard let slot = saved.undo else { return false }
    var next = saved
    next.current = slot.calibration
    next.undo = nil
    if next.current == nil { next.enabled = false }
    return commit(next, "適用前に戻しました")
  }

  /// Removes the calibration, its undo copy and any unaccepted examples.
  @discardableResult func delete() -> Bool {
    capture = nil
    draft = [:]
    live = [:]
    var next = saved
    next.current = nil
    next.undo = nil
    next.enabled = false
    return commit(next, "校正を削除しました")
  }

  func applyOptions(enabled: Bool, strength: Float) -> Bool {
    guard enabled != saved.enabled || strength != saved.strength else { return true }
    guard !enabled || saved.current != nil, (0...1).contains(strength) else { return false }
    var next = saved
    next.enabled = enabled
    next.strength = strength
    return commit(next, "")
  }

  func setEnabled(_ on: Bool) {
    var next = saved
    next.enabled = on
    commit(next, "")
  }

  func setStrength(_ x: Float) {
    guard x.isFinite else { return }
    var next = saved
    next.strength = min(1, max(0, x))
    commit(next, "")
  }

  var snapshot: Data? { try? JSONEncoder().encode(saved) }
  func receive(_ data: Data) -> Bool {
    guard let next = try? JSONDecoder().decode(Saved.self, from: data), next.valid else { return false }
    guard commit(next, "") else { return false }
    cancel()
    return true
  }

  @discardableResult private func commit(_ next: Saved, _ done: String) -> Bool {
    let ok = (try? JSONEncoder().encode(next)).map(storage.save) ?? false
    if ok { saved = next }
    message = ok ? done : "保存できませんでした"
    publish()
    return ok
  }

  private func publish() { changed(state) }

  private func fail(_ reason: String) {
    capture = nil
    message = reason
    publish()
  }

  private func collect(_ input: InputFrame, fresh: Bool) {
    guard var c = capture else { return }
    let t = input.captureTime
    let generation = Generation(session: input.sessionID, epoch: input.epoch)
    if let old = c.generation, old != generation { return fail("入力が切り替わったため中止しました") }
    c.generation = generation
    let start = c.start ?? t
    c.start = start
    if t < c.last ?? start { return fail("時刻が戻ったため中止しました") }
    if t - start > AdaptationLimits.timeout {
      return fail(c.step == .downClosed ? "正面から10〜40度ほど下を向き、顔全体をカメラに映してください" : "顔を安定して検出できませんでした")
    }
    if let last = c.last, t - last > AdaptationLimits.gap {
      return fail("顔の追跡が途切れたため中止しました")
    }
    capture = c
    guard t - start >= AdaptationLimits.settle, fresh, input.faceTime != c.faceTime else { return }
    var sample = [String: Float]()
    for id in c.step.coefficients {
      guard let x = input.values["arkit." + id], x.isFinite, x >= 0, x <= 1 else { return }
      sample[id] = x
    }
    for id in ["ParamAngleX", "ParamAngleY", "ParamAngleZ"] {
      guard let x = input.values[id], x.isFinite else { return }
      sample[id] = x
    }
    if c.step == .downClosed {
      guard (-40 ... -10).contains(sample["ParamAngleY"]!),
        abs(sample["ParamAngleX"]!) <= 20, abs(sample["ParamAngleZ"]!) <= 20 else {
        if !c.samples.isEmpty { return fail("下を向いたまま姿勢を保ち、もう一度収録してください") }
        return
      }
      let close = input.values["arkit.mouthClose"] ?? 0
      guard (0...1).contains(close) else { return }
      sample["mouthClose"] = close
    }
    c.faceTime = input.faceTime
    c.last = t
    c.samples.append(sample)
    capture = c
    if c.samples.count < AdaptationLimits.samples {
      if c.samples.count % 6 == 0 { publish() }
      return
    }
    finish(c)
  }

  private func finish(_ c: Capture) {
    var median = [String: Float]()
    for id in c.samples[0].keys {
      let sorted = c.samples.map { $0[id]! }.sorted()
      let spread = sorted[sorted.count * 9 / 10] - sorted[sorted.count / 10]
      let head = id.hasPrefix("Param")
      if spread > (head ? AdaptationLimits.headSpread : AdaptationLimits.spread) {
        return fail("動きが安定しませんでした。表情を保ってやり直してください")
      }
      if !head || (c.step == .downClosed && id == "ParamAngleY") { median[id] = sorted[sorted.count / 2] }
    }
    if c.step == .downClosed {
      guard let jaw = median["jawOpen"], let pitch = median["ParamAngleY"], jaw <= 0.5 else {
        return fail("口を軽く閉じたまま、もう一度収録してください")
      }
      let base = draft[.neutral] == nil ? saved.current : candidate
      let curve = base?.curves["jawOpen"] ?? .init(neutral: 0)
      guard jaw <= (curve.peak ?? 1) - AdaptationLimits.span else {
        return fail("口を開けたときとの差が小さいため、正面で「中立」と「口を大きく開ける」を収録してください")
      }
      let opening = LipSync.lipOpening(jaw: curve.map(jaw), close: median["mouthClose"], input: ["ParamAngleY": pitch])
      guard opening > 0.005 else {
        return fail("この角度では口が閉じています。下向きの補正は不要です。正面でも開く場合は「中立」を収録してください")
      }
    } else if c.step == .neutral {
      let turned = ["ParamAngleX", "ParamAngleY"].contains { id in
        abs(c.samples[c.samples.count / 2][id]!) > AdaptationLimits.frontal
      }
      if turned { return fail("正面を向いてやり直してください") }
      if median.values.contains(where: { $0 > AdaptationLimits.neutral }) {
        return fail("表情の力を抜いてやり直してください")
      }
      // Every other example was judged against the previous neutral.
      draft = [:]
    } else {
      let curves = candidate?.curves ?? [:]
      let usable = median.contains { id, x in
        guard let curve = curves[id] else { return false }
        return c.step.full == nil
          ? x - curve.neutral >= AdaptationLimits.span : Self.gamma(x, curve) != nil
      }
      if !usable {
        return fail(c.step.full == nil ? "動きが小さすぎます。大きく動かしてください" : "半分程度の強さでやり直してください")
      }
      if let half = AdaptationStep.allCases.first(where: { $0.full == c.step }) { draft[half] = nil }
    }
    draft[c.step] = Example(values: median, count: c.samples.count)
    capture = nil
    message = c.step == .downClosed ? "閉じた口に開きが検出されました。「収録結果を適用」で下向きの補正を保存できます。" : "収録しました"
    publish()
  }

  private static func gamma(_ half: Float, _ curve: AdaptationCalibration.Curve) -> Float? {
    guard let peak = curve.peak else { return nil }
    let u = (half - curve.neutral) / (peak - curve.neutral)
    guard u >= 0.15, u <= 0.85 else { return nil }
    return min(2, max(0.5, log(0.5) / log(u)))
  }
}
