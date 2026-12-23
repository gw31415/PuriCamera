import Foundation
import simd

/// ARKit eye axes are relative to the face, so turning the head is not a glance.
enum EyeDirection {
  static func measure(_ left: SIMD4<Float>, _ right: SIMD4<Float>, blink: SIMD2<Float>) -> SIMD2<Float>? {
    var sum = SIMD2<Float>.zero
    var weight: Float = 0
    for (axis, closed) in [(left, blink.x), (right, blink.y)] {
      guard axis.x.isFinite, axis.y.isFinite, axis.z.isFinite, axis.z > 0.5,
        closed.isFinite, closed < 0.8 else { continue }
      let open = 1 - max(0, closed)
      let angles = SIMD2<Float>(atan2(axis.x, axis.z), atan2(axis.y, hypot(axis.x, axis.z)))
      sum += angles * (open * open)
      weight += open * open
    }
    guard weight > 0 else { return nil }
    return sum / weight * (180 / Float.pi)
  }

  static func normalized(_ angles: SIMD2<Float>, center: SIMD2<Float>) -> SIMD2<Float> {
    // A glance across a nearby screen should use most of the model's eye travel.
    let v = (angles - center) / SIMD2<Float>(16, 12)
    // Keep small fixations unchanged, then expand deliberate glances smoothly.
    func travel(_ x: Float) -> Float {
      let t = min(1, max(0, (abs(x) - 0.08) / 0.32))
      let gain = 1 + 0.5 * t * t * (3 - 2 * t)
      return min(1, max(-1, x * gain))
    }
    return SIMD2(travel(v.x), travel(v.y))
  }
}

/// A completed center survives a camera interruption. Partial averages belong to one run.
struct FaceCenter {
  private(set) var orientation: simd_quatf?
  private(set) var position: SIMD3<Float>?
  private(set) var gaze = SIMD2<Float>.zero
  private var gazeSum = SIMD2<Float>.zero
  private var gazeCount = 0
  private var samples = 0
  private var candidate: simd_quatf?
  private var positionSum = SIMD3<Float>()
  private var count = 0
  var empty: Bool { samples == 0 }

  mutating func beginManual() {
    gazeSum = .zero
    gazeCount = 0
    candidate = nil
    count = 0
    positionSum = .zero
  }
  mutating func discardPartial() {
    if samples < 30 { self = FaceCenter() } else { beginManual() }
  }
  mutating func sample(_ rotation: simd_quatf, _ point: SIMD3<Float>, manual: Bool, eyeAngles: SIMD2<Float>? = nil) -> Bool {
    if manual {
      if let eyeAngles { gazeSum += eyeAngles; gazeCount += 1 }
      count += 1
      candidate = simd_slerp(candidate ?? rotation, rotation, 1 / Float(count))
      positionSum += point
      guard count == 30 else { return false }
      if gazeCount >= 15 { gaze = gazeSum / Float(gazeCount) }
      orientation = candidate
      position = positionSum / 30
      samples = 30
      return true
    }
    if samples < 30 {
      samples += 1
      orientation = simd_slerp(orientation ?? rotation, rotation, 1 / Float(samples))
      let previous = position ?? point
      position = previous + (point - previous) / Float(samples)
    }
    return false
  }
}

/// Only a new Mac consumer interrupts playback. The user can resume while it stays active.
struct MacCameraUse {
  private var preview = false
  private var camera = false

  mutating func started(preview: Bool, camera: Bool) -> Bool {
    let began = (preview && !self.preview) || (camera && !self.camera)
    self.preview = preview
    self.camera = camera
    return began
  }
}

/// Who needs the camera. Pairing is one consumer; the local preview needs none of it.
struct TrackingDemand {
  var foreground = false
  var calibrating = false
  var localPreview = false
  var listening = false
  var remotePreview = false
  var activeRequests = false
  var wanted: Bool {
    foreground && (calibrating || localPreview || (listening && (remotePreview || activeRequests)))
  }
}

/// A route commit and the replacement preview subscription arrive separately.
struct TrackingHandoff {
  private(set) var pending: UUID?

  mutating func deferStop(wanted: Bool, foreground: Bool, running: Bool) -> Bool {
    guard !wanted, foreground, running else {
      pending = nil
      return false
    }
    if pending == nil { pending = UUID() }
    return true
  }
}

enum CameraAccess { case undetermined, granted, denied }

enum TrackingIssue: Equatable {
  case unsupported, denied, interrupted, stalled, noFace
  case failed(String)
  var title: String {
    switch self {
    case .unsupported: "顔追跡が利用できません"
    case .denied: "カメラの使用が許可されていません"
    case .interrupted: "カメラ中断中"
    case .stalled: "カメラの映像が届きません"
    case .failed: "顔追跡を開始できません"
    case .noFace: "顔が見つかりません"
    }
  }
  var reason: String {
    switch self {
    case .unsupported: "このiPhoneはTrueDepthによる顔追跡に対応していません。"
    case .denied: "設定アプリでPuriCameraのカメラを許可してください。"
    case .interrupted: "iOSがカメラを一時停止しています。自動で再開しない場合は「再試行」を押してください。"
    case .stalled: "カメラを使うほかのアプリを確認して、再試行してください。"
    case .failed(let message): message
    case .noFace: "顔全体が前面カメラに映るようにして、明るい場所で試してください。顔が映ると自動で再開します。"
    }
  }
  var canRetry: Bool { self != .unsupported && self != .denied }
}

/// Puts camera timestamps on local uptime, the clock of motion samples and sent frames.
/// Use one per camera session; it survives interruptions.
struct CaptureClock {
  static let motionWait = 0.5
  private var lag: Double?

  /// ARKit's capture clock is normally uptime. Shift it only when it evidently is not.
  mutating func align(_ capture: Double, now: Double) -> Double {
    let current = now - capture
    let smallest = min(lag ?? current, current)
    lag = smallest
    return min(now, capture + ((0..<1).contains(smallest) ? 0 : smallest))
  }

  /// Bounded by local time only, so an offset camera clock cannot extend the wait.
  static func awaitsMotion(since start: Double, now: Double) -> Bool {
    now - start < motionWait
  }
}

struct TrackingState {
  var center = FaceCenter()
  enum Action: Equatable { case none, requestAccess, start, stop }
  static let freshness = 0.3
  static let startupLimit = 8.0
  /// Frames stopping, or arriving without a face, for this long is worth telling the user.
  static let stallLimit = 3.0
  static let missingLimit = 5.0

  /// A camera session should exist. The caller creates a new one for every `.start`.
  private(set) var running = false
  private(set) var interrupted = false
  private(set) var failure: TrackingIssue?
  /// Token of the only timeout that may still report missing frames.
  private(set) var watchdog: Int?
  private var serial = 0
  private var requesting = false
  private var capture: Double?
  private var delivering = false
  private var faceReceipt: Double?
  private var faceLost = false
  // UI only. Missing observations must still immediately invalidate the input frame.
  private var confirmedFace: Double?
  private static let displayHold = 0.6
  /// Reported while the session keeps running, so it clears by itself on recovery.
  private var notice: TrackingIssue?
  private var sampled: (capture: Double, at: Double)?
  private var missingSince: Double?

  var issue: TrackingIssue? { failure ?? (interrupted ? .interrupted : notice) }

  mutating func update(wanted: Bool, access: CameraAccess, supported: Bool) -> Action {
    guard wanted else {
      failure = nil
      return end()
    }
    guard supported else {
      failure = .unsupported
      return end()
    }
    switch access {
    case .denied:
      failure = .denied
      return end()
    case .undetermined:
      if requesting { return .none }
      requesting = true
      return .requestAccess
    case .granted:
      requesting = false
      if failure == .denied || failure == .unsupported { failure = nil }
      // Other failures wait for the user or a new demand, never a retry loop.
      guard failure == nil, !running else { return .none }
      running = true
      capture = nil
      arm()
      return .start
    }
  }
  mutating func accessAnswered() { requesting = false }

  /// Forgets a failure and ends the session, so the next `update` starts a new one.
  mutating func reset() -> Action {
    failure = nil
    return end()
  }
  mutating func fail(_ issue: TrackingIssue) -> Action {
    failure = issue
    return end()
  }
  mutating func interrupt() {
    guard running else { return }
    center.discardPartial()
    interrupted = true
    watchdog = nil
    delivering = false
    faceReceipt = nil
    confirmedFace = nil
    unmonitor()
  }
  mutating func interruptionEnded() {
    guard running else { return }
    interrupted = false
    if !delivering { arm() }
  }
  /// `capture` is the camera's clock and only orders frames. A newer frame proves the
  /// camera resumed, even if ARKit has not reported the end of an interruption.
  mutating func frame(capture time: Double) -> Bool {
    guard running, time.isFinite, time > (capture ?? -.infinity) else { return false }
    capture = time
    delivering = true
    interrupted = false
    watchdog = nil
    if notice == .stalled { unmonitor() }
    return true
  }
  /// `received` is local uptime, used to expire the face.
  mutating func face(received: Double) {
    guard running, delivering, received.isFinite else { return }
    // An isolated hit after prolonged loss must not flash the preview back on.
    if confirmedFace == nil || showsFace(at: received)
      || faceReceipt.map({ (0...0.25).contains(received - $0) }) == true {
      confirmedFace = received
    }
    faceReceipt = received
    faceLost = false
    missingSince = nil
    if notice == .noFace { notice = nil }
  }
  /// A current frame has no tracked face, so the previous one must not be reused.
  mutating func faceMissing() { faceLost = true }
  /// Retries only something the user was told about, so a repeated tap cannot restart twice.
  mutating func retry() -> Action? { issue?.canRetry == true ? reset() : nil }
  /// `time` is local uptime. The caller's frame tick drives this; no timer is needed.
  mutating func tick(at time: Double) {
    guard running, delivering, !interrupted, let capture else { return }
    if sampled?.capture != capture { sampled = (capture, time) }
    if let sampled, time - sampled.at >= Self.stallLimit {
      notice = .stalled
      missingSince = nil
    } else if !fresh(at: time) {
      let since = missingSince ?? time
      missingSince = since
      if time - since >= Self.missingLimit { notice = .noFace }
    }
  }
  mutating func timeout(_ token: Int) -> Bool {
    guard running, watchdog == token else { return false }
    _ = fail(.stalled)
    return true
  }
  func fresh(at time: Double) -> Bool {
    guard running, !interrupted, !faceLost, notice != .stalled, let faceReceipt else {
      return false
    }
    return (0...Self.freshness).contains(time - faceReceipt)
  }
  func showsFace(at time: Double) -> Bool {
    guard running, delivering, issue == nil, let confirmedFace else { return false }
    return (0...Self.displayHold).contains(time - confirmedFace)
  }
  /// Overrides the connection status while the camera has something to say.
  func label(at time: Double) -> String? {
    if let issue { return issue.title }
    guard running else { return nil }
    if !delivering { return "カメラを起動中" }
    return showsFace(at: time) ? nil : "顔を探しています"
  }
  private mutating func arm() {
    serial += 1
    watchdog = serial
  }
  private mutating func end() -> Action {
    center.discardPartial()
    let was = running
    running = false
    interrupted = false
    watchdog = nil
    delivering = false
    faceReceipt = nil
    confirmedFace = nil
    unmonitor()
    return was ? .stop : .none
  }
  private mutating func unmonitor() {
    notice = nil
    sampled = nil
    missingSince = nil
  }
}

/// Blend the reference frame, not the current head movement.
struct CenterTransition {
  struct Reference {
    var rotation: simd_quatf
    var position: SIMD3<Float>
    var gaze: SIMD2<Float>
    init?(_ center: FaceCenter) {
      guard let rotation = center.orientation, let position = center.position else { return nil }
      self.rotation = rotation
      self.position = position
      gaze = center.gaze
    }
  }
  var origin: Reference?
  var start = 0.0

  func reference(_ center: FaceCenter, at time: Double) -> Reference? {
    guard var result = Reference(center), let origin, time < start + 0.55 else { return Reference(center) }
    let u = Float(max(0, (time - start) / 0.55))
    let t = u * u * (3 - 2 * u)
    result.rotation = simd_slerp(origin.rotation, result.rotation, t)
    result.position = origin.position + (result.position - origin.position) * t
    result.gaze = origin.gaze + (result.gaze - origin.gaze) * t
    return result
  }
}

/// Positions are normalized camera coordinates, independent of the user's center.
struct FacePresence {
  private var history: [(Double, SIMD2<Float>)] = []
  private var missingSince: Double?
  private var detections = [Double]()
  private var lastFrame: Double?
  private var movingOut = false
  private var ignoreUntil = -Double.infinity

  mutating func interrupt() {
    let hidden = exited, opacity = shown
    self = FacePresence()
    exited = hidden
    shown = opacity
  }

  mutating func deviceMoved(at time: Double) {
    ignoreUntil = time + 0.35
    history.removeAll(keepingCapacity: true)
    movingOut = false
  }
  private(set) var exited = false
  private var shown: Float = 1
  private var lastTick: Double?

  mutating func observe(_ point: SIMD2<Float>?, at time: Double) {
    if let lastFrame, !(0...0.20).contains(time - lastFrame) {
      history.removeAll(keepingCapacity: true)
      movingOut = false
      detections.removeAll(keepingCapacity: true)
      if !exited { missingSince = nil }
    }
    lastFrame = time
    guard let point else {
      if missingSince == nil { missingSince = time }
      if movingOut && time - (missingSince ?? time) >= 0.32 { exited = true }
      history.removeAll(keepingCapacity: true)
      return
    }
    movingOut = false
    missingSince = nil
    if exited, point.x.isFinite, point.y.isFinite {
      detections.removeAll { time - $0 > 0.26 }
      detections.append(time)
      if detections.count >= 3, let first = detections.first, time - first >= 0.12 {
        exited = false
        detections.removeAll(keepingCapacity: true)
      }
    }
    guard time > ignoreUntil, point.x.isFinite, point.y.isFinite else { history.removeAll(keepingCapacity: true); return }
    history.removeAll { time - $0.0 > 0.68 }
    // Require sustained travel towards the same edge, not a single bad pose.
    if let first = history.first, time - first.0 >= 0.08,
       let mid = history.last(where: { time - $0.0 >= 0.075 && $0.0 - first.0 >= 0.025 }) {
      for axis in 0...1 {
        let sign: Float = point[axis] < 0.5 ? -1 : 1
        let end = (point[axis] - 0.5) * sign
        let middle = (mid.1[axis] - 0.5) * sign
        let begin = (first.1[axis] - 0.5) * sign
        let slow = end >= 0.38
        if end >= 0.31 && middle >= 0.18 && middle - begin >= (slow ? 0.018 : 0.035) &&
           end - begin >= (slow ? 0.035 : 0.085) && end - middle >= (slow ? 0.005 : 0.014) {
          movingOut = true
        }
      }
    }
    history.append((time, point))
  }

  mutating func visibility(at time: Double, enabled: Bool) -> Float {
    let delta = Float(min(0.08, max(0, time - (lastTick ?? time))))
    lastTick = time
    if enabled && exited { shown = max(0, shown - delta / 0.45) }
    else { shown = min(1, shown + delta / 0.35) }
    return shown * shown * (3 - 2 * shown)
  }
}

/// A foreground object across several lower-face samples is stronger evidence
/// than a jaw opening or head tilt. Never infer an occlusion from speech alone.
struct MouthCover {
  private var first: Double?
  private var last: Double?
  private var confirmed = false
  private var clean = [String: Float]()
  private var previous = [String: Float]()
  private var savedAt = -Double.infinity
  private(set) var amount: Float = 0

  static func foreground(_ distances: [Float]) -> Bool? {
    guard distances.count >= 6 else { return nil }
    return distances.filter { $0 > 0.052 }.count * 5 >= distances.count * 3
  }

  private func release(at time: Double) -> Float {
    guard let last else { return 1 }
    let u = Float(min(1, max(0, (time - last - 0.20) / 0.30)))
    return u * u * (3 - 2 * u)
  }

  // Also evaluated by the output clock when ARKit no longer has an anchor.
  func strength(at time: Double) -> Float {
    guard confirmed, let first else { return 0 }
    let u = Float(min(1, max(0, (time - first) / 0.13)))
    return u * u * (3 - 2 * u) * (1 - release(at: time))
  }

  mutating func update(_ foreground: Bool?, at time: Double, face: inout [String: Float]) {
    if let last, time - last > (confirmed ? 0.50 : 0.12) {
      confirmed = false
      first = nil
    }
    if foreground == true {
      if first == nil { first = time }
      last = time
      if time - (first ?? time) >= 0.025 { confirmed = true }
    } else if foreground == false && !confirmed { first = nil }
    amount = strength(at: time)
    if !confirmed && first == nil && time - savedAt >= 0.08 {
      clean = previous
      previous = face.filter { key, _ in
        key.hasPrefix("arkit.mouth") || key.hasPrefix("arkit.jaw") || key.hasPrefix("ParamMouth")
          || key == "arkit.tongueOut" || key == "arkit.cheekPuff"
      }
      if clean.isEmpty || time - savedAt > 1 { clean = previous }
      savedAt = time
    }
    guard first != nil else { return }
    let live = release(at: time)
    for (key, value) in clean {
      let shape = key == "ParamMouthForm" || key.hasPrefix("arkit.mouthSmile") || key.hasPrefix("arkit.mouthFrown")
      let target = shape ? value : value * (1 - amount)
      let current = face[key] ?? 0
      face[key] = target + (current - target) * live
    }
  }
}

/// Drive the 30 Hz stream from AR timestamps. A wall-clock floor coalesces
/// callbacks delivered in a burst. The timer covers interruptions and denials.
struct CaptureCadence {
  private var lastCapture = -Double.infinity
  private var lastOutput = -Double.infinity
  mutating func accept(_ stamp: Double?, at time: Double) -> Bool {
    if let stamp {
      guard stamp - lastCapture >= 0.028, time - lastOutput >= 0.014 else { return false }
      lastCapture = stamp
    } else if time - lastOutput < 0.029 { return false }
    lastOutput = time
    return true
  }
}
